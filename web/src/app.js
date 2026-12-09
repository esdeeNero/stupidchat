import {Client,displayName,hasDisplayName} from './client.js';
import {EncryptedStorage} from './storage.js';
import {b64,un64} from './crypto.js';
const $=id=>document.getElementById(id);
let wallpaperDraft,promptedAccount;
let voiceGeneration=0;
let voiceDraft,voiceDraftURL,recognizer,transcript='',transcribeLocally=false;
let client,signup=false,networkBusy=false,waitingActions=0,authBusy=false,replyTo,editTarget,selected,installPrompt,recorder,stream,profileDraft,renderSignature='';
const mediaURLs=new Map();
const peerTemplate=$('peer-card').cloneNode(true);
const emptyTemplate=$('messages').firstElementChild.cloneNode(true);
function showInfo(title,content){$('info-title').textContent=title;$('info-text').textContent=content;$('info-dialog').showModal();}
function clearMedia(){for(const url of mediaURLs.values())URL.revokeObjectURL(url);mediaURLs.clear();}
function toast(error){$('toast').textContent=error?.message||String(error);$('toast').hidden=false;clearTimeout(toast.timer);toast.timer=setTimeout(()=>$('toast').hidden=true,7000);}
function mime(bytes,kind){if(bytes[0]===0xff&&bytes[1]===0xd8)return 'image/jpeg';if(bytes[0]===137&&bytes[1]===80)return 'image/png';if(bytes[0]===71&&bytes[1]===73)return 'image/gif';if(String.fromCharCode(...bytes.slice(8,12))==='WEBP')return 'image/webp';if(bytes[0]===0x1a&&bytes[1]===0x45)return kind==='voice'?'audio/webm':'video/webm';return kind==='photo'?'image/jpeg':kind==='voice'?(String.fromCharCode(...bytes.slice(4,8))==='ftyp'?'audio/mp4':'audio/mpeg'):'video/mp4';}
function mediaURL(id,data,kind){if(!mediaURLs.has(id)){const bytes=un64(data);mediaURLs.set(id,URL.createObjectURL(new Blob([bytes],{type:mime(bytes,kind)})));}return mediaURLs.get(id);}
function avatar(element,profile,fallback){element.replaceChildren();if(profile?.avatar){const image=document.createElement('img');image.src=mediaURL('avatar:'+profile.avatar,profile.avatar,'photo');image.alt='';element.append(image);}else element.textContent=displayName(profile,fallback).replace(/^@/,'').slice(0,1).toUpperCase();}
function openConversation(){document.body.classList.add('conversation-open');$('message').focus({preventScroll:true});}
function formatTime(date){return new Date((date+978307200)*1000).toLocaleTimeString('ru',{hour:'2-digit',minute:'2-digit'});}
let notified=new Set();
function refresh(){
  if(!client)return;
  const signed=client.signedIn;$('login').hidden=signed;$('chat').hidden=!signed;
  if(!signed){promptedAccount=undefined;return;}
  const state=client.state,peer=state.peer,profile=state.remoteProfile;
  for(const message of state.messages){
    const key=message.chatID+':'+message.id;
    if(!notified.has(key)&&!message.mine&&message.kind!=='profile'&&!message.deleted&&document.hidden&&Date.now()/1000-978307200-message.date<30&&globalThis.Notification?.permission==='granted'&&!state.webpushEnabled){
      if('serviceWorker' in navigator)navigator.serviceWorker.ready.then(reg=>reg.showNotification('stupidchat',{body:'Новое сообщение',tag:key,icon:'./icon-192.png',data:{chatID:message.chatID}})).catch(()=>{});
    }
    notified.add(key);
  }
  document.body.dataset.theme=state.theme||'dark';
  const name=peer?displayName(profile,client.badges?.[peer.id]?.username?'@'+client.badges[peer.id].username:peer.name):'Найди собеседника';
  $('header-name').textContent=peer?name:'Твой личный чат';
  if(client.badges?.[peer?.id]?.premium){const badge=document.createElement('span');badge.className='premium-badge';badge.textContent=' '+({star:'★',spark:'✦',orbit:'◉'}[client.badges[peer.id].badge]||'★');$('header-name').append(badge);}
  $('presence').textContent=peer?(client.online?'в сети':'личная переписка · шифрование на устройствах'):'Найди человека по @логину';
  avatar($('header-avatar'),profile,name);
  const appearance=state.chatStyles?.[peer?.id]||{};
  const conversation=document.querySelector('.conversation');conversation.style.backgroundImage=appearance.wallpaper&&/^data:image\/(jpeg|png|gif|webp);base64,[A-Za-z0-9+/=]+$/.test(appearance.wallpaper)?'url('+appearance.wallpaper+')':'none';conversation.style.backgroundSize='cover';conversation.style.setProperty('--chat-bg',appearance.background||'var(--bg)');conversation.style.setProperty('--chat-mine',appearance.bubble||'var(--mine)');conversation.style.setProperty('--chat-font',(appearance.font||16)+'px');conversation.style.setProperty('--chat-radius',(appearance.radius??15)+'px');
  const messages=client.activeMessages().filter(m=>m.kind!=='profile'&&!m.deleted);
  const peers=client.peers(),cards=document.createDocumentFragment();
  for(const contact of peers){
    const card=peerTemplate.cloneNode(true),contactProfile=state.peer?.id===contact.id?state.remoteProfile:state.remoteProfiles?.[contact.id],history=client.activeMessages(contact.id).filter(m=>m.kind!=='profile'&&!m.deleted),last=history.at(-1);
    card.id='';for(const element of card.querySelectorAll('[id]'))element.removeAttribute('id');card.dataset.chatId=contact.id;
    card.classList.toggle('selected',contact.id===state.peer?.id);card.querySelector('strong').textContent=displayName(contactProfile,contact.name);
    avatar(card.querySelector('.avatar'),contactProfile,contact.name);
    card.querySelector('.peer-info > span').textContent=last?.text||({photo:'Фото',video:'Видео',voice:'Голосовое'}[last?.kind])||'Напиши первое сообщение';
    const unread=history.filter(m=>!m.mine&&m.date>(state.lastReadByPeer?.[contact.id]??-Infinity)).length;
    const badge=card.querySelector('.online-dot');badge.hidden=unread===0;if(unread){badge.className='unread-badge';badge.textContent=String(unread);}
    card.onclick=()=>choosePeer(contact.id);cards.append(card);
  }
  $('peer-list').replaceChildren(peers.length?cards:peerTemplate.cloneNode(true));
  const signature=JSON.stringify(messages);if(signature===renderSignature)return;renderSignature=signature;
  const container=$('messages'),atBottom=container.scrollHeight-container.scrollTop-container.clientHeight<100,first=!container.querySelector('.bubble');
  if(!messages.length){container.replaceChildren(emptyTemplate.cloneNode(true));return;}
  const fragment=document.createDocumentFragment();let day;
  for(const message of messages){
    const date=new Date((message.date+978307200)*1000).toLocaleDateString('ru',{day:'numeric',month:'long'});
    if(day!==date){day=date;const marker=document.createElement('div');marker.className='day-label';marker.textContent=date;fragment.append(marker);}
    const bubble=document.createElement('article');bubble.className='bubble'+(message.mine?' mine':'');bubble.dataset.id=message.id;
    if(message.replyTo){const quote=document.createElement('div');quote.className='quote';quote.textContent=messages.find(m=>m.id===message.replyTo)?.text||'Ответ на сообщение';bubble.append(quote);}
    if(message.data){const kind=message.kind,media=document.createElement(kind==='photo'?'img':kind==='voice'?'audio':'video');media.src=mediaURL(client.state.account.id+":"+message.chatID+":"+message.id,message.data,kind);media.className='message-media';if(kind==='photo'){media.alt='Фото';media.loading='lazy';}else{media.controls=true;media.preload='metadata';}bubble.append(media);}
    if(message.text){const text=document.createElement('p');text.className='message-text';text.textContent=message.text;bubble.append(text);}
    const meta=document.createElement('div');meta.className='message-meta';const stamp=document.createElement('span');stamp.textContent=(message.edited?'изменено · ':'')+formatTime(message.date)+(message.delivery?' ◷':message.mine?' ✓':'');meta.append(stamp);
    const menu=document.createElement('button');menu.type='button';menu.textContent='···';menu.setAttribute('aria-label','Действия с сообщением');menu.onclick=()=>actions(message);meta.append(menu);bubble.append(meta);bubble.oncontextmenu=e=>{e.preventDefault();actions(message);};fragment.append(bubble);
  }
  container.replaceChildren(fragment);if(atBottom||first)container.scrollTop=container.scrollHeight;
}
async function poll(){
  if(!client||!client.signedIn||networkBusy||waitingActions||authBusy)return;
  networkBusy=true;
  try{await client.tick(true);$('status').textContent=client.progress||'Синхронизировано · сообщения зашифрованы';client.progress='';if(promptedAccount!==client.state.account.id&&!document.querySelector('dialog[open]')){promptedAccount=client.state.account.id;if(!hasDisplayName(client.state.profile.name))$('name-prompt').showModal();}}
  catch(error){client.online=false;$('status').textContent=error.message;}
  finally{networkBusy=false;refresh();if(client.signedIn&&client.state.outbox.length&&!client.sending)setTimeout(poll,150);}
}
function setSignup(value){signup=value;$('login-tab').classList.toggle('selected',!value);$('signup-tab').classList.toggle('selected',value);$('confirmation-row').hidden=!value;$('confirmation').required=value;$('password').autocomplete=value?'new-password':'current-password';$('auth-submit').textContent=value?'Создать аккаунт':'Войти в чат';$('auth-error').textContent='';}
$('login-tab').onclick=()=>setSignup(false);$('signup-tab').onclick=()=>setSignup(true);
$('auth-form').onsubmit=async event=>{
  event.preventDefault();if(!client||authBusy)return;
  if(signup&&$('password').value!==$('confirmation').value){$('auth-error').textContent='Пароли не совпадают';return;}
  authBusy=true;while(networkBusy)await new Promise(r=>setTimeout(r,100));$('auth-submit').disabled=true;$('auth-error').textContent='';$('auth-submit').textContent='Подключаемся…';
  try{await client.login($('username').value,$('password').value,signup);$('password').value='';$('confirmation').value='';clearMedia();renderSignature='';refresh();if(client.state.peer)openConversation();await poll();}
  catch(error){$('auth-error').textContent=error.message;}
  finally{authBusy=false;$('auth-submit').disabled=false;$('auth-submit').textContent=signup?'Создать аккаунт':'Войти в чат';poll();}
};
$('search-form').onsubmit=async event=>{
  event.preventDefault();waitingActions++;while(networkBusy)await new Promise(r=>setTimeout(r,100));waitingActions--;networkBusy=true;$('status').textContent='Ищем собеседника…';
  try{const user=await client.lookup($('tag').value);if(confirm('Начать переписку с '+user.name+'?')){await client.addPeer(user);clearReply();$('message').value=client.state.drafts?.[user.id]||'';renderSignature='';refresh();openConversation();}}
  catch(error){toast(error);}finally{networkBusy=false;poll();}
};
$('peer-card').onclick=openConversation;$('back').onclick=()=>document.body.classList.remove('conversation-open');
async function choosePeer(id){
  if(recorder?.state==='recording')return toast('Сначала заверши запись голосового сообщения');
  client.state.drafts||={};if(client.state.peer)client.state.drafts[client.state.peer.id]=$('message').value;
  try{await client.selectPeer(id);clearReply();$('message').value=client.state.drafts[id]||'';renderSignature='';refresh();openConversation();poll();}catch(error){toast(error);}
}
function clearReply(){replyTo=undefined;editTarget=undefined;$('reply-bar').hidden=true;$('message').placeholder='Сообщение…';}
$('cancel-reply').onclick=clearReply;
$('composer').onsubmit=async event=>{
  event.preventDefault();if(!client||!$('message').value.trim())return;
  const value=$('message').value;
  try{await client.queue(value,editTarget?'edit':'text',undefined,editTarget,replyTo);if($('message').value===value)$('message').value='';clearReply();$('message').style.height='auto';refresh();$('messages').scrollTop=$('messages').scrollHeight;poll();}
  catch(error){toast(error);}
};
$('message').onkeydown=event=>{if(event.key==='Enter'&&!event.shiftKey&&!event.isComposing&&!matchMedia('(pointer:coarse)').matches){event.preventDefault();$('composer').requestSubmit();}};
$('message').oninput=()=>{$('message').style.height='auto';$('message').style.height=Math.min(130,$('message').scrollHeight)+'px';};
$('attach').onclick=()=>$('attachment').click();
async function sendFile(file,intendedID=client.state.peer?.id){
  const intendedAccount=client.state.account.id;
  if(!file)return;if(file.size>14*1024*1024)throw Error('Максимальный размер вложения — 14 МБ');
  const kind=file.type.startsWith('image/')?'photo':file.type.startsWith('audio/')?'voice':file.type.startsWith('video/')?'video':null;
  if(!kind)throw Error('Выбери фото, видео или аудиофайл');
  const bytes=new Uint8Array(await file.arrayBuffer());if(client.state.account.id!==intendedAccount||!client.signedIn)throw Error('Аккаунт изменился до отправки файла');
  await client.queue('',kind,bytes,undefined,undefined,intendedID);refresh();poll();
}
$('attachment').onchange=async()=>{try{await sendFile($('attachment').files[0]);}catch(error){toast(error);}finally{$('attachment').value='';}};
$('record').onclick=async()=>{
  if(recorder?.state==='recording'){recorder.stop();return;}
  if(!client.state.peer)return toast('Сначала найди собеседника');
  if(!navigator.mediaDevices?.getUserMedia||!globalThis.MediaRecorder)return showInfo('Голосовые','Этот браузер не поддерживает запись. Можно прикрепить готовый аудиофайл.');
  try{
    const generation=++voiceGeneration;const intendedID=client.state.peer.id;stream=await navigator.mediaDevices.getUserMedia({audio:true});const chunks=[];recorder=new MediaRecorder(stream,{audioBitsPerSecond:64000});
    recorder.ondataavailable=event=>chunks.push(event.data);
    recorder.onstop=async()=>{stream.getTracks().forEach(track=>track.stop());$('record').classList.remove('recording');$('record').ariaLabel='Записать голосовое сообщение';clearTimeout(recorder.timer);try{try{recognizer?.stop();}catch{}const blob=new Blob(chunks,{type:recorder.mimeType});voiceDraft={file:new File([blob],'voice',{type:blob.type}),peer:intendedID};if(voiceDraftURL)URL.revokeObjectURL(voiceDraftURL);voiceDraftURL=URL.createObjectURL(blob);$('voice-preview').src=voiceDraftURL;$('voice-transcript').textContent=transcript;$('voice-dialog').showModal();}catch(error){toast(error);}};
    transcript='';if(transcribeLocally){try{const Recognition=globalThis.SpeechRecognition||globalThis.webkitSpeechRecognition;recognizer=new Recognition();recognizer.processLocally=true;recognizer.lang='ru-RU';recognizer.continuous=true;recognizer.onresult=event=>{if(generation!==voiceGeneration)return;transcript=Array.from(event.results).map(r=>r[0].transcript).join(' ');$('voice-transcript').textContent=transcript;};recognizer.onerror=()=>toast('Локальная расшифровка недоступна; аудио остаётся на устройстве');recognizer.start();}catch{recognizer=undefined;toast('Локальная расшифровка недоступна; запись продолжится без неё');}}
    recorder.start();recorder.timer=setTimeout(()=>{if(recorder.state==='recording')recorder.stop();},120000);$('record').classList.add('recording');$('record').ariaLabel='Остановить запись';toast('Идёт запись. Нажми ещё раз для прослушивания.');
  }catch(error){stream?.getTracks().forEach(track=>track.stop());toast(error);}
};
function actions(message){selected=message;$('action-preview').textContent=message.text||({photo:'Фото',video:'Видео',voice:'Голосовое'}[message.kind])||'Сообщение';$('edit-action').hidden=!message.mine||message.kind!=='text';$('delete-action').hidden=!message.mine;$('copy-action').hidden=!message.text;$('action-dialog').showModal();}
$('reply-action').onclick=()=>{replyTo=selected.id;editTarget=undefined;$('reply-text').textContent='Ответ: '+(selected.text||'Вложение');$('reply-bar').hidden=false;$('action-dialog').close();$('message').focus();};
$('copy-action').onclick=async()=>{try{await navigator.clipboard.writeText(selected.text);$('action-dialog').close();}catch(error){toast(error);}};
$('edit-action').onclick=()=>{editTarget=selected.id;replyTo=undefined;$('message').value=selected.text;$('reply-text').textContent='Редактирование сообщения';$('reply-bar').hidden=false;$('action-dialog').close();$('message').focus();};
$('delete-action').onclick=async()=>{if(!confirm('Удалить сообщение у обоих собеседников?'))return;try{await client.queue('','delete',undefined,selected.id);$('action-dialog').close();refresh();poll();}catch(error){toast(error);}};
$('security').onclick=async()=>{if(!client.state.peer)return showInfo('Шифрование','После добавления собеседника здесь появится общий код безопасности.');showInfo('Код безопасности','Сверьте этот код с собеседником по другому каналу:\n\n'+(await client.fingerprint()).match(/.{1,4}/g).join(' '));};
function previewProfile(){
  avatar($('profile-avatar'),profileDraft,'@'+client.state.username);
  const old=$('profile-banner').querySelector(':scope > img');old?.remove();
  if(profileDraft.banner){const image=document.createElement('img');image.src=mediaURL('banner:'+profileDraft.banner,profileDraft.banner,'photo');image.alt='Баннер';$('profile-banner').prepend(image);}
}
$('notifications').onclick=async()=>{try{if(!globalThis.Notification||!('PushManager' in window))return showInfo('Уведомления','Для уведомлений на iPhone установи PWA на главный экран.');const result=await Notification.requestPermission();if(result!=='granted')return toast('Уведомления не разрешены');const reg=await navigator.serviceWorker.ready;const config=await client.request('webpushkey/'+client.state.account.id);const key=un64(config.publicKey.replace(/-/g,'+').replace(/_/g,'/'));const sub=await reg.pushManager.getSubscription()||await reg.pushManager.subscribe({userVisibleOnly:true,applicationServerKey:key});await client.request('webpush/'+client.state.account.id,sub.toJSON());client.state.webpushEnabled=true;await client.save();toast('Уведомления включены. Текст сообщений в них не показывается.');}catch(error){toast(error);}};
$('grant-premium').onclick=async()=>{try{await client.request('grantpremium/'+client.state.account.id,{username:$('grant-tag').value,days:30});toast('Premium выдан на 30 дней');}catch(error){toast(error);}};
$('badge-choice').onchange=async()=>{try{client.subscription=await client.request('subscription/'+client.state.account.id,{badge:$('badge-choice').value});toast('Значок обновлён');}catch(error){toast(error);}};
$('settings').onclick=async()=>{try{client.subscription=await client.request('subscription/'+client.state.account.id);$('owner-controls').hidden=!client.subscription.owner;$('badge-choice').disabled=!client.subscription.premium;$('badge-choice').value=client.subscription.badge;}catch(error){toast(error);}profileDraft={...client.state.profile};$('profile-name').value=(hasDisplayName(profileDraft.name)?profileDraft.name:'');$('profile-bio').value=profileDraft.bio;$('profile-tag').textContent='@'+client.state.username;if(client.subscription?.premium){const badge=document.createElement('span');badge.className='premium-badge';badge.textContent=' '+({star:'★',spark:'✦',orbit:'◉'}[client.subscription.badge]||'★');$('profile-tag').append(badge);}$('theme').value=client.state.theme||'dark';previewProfile();$('profile-dialog').showModal();};
for(const [id,field] of [['avatar-file','avatar'],['banner-file','banner']])$(id).onchange=async()=>{const file=$(id).files[0];try{if(!file)return;if(!['image/jpeg','image/png','image/gif','image/webp'].includes(file.type))throw Error('Выбери JPG, PNG, GIF или WebP');if(file.size>1500000)throw Error('Изображение должно быть меньше 1,5 МБ');profileDraft[field]=b64(new Uint8Array(await file.arrayBuffer()));previewProfile();}catch(error){toast(error);}finally{$(id).value='';}};
$('profile-form').onsubmit=async event=>{event.preventDefault();profileDraft.name=$('profile-name').value.trim();profileDraft.bio=$('profile-bio').value.trim();if(!profileDraft.name)return;client.state.profile=profileDraft;client.state.profileDirty=true;client.state.theme=$('theme').value;await client.save();$('profile-dialog').close();refresh();poll();};
$('logout').onclick=async()=>{if(recorder?.state==='recording')return toast('Сначала заверши запись голосового сообщения');waitingActions++;while(networkBusy)await new Promise(r=>setTimeout(r,100));waitingActions--;networkBusy=true;try{if('serviceWorker' in navigator){const reg=await navigator.serviceWorker.ready;const sub=await reg.pushManager?.getSubscription();if(sub){await client.request('webpush/'+client.state.account.id,{endpoint:sub.endpoint,remove:true});await sub.unsubscribe();}}client.state.webpushEnabled=false;await client.logout();$('profile-dialog').close();clearReply();clearMedia();renderSignature='';refresh();}catch(error){toast(error);}finally{networkBusy=false;}};
for(const button of document.querySelectorAll('.close-dialog'))button.onclick=()=>button.closest('dialog').close();
addEventListener('beforeinstallprompt',event=>{event.preventDefault();installPrompt=event;});
for(const button of document.querySelectorAll('.install'))button.onclick=async()=>{if(installPrompt){await installPrompt.prompt();installPrompt=null;}else showInfo('Установить stupidchat','На iPhone: открой эту страницу в Safari → «Поделиться» → «На экран Домой».\n\nНа Mac: Safari → «Файл» → «Добавить в Dock».\n\nНа Windows: открой меню Edge или Chrome и выбери установку приложения.');};
function viewport(){if(window.visualViewport)document.documentElement.style.setProperty('--app-height',Math.round(visualViewport.height)+'px');}
visualViewport?.addEventListener('resize',viewport);viewport();
addEventListener('online',poll);document.addEventListener('visibilitychange',()=>{if(!document.hidden)poll();});
try{
  if(!window.isSecureContext||!crypto.subtle)throw Error('Для работы открой приложение по HTTPS.');
  const storage=await new EncryptedStorage().init(),config=await(await fetch('./connection.json')).json();client=await new Client(storage,config).init();
  client.onInbox=()=>refresh();
  client.onBackground=()=>refresh();
  client.onOutbox=()=>{refresh();if(client.signedIn&&client.state.outbox.length)setTimeout(poll,150);};
  client.notice=message=>{client.progress=message;$('status').textContent=message;};refresh();
  if(client.signedIn&&client.state.peer)openConversation();
  if('serviceWorker' in navigator)navigator.serviceWorker.register('./sw.js').catch(()=>{});
  setInterval(poll,3000);poll();
}catch(error){$('auth-error').textContent='Не удалось открыть приложение: '+error.message;$('auth-submit').disabled=true;}

