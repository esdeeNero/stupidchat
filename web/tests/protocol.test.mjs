import {test,before,after} from 'node:test';
import assert from 'node:assert/strict';
import {readFile,mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {spawn} from 'node:child_process';
import {Client} from '../src/client.js';
import {vaultOpen,vaultSeal,sharedKey,un64,b64,open,seal,random,verifyEndpoint} from '../src/crypto.js';
import {ed25519} from '@noble/curves/ed25519.js';
let server,directory;
before(async()=>{directory=await mkdtemp(tmpdir()+'/stupidchat-web-');server=spawn('python3',['../server/server.py'],{env:{...process.env,PORT:'18790',TIHO_DB:directory+'/relay.sqlite3',TIHO_ACCESS_KEY:'web-test'},stdio:'ignore'});for(let i=0;i<80;i++){try{if((await fetch('http://127.0.0.1:18790/health')).ok)return;}catch{}await new Promise(r=>setTimeout(r,100));}throw Error('Relay did not start');});
after(async()=>{server?.kill();await new Promise(resolve=>server?.once('exit',resolve));await rm(directory,{recursive:true,force:true});});
function client(){const data=new Map(),storage={async load(name='active'){return structuredClone(data.get(name));},async save(state){data.set('active',structuredClone(state));if(state.account)data.set('account:'+state.account.id,structuredClone(state));}};const c=new Client(storage,null);c.state.server='http://127.0.0.1:18790';return c;}
test('browser crypto decrypts independently produced Swift CryptoKit messages and vault',async()=>{const v=JSON.parse(await readFile('../windows/tests/swift-vectors.json','utf8'));const key=await sharedKey(v.privateA,{id:'bob',key:v.publicB},'alice');assert.equal(b64(key),v.sharedKey);assert.equal(open(v.message,key,v.messageID).text,'Сообщение из Swift');assert.equal((await vaultOpen(v.vault,'correct-password-123')).name,'Swift profile');await assert.rejects(vaultOpen(v.vault,'incorrect-password-123'));});
test('vault round-trip and AEAD reject altered ciphertext',async()=>{const value={identity:b64(random(32)),name:'Browser'};const cipher=await vaultSeal(value,'correct-password-123');assert.deepEqual(await vaultOpen(cipher,'correct-password-123'),value);const key=random(32),body=seal({text:'Private'},key,'message');const bytes=un64(body);bytes[bytes.length-1]^=1;assert.throws(()=>open(b64(bytes),key,'message'));assert.throws(()=>open(body,key,'other'));});
test('signed discovery rejects tampering, HTTP and replay',()=>{const privateKey=random(32),key=b64(ed25519.getPublicKey(privateKey));const signed=info=>{const payload=new TextEncoder().encode(JSON.stringify(info));return {payload:b64(payload),signature:b64(ed25519.sign(payload,privateKey))};};const now=Date.now()/1000,good=signed({url:'https://test.app.lhr.life',issuedAt:now});assert.equal(verifyEndpoint(good,key).url,'https://test.app.lhr.life');assert.throws(()=>verifyEndpoint({...good,signature:b64(random(64))},key));assert.throws(()=>verifyEndpoint(signed({url:'http://test.app.lhr.life',issuedAt:now}),key));assert.throws(()=>verifyEndpoint(good,key,now+1));});
test('same accounts, encrypted delivery, media, history merge, edits and deletions',async()=>{
 const a=client(),b=client(),password='correct-password-123';await a.login('web_alice',password,true);await b.login('web_bob',password,true);
 await a.addPeer(await a.lookup('@web_bob'));await b.addPeer(await b.lookup('web_alice'));
 await a.queue('Из браузера');assert.ok(!a.state.outbox[0].body.includes('Из браузера'));const id=a.state.messages[0].id;await a.flush();await b.inbox();assert.equal(b.state.messages[0].text,'Из браузера');
 const data=random(50000);await a.queue('','photo',data);for(let i=0;i<10&&a.state.outbox.length;i++)await a.flush();for(let i=0;i<10&&b.state.messages.length<2;i++)await b.inbox();assert.equal(b.state.messages[1].data,b64(data));
 await a.queue('Отредактировано','edit',undefined,id);await a.flush();await b.inbox();assert.equal(b.state.messages[0].text,'Отредактировано');
 for(let i=0;i<10;i++)await a.syncHistory();
 const second=client();await second.login('web_alice',password);for(let i=0;i<10;i++)await second.syncHistory();assert.equal(second.state.messages.length,2);assert.equal(second.state.messages[1].data,b64(data));assert.equal(second.state.peer.id,a.state.peer.id);
 await second.queue('Новое с другого устройства');for(let i=0;i<10;i++)await second.syncHistory();for(let i=0;i<10;i++)await a.syncHistory();assert.equal(a.state.messages.length,3);
 await a.queue('','delete',undefined,id);await a.flush();await b.inbox();assert.equal(b.state.messages[0].deleted,true);for(let i=0;i<10;i++)await a.syncHistory();for(let i=0;i<10;i++)await second.syncHistory();assert.equal(second.state.messages[0].deleted,true);
 const stranger=client();stranger.state.server=a.state.server;stranger.state.account=b.state.account;await assert.rejects(stranger.request('selfhistory/'+a.state.account.id),error=>error.status===401);
});
test('manifest, cache, source and icons form a self-contained installable shell',async()=>{const manifest=JSON.parse(await readFile('public/manifest.webmanifest','utf8'));assert.equal(manifest.display,'standalone');assert.equal(manifest.start_url,'./');for(const icon of manifest.icons)assert.ok((await readFile('public/'+icon.src)).length>0);const sw=await readFile('public/sw.js','utf8');assert.ok(sw.includes("event.request.method!=='GET'"));assert.ok(sw.includes('origin!==self.location.origin'));const html=await readFile('public/index.html','utf8');assert.ok(html.includes('Content-Security-Policy'));assert.ok(!html.includes('unsafe-inline'));});
