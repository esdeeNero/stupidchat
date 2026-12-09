const CACHE='stupidchat-shell-0.11.1';
const SHELL=['./','./index.html','./app.js','./app.css','./manifest.webmanifest','./connection.json','./icon-192.png','./icon-512.png','./icon-maskable.png'];
self.addEventListener('install',event=>event.waitUntil(caches.open(CACHE).then(cache=>cache.addAll(SHELL))));
self.addEventListener('activate',event=>event.waitUntil(caches.keys().then(keys=>Promise.all(keys.filter(k=>k.startsWith('stupidchat-shell-')&&k!==CACHE).map(k=>caches.delete(k)))).then(()=>self.clients.claim())));
self.addEventListener('fetch',event=>{
  if(event.request.method!=='GET'||new URL(event.request.url).origin!==self.location.origin)return;
  const allowed=SHELL.map(path=>new URL(path,self.registration.scope).href);
  if(!allowed.includes(event.request.url))return;
  event.respondWith(fetch(event.request).then(response=>{if(response.ok){const copy=response.clone();caches.open(CACHE).then(cache=>cache.put(event.request,copy));}return response;}).catch(()=>caches.match(event.request)));
});

self.addEventListener('notificationclick',event=>{event.notification.close();event.waitUntil(clients.matchAll({type:'window'}).then(windows=>{if(windows.length)return windows[0].focus();return clients.openWindow(self.registration.scope);}));});

self.addEventListener('push',event=>{event.waitUntil(self.registration.showNotification('stupidchat',{body:'Новое сообщение',icon:'./icon-192.png',tag:'stupidchat-new-message'}));});