$('customize-chat').onclick=()=>{if(!client.state.peer)return;const style=client.state.chatStyles?.[client.state.peer.id]||{};wallpaperDraft=style.wallpaper;$('chat-background').value=style.background||'#0e1726';$('chat-bubble').value=style.bubble||'#275b89';$('chat-font').value=style.font||16;$('chat-radius').value=style.radius??15;$('chat-style-dialog').showModal();};
$('chat-style-form').onsubmit=async event=>{event.preventDefault();client.state.chatStyles||={};client.state.chatStyles[client.state.peer.id]={background:$('chat-background').value,bubble:$('chat-bubble').value,font:Number($('chat-font').value),radius:Number($('chat-radius').value),wallpaper:wallpaperDraft};await client.save();$('chat-style-dialog').close();refresh();};

$('local-transcription').onclick=()=>{const Recognition=globalThis.SpeechRecognition||globalThis.webkitSpeechRecognition;if(!Recognition||!('processLocally' in new Recognition()))return showInfo('Локальная расшифровка','Этот браузер не предоставляет распознавание на устройстве. Голосовые не отправляются стороннему сервису.');transcribeLocally=!transcribeLocally;toast(transcribeLocally?'Локальная расшифровка включена':'Расшифровка выключена');};
$('voice-cancel').onclick=()=>{voiceGeneration++;recognizer?.abort();voiceDraft=undefined;$('voice-preview').pause();$('voice-dialog').close();if(voiceDraftURL)URL.revokeObjectURL(voiceDraftURL);};
$('voice-send').onclick=async()=>{if(!voiceDraft)return;try{await sendFile(voiceDraft.file,voiceDraft.peer);$('voice-cancel').click();}catch(error){toast(error);}};

