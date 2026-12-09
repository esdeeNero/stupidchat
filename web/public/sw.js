const CACHE='stupidchat-shell-0.11.3';
const SHELL=['./','./index.html','./app.js','./app.css','./manifest.webmanifest','./connection.json','./icon-192.png','./icon-512.png','./icon-maskable.png'];
self.addEventListener('install',event=>event.waitUntil(caches.open(CACHE).then(cache=>cache.addAll(SHELL.map(path=>new Request(path,{cache:'reload'})))).then(()=>self.skipWaiting())));
self.addEventListener('activate',event=>event.waitUntil(caches.keys().then(keys=>Promise.all(keys.filter(k=>k.startsWith('stupidchat-shell-')&&k!==CACHE).map(k=>caches.delete(k)))).then(()=>self.clients.claim())));
self.addEventListener('fetch',event=>{
  if(event.request.method!=='GET'||new URL(event.request.url).origin!==self.location.origin)return;
  const allowed=SHELL.map(path=>new URL(path,self.registration.scope).href);
  const navigation=event.request.mode==='navigate'&&[new URL('./',self.registration.scope).pathname,new URL('./index.html',self.registration.scope).pathname].includes(new URL(event.request.url).pathname);
  if(!navigation&&!allowed.includes(event.request.url))return;
  const key=navigation?new URL('./',self.registration.scope).href:event.request;
  event.respondWith(fetch(event.request,{cache:'no-store'}).then(response=>{if(response.ok){const copy=response.clone();caches.open(CACHE).then(cache=>cache.put(key,copy));}return response;}).catch(()=>caches.match(key)));
});

self.addEventListener('notificationclick',event=>{event.notification.close();event.waitUntil(clients.matchAll({type:'window'}).then(windows=>{if(windows.length)return windows[0].focus();return clients.openWindow(self.registration.scope);}));});

self.addEventListener('push',event=>{event.waitUntil(self.registration.showNotification('stupidchat',{body:'Новое сообщение',icon:'./icon-192.png',tag:'stupidchat-new-message'}));});
