import {test,before,after} from 'node:test';
import assert from 'node:assert/strict';
import {readFile,mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {spawn} from 'node:child_process';
import {Client,displayName,hasDisplayName} from '../src/client.js';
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
 await a.addPeer(await a.lookup('@web_bob'));assert.equal(b.peers().length,0);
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
test('multiple chats isolate keys, inactive history, edits and pinned identities',async()=>{
 const a=client(),b=client(),c=client(),password='correct-password-123';
 for(const [user,name] of [[a,'multi_alice'],[b,'multi_bob'],[c,'multi_carol']])await user.login(name,password,true);
 await a.addPeer(await a.lookup('multi_bob'));await a.addPeer(await a.lookup('multi_carol'));
 await b.addPeer(await b.lookup('multi_alice'));await c.addPeer(await c.lookup('multi_alice'));
 const bob=a.peers().find(p=>p.id===b.state.account.id),carol=a.peers().find(p=>p.id===c.state.account.id);
 const keyB=await a.peerKey(bob),keyC=await a.peerKey(carol);assert.notEqual(b64(keyB),b64(keyC));
 await a.selectPeer(bob.id);await a.queue('Only Bob');const queued=a.state.outbox[0],mid=queued.id;
 assert.throws(()=>open(queued.body,keyC,mid));await a.flush();await b.inbox();assert.equal(b.activeMessages()[0].text,'Only Bob');
 await a.selectPeer(carol.id);assert.ok(!a.activeMessages().some(m=>m.text==='Only Bob'));
 await b.queue('From Bob');await b.flush();await a.inbox();assert.ok(!a.activeMessages().some(m=>m.text==='From Bob'));assert.ok(a.activeMessages(bob.id).some(m=>m.text==='From Bob'));
 const forged={id:crypto.randomUUID(),kind:'edit',text:'Forged edit',date:9999999999,mine:true,target:mid,chatID:carol.id};
 await b.request('send/'+a.state.account.id,{id:forged.id,body:seal(forged,await b.peerKey(b.state.peer),forged.id)});await a.inbox();assert.equal(a.activeMessages(bob.id).find(m=>m.id===mid).text,'Only Bob');
 a.state.messages.push({id:'carol-private',kind:'text',text:'Carol private',date:100,mine:false,chatID:carol.id});
 const deletion={id:crypto.randomUUID(),kind:'delete',text:'',date:9999999999,mine:true,target:'carol-private',chatID:carol.id};
 await b.request('send/'+a.state.account.id,{id:deletion.id,body:seal(deletion,await b.peerKey(b.state.peer),deletion.id)});await a.inbox();assert.ok(!a.activeMessages(carol.id).find(m=>m.id==='carol-private').deleted);
 await assert.rejects(a.addPeer({id:'invalid-zero-key',key:b64(new Uint8Array(32)),name:'Invalid'}));
 await assert.rejects(a.addPeer({...bob,key:b64(random(32))}),/Ключ контакта изменился/);assert.equal(a.peers().find(p=>p.id===bob.id).key,bob.key);
 await a.selectPeer(bob.id);const racing=a.queue('Intended Bob');await a.selectPeer(carol.id);await racing;assert.equal(a.state.outbox.at(-1).recipient,bob.id);assert.equal(a.state.messages.at(-1).chatID,bob.id);
 for(let i=0;i<12;i++)await a.syncHistory();
 const other=client();await other.login('multi_alice',password);for(let i=0;i<12;i++)await other.syncHistory();assert.equal(other.peers().length,2);
 await other.selectPeer(bob.id);assert.ok(other.activeMessages().some(m=>m.text==='Only Bob'));assert.ok(!other.activeMessages().some(m=>m.id==='carol-private'));
 for(let i=0;i<6;i++){await a.syncHistory();await other.syncHistory();}
 const revision=(await a.request('selfhistory/'+a.state.account.id)).revision;
 await other.selectPeer(carol.id);await a.selectPeer(bob.id);
 for(let i=0;i<6;i++){await a.syncHistory();await other.syncHistory();}
 assert.equal((await a.request('selfhistory/'+a.state.account.id)).revision,revision,'Selecting different chats must not re-upload history');
});

test('outgoing mirrors deliver text, media and edits to another session without snapshots',async()=>{
 const a=client(),b=client(),other=client(),password='correct-password-123';
 await a.login('multi_alice',password);await b.login('multi_bob',password);await other.login('multi_alice',password);
 await a.addPeer(await a.lookup('multi_bob'));await a.queue('Mirror text');const mid=a.state.messages[0].id;await a.flush();await other.inbox();
 assert.equal(other.state.messages.find(m=>m.id===mid).text,'Mirror text');assert.equal(other.state.messages.find(m=>m.id===mid).mine,true);assert.equal(other.state.peer.id,b.state.account.id);
 const audio=random(16000);await a.queue('','voice',audio);while(a.state.outbox.length)await a.flush();for(let i=0;i<10&&!other.state.messages.some(m=>m.kind==='voice');i++)await other.inbox();assert.equal(other.state.messages.find(m=>m.kind==='voice').data,b64(audio));
 await a.queue('Mirror edited','edit',undefined,mid);await a.flush();await other.inbox();assert.equal(other.state.messages.find(m=>m.id===mid).text,'Mirror edited');
 await a.queue('','delete',undefined,mid);await a.flush();await other.inbox();assert.equal(other.state.messages.find(m=>m.id===mid).deleted,true);
});

test('legacy and empty names fall back to login while explicit names survive',()=>{assert.equal(displayName({name:'Я'},'@alice'),'@alice');assert.equal(displayName({name:'   '},'@alice'),'@alice');assert.equal(displayName({name:'Алиса'},'@alice'),'Алиса');assert.equal(hasDisplayName('Я'),false);});

test('incoming first contact is received even when sending is failing',async()=>{
 const sender=client(),receiver=client(),password='correct-password-123';await sender.login('multi_alice',password);await receiver.login('multi_carol',password);
 assert.equal(receiver.peers().length,0);await sender.addPeer(await sender.lookup('multi_carol'));await sender.queue('First contact while outbox fails');await sender.flush();
 receiver.flush=async()=>{throw Error('Outgoing connection failed');};await receiver.tick();
 assert.ok(receiver.peers().some(p=>p.id===sender.state.account.id));assert.ok(receiver.state.messages.some(m=>m.text==='First contact while outbox fails'&&!m.mine));
});

test('slow background sync does not hold first-contact delivery or its UI callback',async()=>{
 const sender=client(),receiver=client(),password='correct-password-123';await sender.login('multi_alice',password);await receiver.login('multi_carol',password);
 let release;const gate=new Promise(resolve=>{release=resolve;});receiver.maintenance=()=>gate;
 await receiver.tick(true);assert.ok(receiver.syncing);
 await sender.addPeer(await sender.lookup('multi_carol'));await sender.queue('First contact during stalled history');await sender.flush();
 let displayed=false;receiver.onInbox=()=>{displayed=receiver.state.messages.some(m=>m.text==='First contact during stalled history');};
 try{await receiver.tick(true);assert.ok(displayed);assert.ok(receiver.syncing);}finally{release();await receiver.finishBackground();}
});

test('receiver renders before slow encrypted storage and does not wait for endpoint refresh',async()=>{
 const sender=client(),receiver=client(),password='correct-password-123';await sender.login('multi_alice',password);await receiver.login('multi_carol',password);
 await sender.addPeer(await sender.lookup('multi_carol'));await sender.queue('Render immediately');await sender.flush();
 let releaseDiscovery,releaseSave;const discovery=new Promise(r=>releaseDiscovery=r),saving=new Promise(r=>releaseSave=r);
 receiver.discover=()=>discovery;const save=receiver.save.bind(receiver);receiver.save=async()=>{await saving;return save();};receiver.maintenance=async()=>{};receiver.flush=async()=>{};
 let rendered=false;receiver.onInbox=()=>{rendered=receiver.state.messages.some(m=>m.text==='Render immediately');};
 const tick=receiver.tick(true);
 try{await Promise.race([new Promise(resolve=>{const timer=setInterval(()=>{if(rendered){clearInterval(timer);resolve();}},10);setTimeout(()=>{clearInterval(timer);resolve();},2000);}),tick]);assert.ok(rendered,'Incoming UI must render while discovery and persistence are stalled');}
 finally{releaseDiscovery();releaseSave();await tick;await receiver.finishBackground();}
});