$('chat-wallpaper').onchange=async()=>{const file=$('chat-wallpaper').files[0];if(!file)return;if(!['image/jpeg','image/png','image/gif','image/webp'].includes(file.type)||file.size>3000000)return toast('Выбери изображение до 3 МБ');wallpaperDraft='data:'+file.type+';base64,'+b64(new Uint8Array(await file.arrayBuffer()));};

navigator.connection?.addEventListener('change',()=>{if(client?.signedIn)client.discover(true).then(poll).catch(()=>{});});

function showPeerProfile(){
 const peer=client.state.peer;if(!peer)return;const profile=client.state.remoteProfile||{},tag=client.badges?.[peer.id]?.username||(peer.name?.startsWith('@')?peer.name.slice(1):'');
 $('peer-profile-name').textContent=displayName(profile,tag?'@'+tag:peer.name);$('peer-profile-tag').textContent=tag?'@'+tag:'Логин пока не получен';$('peer-profile-bio').textContent=profile.bio||'Нет описания';avatar($('peer-profile-avatar'),{...profile,name:displayName(profile,tag?'@'+tag:peer.name)},peer.name);
 const banner=$('peer-profile-banner');banner.style.backgroundImage=profile.banner?'url('+mediaURL('banner:'+profile.banner,profile.banner,'photo')+')':'none';$('peer-profile-status').textContent=client.online?'В сети':'Не в сети';$('peer-profile-dialog').showModal();
}
$('header-profile').onclick=showPeerProfile;
$('set-name').onclick=()=>{$('name-prompt').close();$('settings').click();$('profile-name').focus();};
$('later-name').onclick=()=>$('name-prompt').close();

