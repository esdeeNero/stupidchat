import {chromium} from 'playwright-core';
import {spawn} from 'node:child_process';
import {mkdtemp,mkdir,rm,readFile} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import assert from 'node:assert/strict';
import {Client} from '../src/client.js';
import {random,b64,utf8} from '../src/crypto.js';
import {ed25519} from '@noble/curves/ed25519.js';
const dir=await mkdtemp(tmpdir()+'/stupidchat-browser-'),output=process.env.PWA_QA_OUTPUT||'test-results';await mkdir(output,{recursive:true});
const origin='http://127.0.0.1:18791',api='http://127.0.0.1:18792',remote='https://qa-relay.app.lhr.life';
const relay=spawn('python3',['../server/server.py'],{env:{...process.env,PORT:'18792',TIHO_DB:dir+'/relay.sqlite3',TIHO_ACCESS_KEY:'qa-key',TIHO_WEB_ORIGINS:origin},stdio:'ignore'});
let browser;
try {
 for(let i=0;i<60;i++){try{if((await fetch(api+'/health')).ok)break;}catch{}await new Promise(r=>setTimeout(r,100));}
 browser=await chromium.launch({executablePath:process.env.CHROME_PATH||'/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',headless:true,args:['--use-fake-ui-for-media-stream','--use-fake-device-for-media-stream']});
 const context=await browser.newContext({viewport:{width:1280,height:880}}),page=await context.newPage(),errors=[];page.on('pageerror',error=>errors.push(error.message));page.on('dialog',dialog=>dialog.accept());
 const secret=random(32),publicKey=b64(ed25519.getPublicKey(secret));
 async function configureRoutes(context){
 await context.route('**/connection.json',route=>route.fulfill({json:{discovery:['https://raw.githubusercontent.com/stupidchat-qa/discovery.json'],publicKey}}));
 await context.route('https://raw.githubusercontent.com/stupidchat-qa/**',route=>{const payload=utf8(JSON.stringify({url:remote,issuedAt:Math.floor(Date.now()/1000)}));return route.fulfill({json:{payload:b64(payload),signature:b64(ed25519.sign(payload,secret))},headers:{'Access-Control-Allow-Origin':origin}});});
 await context.route(remote+'/**',async route=>{const request=route.request(),response=await fetch(api+request.url().slice(remote.length),{method:request.method(),headers:await request.allHeaders(),body:request.method()==='POST'?request.postData():undefined});await route.fulfill({status:response.status,headers:Object.fromEntries(response.headers),body:await response.text()});});
 }
 await configureRoutes(context);
 await context.grantPermissions(['microphone'],{origin});
 const legacyHTML=(await readFile('dist/index.html','utf8')).replace(/src="\.\/app-[a-f0-9]+\.js"/,'src="./app.js"');
 await context.route(origin+'/?v=legacy',route=>route.fulfill({body:legacyHTML,contentType:'text/html'}));
 await page.goto(origin+'/?v=legacy');await page.waitForURL('**web-update=*');await page.locator('#auth-submit').waitFor({state:'visible'});await page.screenshot({path:output+'/stupidchat-pwa-login.png'});
 await page.click('#signup-tab');await page.fill('#username','browser_alice');await page.fill('#password','correct-password-123');await page.fill('#confirmation','correct-password-123');await page.click('#auth-submit');await page.locator('#chat').waitFor({state:'visible',timeout:30000});
 await page.locator('#name-prompt').waitFor({state:'visible'});await page.click('#set-name');await page.fill('#profile-name','Алиса');await page.locator('#profile-form button[type=submit]').click();
 const store={load:async()=>null,save:async()=>{}},bob=new Client(store,null);bob.state.server=api;await bob.login('browser_bob','correct-password-123',true);
 const receiverContext=await browser.newContext({viewport:{width:1280,height:880}});await configureRoutes(receiverContext);const receiverPage=await receiverContext.newPage();
 await receiverPage.goto(origin+'/?v=qa');await receiverPage.fill('#username','browser_bob');await receiverPage.fill('#password','correct-password-123');await receiverPage.click('#auth-submit');await receiverPage.locator('#chat').waitFor({state:'visible'});await receiverPage.locator('#name-prompt').waitFor({state:'visible'});await receiverPage.click('#later-name');
 assert.equal(await receiverPage.locator('#peer-list [data-chat-id]').count(),0);

 await page.fill('#tag','@browser_bob');await page.locator('#search-form button').click();await page.waitForFunction(()=>document.querySelector('#header-name').textContent.includes('browser_bob'));

 await page.fill('#message','Привет из PWA!');await page.locator('#composer button[type=submit]').click();
 await receiverPage.locator('#peer-list [data-chat-id]').first().waitFor({state:'visible',timeout:20000});await receiverPage.locator('#peer-list [data-chat-id]').first().click();await receiverPage.locator('#messages').getByText('Привет из PWA!',{exact:true}).waitFor();await receiverContext.close();

 for(let i=0;i<30;i++){await bob.inbox();if(bob.state.messages.some(m=>m.text==='Привет из PWA!'))break;await page.waitForTimeout(500);}
 assert.ok(bob.state.messages.some(m=>m.text==='Привет из PWA!'));
 await page.click('#header-profile');await page.locator('#peer-profile-dialog').waitFor({state:'visible'});assert.equal(await page.locator('#peer-profile-name').innerText(),'@browser_bob');assert.equal(await page.locator('#peer-profile-tag').innerText(),'@browser_bob');await page.locator('#peer-profile-dialog .close-dialog').click();
 await bob.queue('Привет! Теперь и в браузере ✦');await bob.flush();await page.locator('#messages').getByText('Привет! Теперь и в браузере ✦',{exact:true}).waitFor();

 for(let i=0;i<3;i++){await bob.queue('Автообновление '+i);await bob.flush();await page.locator('#messages').getByText('Автообновление '+i,{exact:true}).waitFor({timeout:8000});}
 await page.click('#record');await page.waitForTimeout(600);await page.click('#record');await page.locator('#voice-dialog').waitFor({state:'visible'});
 assert.equal(bob.state.messages.filter(m=>m.kind==='voice').length,0);
 await page.click('#voice-cancel');
 await page.click('#record');await page.waitForTimeout(600);await page.click('#record');await page.locator('#voice-dialog').waitFor({state:'visible'});await page.click('#voice-send');
 for(let i=0;i<30;i++){await bob.inbox();if(bob.state.messages.some(m=>m.kind==='voice'))break;await page.waitForTimeout(500);}
 assert.ok(bob.state.messages.some(m=>m.kind==='voice'));

 await page.reload();await page.locator('#chat').waitFor({state:'visible'});await page.locator('#messages').getByText('Привет из PWA!',{exact:true}).waitFor();
 const carol=new Client({load:async()=>null,save:async()=>{}},null);carol.state.server=api;await carol.login('browser_carol','correct-password-123',true);await carol.addPeer(await carol.lookup('browser_alice'));
 await carol.queue('Первое сообщение без поиска отправителя');await carol.flush();
 await page.locator('#peer-list [data-chat-id="'+carol.state.account.id+'"]').waitFor({state:'visible',timeout:20000});
 await page.locator('#peer-list [data-chat-id="'+carol.state.account.id+'"]').click();
 await page.locator('#messages').getByText('Первое сообщение без поиска отправителя',{exact:true}).waitFor();
 assert.equal(await page.locator('#messages').getByText('Привет из PWA!',{exact:true}).count(),0);
 await page.fill('#message','Только для Carol');await page.locator('#composer button[type=submit]').click();
 for(let i=0;i<30;i++){await carol.inbox();if(carol.activeMessages().some(m=>m.text==='Только для Carol'))break;await page.waitForTimeout(500);}
 assert.ok(carol.activeMessages().some(m=>m.text==='Только для Carol'));assert.ok(!bob.state.messages.some(m=>m.text==='Только для Carol'));
 await page.locator('#peer-list [data-chat-id="'+bob.state.account.id+'"]').click();await page.locator('#messages').getByText('Привет из PWA!',{exact:true}).waitFor();
 assert.equal(await page.locator('#messages').getByText('Только для Carol',{exact:true}).count(),0);

 await page.screenshot({path:output+'/stupidchat-pwa-desktop.png'});
 await page.setViewportSize({width:390,height:844});await page.waitForFunction(()=>document.querySelector('#composer').getBoundingClientRect().bottom<=innerHeight+1);await page.waitForTimeout(200);await page.screenshot({path:output+'/stupidchat-pwa-mobile.png'});
 assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth>innerWidth),false);
 await page.locator('.bubble.mine .message-meta button').first().click();await page.click('#edit-action');await page.fill('#message','Отредактировано в PWA');await page.locator('#composer button[type=submit]').click();
 for(let i=0;i<30;i++){await bob.inbox();if(bob.state.messages.some(m=>m.text==='Отредактировано в PWA'))break;await page.waitForTimeout(500);}
 assert.ok(bob.state.messages.some(m=>m.text==='Отредактировано в PWA'));
 await page.locator('.bubble.mine .message-meta button').first().click();await page.click('#delete-action');
 await page.waitForFunction(()=>!Array.from(document.querySelectorAll('.message-text')).some(e=>e.textContent==='Отредактировано в PWA'));
 await page.evaluate(async()=>{await navigator.serviceWorker.ready;});await page.waitForFunction(()=>!!navigator.serviceWorker.controller);
 await context.setOffline(true);await page.reload();await page.locator('#chat').waitFor({state:'visible'});await page.locator('#messages').getByText('Привет! Теперь и в браузере ✦',{exact:true}).waitFor();
 await page.fill('#message','Сохранено без сети');await page.locator('#composer button[type=submit]').click();await page.locator('#messages').getByText('Сохранено без сети',{exact:true}).waitFor();
 await page.reload();await page.locator('#messages').getByText('Сохранено без сети',{exact:true}).waitFor();
 const encrypted=await page.evaluate(async()=>{const db=await new Promise(resolve=>{const r=indexedDB.open('stupidchat');r.onsuccess=()=>resolve(r.result);});const read=name=>new Promise(resolve=>{const r=db.transaction('vault').objectStore('vault').get(name);r.onsuccess=()=>resolve(r.result);});const key=await read('key'),active=await read('active');return {extractable:key.extractable,cipher:active.cipher.byteLength,plain:JSON.stringify(active)};});
 assert.equal(encrypted.extractable,false);assert.ok(encrypted.cipher>0);assert.ok(!encrypted.plain.includes('Сохранено без сети'));
 await context.setOffline(false);for(let i=0;i<50;i++){await bob.inbox();if(bob.state.messages.some(m=>m.text==='Сохранено без сети'))break;await page.waitForTimeout(500);}
 assert.ok(bob.state.messages.some(m=>m.text==='Сохранено без сети'));assert.deepEqual(errors,[]);
 await page.fill('#message','Черновик перед обновлением');
 let future=true;await context.route('**/version.json?*',route=>{if(future){future=false;return route.fulfill({json:{version:'99.0.0'}});}return route.continue();});
 await page.evaluate(()=>document.dispatchEvent(new Event('visibilitychange')));await page.locator('#update-app').waitFor({state:'visible'});assert.equal(await page.inputValue('#message'),'Черновик перед обновлением');
 await page.fill('#message','');await page.click('#update-app');await page.locator('#chat').waitFor({state:'visible'});await page.locator('#messages').getByText('Сохранено без сети',{exact:true}).waitFor();
 console.log('PASS: first contact without reciprocal lookup, safe update, signup, signed discovery, chat, peer delivery, edit/delete, persistent encrypted storage, mobile layout, service worker, offline queue and reconnect');
} finally {await browser?.close();relay.kill();await new Promise(resolve=>relay.once('exit',resolve));await rm(dir,{recursive:true,force:true});}