const installedVersion=__BUILD_VERSION__;
$('app-version').textContent='stupidchat Web · '+installedVersion;
let updateAvailable=false,lastUpdateCheck=0;
function canUpdate(){return client?.signedIn&&!networkBusy&&!authBusy&&!waitingActions&&recorder?.state!=='recording'&&!voiceDraft&&!document.querySelector('dialog[open]')&&!$('message').value.trim()&&!editTarget&&!replyTo;}
async function applyUpdate(){if(!canUpdate()){toast('Заверши запись, отправь черновик и закрой открытые окна — затем обновление установится.');return;}await client.save();location.reload();}
async function checkUpdate(){
 if(Date.now()-lastUpdateCheck<60000)return;lastUpdateCheck=Date.now();
 try{const response=await fetch('./version.json?t='+Date.now(),{cache:'no-store'});if(!response.ok)return;const {version}=await response.json();if(typeof version==='string'&&/^\d+\.\d+\.\d+$/.test(version)&&version!==installedVersion){updateAvailable=true;$('update-app').hidden=false;try{const reg=await navigator.serviceWorker.getRegistration();await reg?.update();}catch{}if(canUpdate())await applyUpdate();}}catch{}
}
$('update-app').onclick=applyUpdate;
setInterval(()=>{if(updateAvailable&&canUpdate())applyUpdate();else checkUpdate();},60000);
document.addEventListener('visibilitychange',()=>{if(!document.hidden){lastUpdateCheck=0;checkUpdate();}});
checkUpdate();
