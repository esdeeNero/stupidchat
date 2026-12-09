export const hasDisplayName=name=>!!name?.trim()&&!['Я','Собеседник'].includes(name.trim());
export const displayName=(profile,tag)=>hasDisplayName(profile?.name)?profile.name.trim():(tag&&hasDisplayName(tag)?tag:profile?.username?'@'+profile.username:'Пользователь');
import {b64,privateKey,publicKey,vaultOpen,vaultSeal,verifyEndpoint,derive,sharedKey,seal,open,digest,un64,validatePeerKey} from './crypto.js';
const empty=()=>({messages:[],outbox:[],profile:{name:'',bio:''},remoteProfile:{name:'Собеседник',bio:''}});
export const now=()=>Date.now()/1000-978307200;
export class Client {
  constructor(storage,config){this.storage=storage;this.config=config;this.state=empty();this.downloads=new Map();this.lastDiscovery=0;this.notice=()=>{};this.online=false;this.peerKeys=new Map();}
  async init(){this.state=await this.storage.load()||empty();this.migrate();return this;}
  save(){this.migrate();return this.storage.save(this.state);}
  get signedIn(){return !!this.state.username&&!this.state.locked;}
  async discover(force=false){
    if(!this.config||(!force&&Date.now()-this.lastDiscovery<60000))return;
    this.lastDiscovery=Date.now();
    for(const url of this.config.discovery){try {
      const requestURL=new URL(url);requestURL.searchParams.set('v',Math.floor(Date.now()/15000));
      const response=await fetch(requestURL,{cache:'no-store',credentials:'omit',headers:{Accept:'application/vnd.github.raw+json'},signal:AbortSignal.timeout(10000)});
      if(!response.ok)continue;
      const signed=verifyEndpoint(await response.json(),this.config.publicKey,this.state.endpointIssued||0);
      const health=await fetch(signed.url+'/health',{credentials:'omit',cache:'no-store',headers:signed.url.includes('.serveousercontent.com')?{'serveo-skip-browser-warning':'true'}:{},signal:AbortSignal.timeout(10000)});
      if(!health.ok||(await health.json()).ok!==true)continue;
      this.state.server=signed.url;this.state.endpointIssued=signed.issuedAt;return;
    }catch{}}
    if(!this.state.server)throw Error('Сервер пока недоступен. Повторим подключение.');
  }
  async request(path,body,query,retry=true){
    const url=new URL(path,this.state.server+'/');if(query)url.search=new URLSearchParams(query);
    const headers={'Content-Type':'application/json'};if(url.hostname.endsWith('.serveousercontent.com'))headers['serveo-skip-browser-warning']='true';
    if(this.state.account)headers.Authorization='Bearer '+this.state.account.token;
    let response;
    try {response=await fetch(url,{method:body===undefined?'GET':'POST',body:body===undefined?undefined:JSON.stringify(body),headers,credentials:'omit',cache:'no-store',signal:AbortSignal.timeout(15000)});}
    catch(error){if(retry){await this.discover(true);return this.request(path,body,query,false);}throw Error('Нет связи с сервером. Сообщения остаются в очереди.');}
    if(retry&&[502,503,504].includes(response.status)){await this.discover(true);return this.request(path,body,query,false);}
    let result;try{result=await response.json();}catch{result={};}
    if(!response.ok){
      if(response.status===401&&!path.startsWith('auth/')){this.state.locked=true;this.subscription=undefined;this.badges={};await this.save();}
      const error=Error(result.error||'Сервер временно недоступен ('+response.status+')');error.status=response.status;throw error;
    }
    return result;
  }
  async login(username,password,signup=false){
    await this.finishBackground();
    username=username.trim().toLowerCase().replace(/^@/,'');
    if(!/^[a-z0-9_]{3,32}$/.test(username))throw Error('Логин: 3–32 латинских буквы, цифры или _.');
    if(password.length<12||password.length>128)throw Error('Пароль должен содержать 12–128 символов.');
    await this.discover(true);
    const previous=this.state;let candidate;
    try{
      let payload={username,password};
      if(signup){
        candidate={...empty(),server:this.state.server,endpointIssued:this.state.endpointIssued,identity:privateKey()};
        this.state=candidate;
        candidate.account=await this.request('register',{}, {public:'1'});
        payload.mailbox=candidate.account.id;
        payload.vault=await vaultSeal({identity:candidate.identity,name:candidate.profile.name},password);
      }
      const reply=await this.request(signup?'auth/signup':'auth/login',payload);
      const vault=await vaultOpen(reply.vault,password);
      await this.storage.save(previous);
      const stored=reply.id===previous.account?.id?previous:await this.storage.load('account:'+reply.id);
      const restored=stored||candidate||empty();
      this.state={...restored,server:this.state.server,endpointIssued:this.state.endpointIssued,identity:vault.identity,account:{id:reply.id,token:reply.token},username:reply.username,locked:false};
      if(!stored){this.state.profile={...this.state.profile,name:vault.name};this.state.peer=vault.peer||this.state.peer;}
      this.downloads.clear();this.peerKeys.clear();this.subscription=undefined;this.badges={};this.badgeChecked=0;this.tagsChecked=undefined;this.migrate();
      await this.request('directory/'+reply.id,{key:publicKey(vault.identity)});
      await this.save();
    }catch(error){this.state=previous;throw error;}
  }
  async logout(){await this.finishBackground();await this.request('auth/logout',{});this.state.locked=true;this.subscription=undefined;this.badges={};await this.save();}
  async lookup(tag){const user=await this.request('lookup/'+encodeURIComponent(tag.trim().replace(/^@/,'').toLowerCase()),undefined,{account:this.state.account.id});if(user.id===this.state.account.id)throw Error('Это ваш аккаунт');return user;}
  peers(){const all=[...(this.state.contacts||[])];if(this.state.peer&&!all.some(p=>p.id===this.state.peer.id))all.push(this.state.peer);return all.sort((a,b)=>((a.chatID||'')+':'+a.id)<((b.chatID||'')+':'+b.id)?-1:((a.chatID||'')+':'+a.id)>((b.chatID||'')+':'+b.id)?1:0);}
  activeMessages(id=this.state.peer?.id){return this.state.messages.filter(m=>(m.chatID??this.state.peer?.id)===id);}
  migrate(){
    this.state.contacts||=[];if(this.state.peer&&!this.state.contacts.some(p=>p.id===this.state.peer.id))this.state.contacts.push(this.state.peer);
    for(const message of this.state.messages)message.chatID??=this.state.peer?.id||'__unassigned__';
    this.state.remoteProfiles||={};this.state.remoteProfileDates||={};this.state.lastReadByPeer||={};
    if(this.state.changes){const changes={};for(const event of Object.values(this.state.changes)){event.chatID??=this.state.peer?.id||'__unassigned__';changes[event.chatID+':'+event.target]=event;}this.state.changes=changes;}
    if(this.state.peer){this.state.remoteProfiles[this.state.peer.id]=this.state.remoteProfile;if(this.state.remoteProfileDate)this.state.remoteProfileDates[this.state.peer.id]=this.state.remoteProfileDate;}
  }
  validatePeer(peer){
    if(!peer||typeof peer.id!=='string'||!/^[A-Za-z0-9_-]{16,128}$/.test(peer.id)||peer.id===this.state.account.id||un64(peer.key).length!==32)throw Error('Недопустимый контакт');
    validatePeerKey(this.state.identity,peer.key);
    const known=this.peers().find(p=>p.id===peer.id);if(known&&known.key!==peer.key)throw Error('Ключ контакта изменился. Контакт не заменён. Сверьте код безопасности.');
  }
  async addPeer(peer){this.validatePeer(peer);this.migrate();if(!this.peers().some(p=>p.id===peer.id)){if(this.peers().length>=256)throw Error('Достигнут предел 256 контактов');this.state.contacts.push(peer);}await this.selectPeer(peer.id);}
  async selectPeer(id){
    this.migrate();const peer=this.peers().find(p=>p.id===id);if(!peer)throw Error('Контакт не найден');
    this.state.peer=peer;this.state.remoteProfile=this.state.remoteProfiles[id]||{name:peer.name,bio:''};this.state.remoteProfileDate=this.state.remoteProfileDates[id];
    this.state.lastReadByPeer[id]=now();this.online=false;this.badgeChecked=0;await this.save();
  }
  async peerKey(peer){const cacheKey=this.state.account.id+':'+peer.id+':'+peer.key;if(!this.peerKeys.has(cacheKey))this.peerKeys.set(cacheKey,await sharedKey(this.state.identity,peer,this.state.account.id));return this.peerKeys.get(cacheKey);}
  async key(salt){return derive(this.state.identity,salt,this.state.account.id);}
  snapshot(){
    this.migrate();const messages=this.state.messages.map(m=>{const copy={...m};delete copy.delivery;return copy;}).sort((a,b)=>((a.chatID||'')+':'+a.id)<((b.chatID||'')+':'+b.id)?-1:((a.chatID||'')+':'+a.id)>((b.chatID||'')+':'+b.id)?1:0);
    this.migrate();return {messages:messages.filter(m=>m.chatID===this.state.peer?.id),otherMessages:messages.filter(m=>m.chatID!==this.state.peer?.id),peer:this.state.peer,remoteProfile:this.state.remoteProfile,remoteProfileDate:this.state.remoteProfileDate,contacts:this.peers(),remoteProfiles:this.state.remoteProfiles,remoteProfileDates:this.state.remoteProfileDates};
  }
  merge(snapshot){
    this.migrate();const contacts=[...(snapshot.contacts||[])];if(snapshot.peer&&!contacts.some(p=>p.id===snapshot.peer.id))contacts.push(snapshot.peer);
    for(const peer of contacts)this.validatePeer(peer);
    if(new Set([...this.peers(),...contacts].map(p=>p.id)).size>256)throw Error('Достигнут предел 256 контактов');
    for(const peer of contacts)if(!this.peers().some(p=>p.id===peer.id))this.state.contacts.push(peer);
    const id=m=>(m.chatID||'__unassigned__')+':'+m.id,all=new Map(this.state.messages.map(m=>[id(m),m]));
    for(const original of [...snapshot.messages,...(snapshot.otherMessages||[])]){const incoming={...original,chatID:original.chatID||snapshot.peer?.id||'__unassigned__'},local=all.get(id(incoming));if(local&&local.mine!==incoming.mine)continue;if(!local||(!local.deleted&&(incoming.deleted||(incoming.edited??incoming.date)>(local.edited??local.date))))all.set(id(incoming),incoming);}
    this.state.messages=[...all.values()].sort((a,b)=>a.date-b.date||a.id.localeCompare(b.id));
    this.state.peer||=snapshot.peer||this.peers()[0];
    const profiles={...snapshot.remoteProfiles},dates={...snapshot.remoteProfileDates};
    if(snapshot.peer&&snapshot.remoteProfileDate){profiles[snapshot.peer.id]=snapshot.remoteProfile;dates[snapshot.peer.id]=snapshot.remoteProfileDate;}
    for(const [peer,profile] of Object.entries(profiles))if(this.peers().some(p=>p.id===peer)&&(!this.state.remoteProfiles[peer]||(dates[peer]??-Infinity)>(this.state.remoteProfileDates[peer]??-Infinity))){this.state.remoteProfiles[peer]=profile;if(dates[peer]!==undefined)this.state.remoteProfileDates[peer]=dates[peer];}
    if(this.state.peer){this.state.remoteProfile=this.state.remoteProfiles[this.state.peer.id]||{name:this.state.peer.name,bio:''};this.state.remoteProfileDate=this.state.remoteProfileDates[this.state.peer.id];}
    for(const [key,event] of Object.entries(this.state.changes||{}))if(this.state.messages.some(m=>m.id===event.target&&m.chatID===event.chatID)){this.apply(event);delete this.state.changes[key];}
  }
  async download(info,endpoint,limit){
    if(!info.id||!Number.isInteger(info.parts)||info.parts<1||info.parts>limit)throw Error('Недопустимый размер снимка');
    if(info.body)return info.body;
    const name=endpoint+':'+info.id;
    for(const key of this.downloads.keys())if(key.startsWith(endpoint+':')&&key!==name)this.downloads.delete(key);
    const parts=this.downloads.get(name)||new Map();this.downloads.set(name,parts);
    const missing=Array.from({length:info.parts},(_,i)=>i).filter(i=>!parts.has(i)).slice(0,4);
    const fetched=await Promise.all(missing.map(async i=>[i,(await this.request(endpoint+'/'+this.state.account.id,undefined,{revision:info.revision,index:i})).body]));
    for(const [i,body] of fetched)parts.set(i,body);
    if(parts.size!==info.parts){this.notice('Синхронизация: '+Math.round(parts.size/info.parts*100)+'%');return null;}
    this.downloads.delete(name);return Array.from({length:info.parts},(_,i)=>parts.get(i)).join('');
  }
  async upload(field,endpoint){
    const upload=this.state[field],total=Math.ceil(upload.body.length/8192),indices=Array.from({length:Math.min(4,total-upload.next)},(_,i)=>i+upload.next);
    try {
      const replies=await Promise.all(indices.map(index=>this.request(endpoint+'/'+this.state.account.id,{id:upload.id,base:upload.base,index,total,body:upload.body.slice(index*8192,(index+1)*8192)})));
      const complete=replies.find(r=>r.complete);
      if(complete){delete this.state[field];return complete;}
      upload.next+=indices.length;this.notice('Синхронизация: '+Math.round(upload.next/total*100)+'%');return null;
    } catch(error){if(error.status===409)delete this.state[field];throw error;}
    finally{await this.save();}
  }
  async historyHash(snapshot){return digest({...snapshot,contacts:snapshot.contacts?.map(p=>({id:p.id,key:p.key,name:""})).sort((a,b)=>a.id<b.id?-1:a.id>b.id?1:0),messages:[...snapshot.messages,...(snapshot.otherMessages||[])].sort((a,b)=>((a.chatID||'')+':'+a.id)<((b.chatID||'')+':'+b.id)?-1:((a.chatID||'')+':'+a.id)>((b.chatID||'')+':'+b.id)?1:0),otherMessages:undefined,peer:undefined,remoteProfile:{name:'Я',bio:''},remoteProfileDate:undefined});}
  async syncHistory(background=false){
    if(background&&this.state.outbox?.some(m=>!m.silent))return;
    if(background&&this.state.historyHash&&!this.state.historyUpload&&![...this.downloads.keys()].some(k=>k.startsWith('historypiece:'))&&Date.now()-(this.lastHistoryCheck||0)<60000)return;
    this.lastHistoryCheck=Date.now();
    const info=await this.request('selfhistory/'+this.state.account.id);
    if(info.revision<(this.state.historyRevision||0))throw Error('Сервер вернул прежнюю версию истории');
    if(info.revision!==(this.state.historyRevision||0)){
      delete this.state.historyUpload;
      const body=await this.download(info,'historypiece',8192);if(!body)return;
      const snapshot=open(body,await this.key('stupidchat-self-history-v1'),info.id);
      this.merge(snapshot);this.state.historyRevision=info.revision;this.state.historyHash=await this.historyHash(snapshot);await this.save();
    }
    const snapshot=this.snapshot(),hash=await this.historyHash(snapshot);
    if(!this.state.historyUpload){
      if((!snapshot.messages.length&&!snapshot.otherMessages?.length)||hash===this.state.historyHash)return;
      const id=crypto.randomUUID(),body=seal(snapshot,await this.key('stupidchat-self-history-v1'),id);
      if(body.length>64*1024*1024)throw Error('История больше 64 МБ');
      this.state.historyUpload={id,base:info.revision,body,hash,next:0};await this.save();
    }
    const hashSent=this.state.historyUpload.hash,reply=await this.upload('historyUpload','historychunk');
    if(reply){this.state.historyRevision=reply.revision;this.state.historyHash=hashSent;await this.save();}
  }
  async syncProfile(){
    const info=await this.request('selfprofile/'+this.state.account.id);
    if(this.state.profileDirty){
      if(!this.state.profileUpload){const id=crypto.randomUUID(),profile=this.state.profile,hash=await digest(profile),body=seal({profile},await this.key('stupidchat-self-profile-v1'),id);if(body.length>6*1024*1024)throw Error('Профиль слишком большой');this.state.profileUpload={id,base:info.revision,body,hash,next:0};}
      const hash=this.state.profileUpload.hash,reply=await this.upload('profileUpload','selfchunk');
      if(reply){this.state.profileRevision=reply.revision;this.state.profileDirty=hash!==await digest(this.state.profile);await this.save();}return;
    }
    if(!info.revision||info.revision===this.state.profileRevision)return;
    const body=await this.download(info,'selfpiece',768);if(!body)return;
    const snapshot=open(body,await this.key('stupidchat-self-profile-v1'),info.id);
    if(!this.state.profileDirty){this.state.profile=snapshot.profile;this.state.profileRevision=info.revision;await this.save();}
  }
  apply(event){
    const chatID=event.chatID||this.state.peer?.id,changeKey=chatID+':'+event.target;
    const local=this.state.messages.find(m=>m.id===event.target&&(m.chatID||this.state.peer?.id)===chatID);
    if(!local){this.state.changes||={};const old=this.state.changes[changeKey];if(!old||(!old.deleted&&old.kind!=='delete'&&event.date>=old.date))this.state.changes[changeKey]=event;return;}
    if(local.mine!==event.mine)return;
    if(event.kind==='delete'){local.deleted=true;local.text='';delete local.data;}
    else if(event.kind==='edit'&&local.kind==='text'&&!local.deleted&&event.date>=(local.edited||0)){local.text=event.text;local.edited=event.date;}
  }
  async queue(text='',kind='text',data,target,replyTo,intendedID=this.state.peer?.id){
    const peer=this.peers().find(p=>p.id===intendedID),account=this.state.account?.id;
    if(!peer)throw Error('Сначала найдите собеседника по @логину');
    const message={id:crypto.randomUUID(),text,kind,date:now(),mine:true,chatID:peer.id};if(kind==='profile')message.profile={...this.state.profile,username:this.state.username};if(data)message.data=b64(data);if(target)message.target=target;if(replyTo)message.replyTo=replyTo;
    if(target&&!this.state.messages.some(m=>m.id===target&&m.chatID===peer.id&&m.mine&&!m.deleted&&(kind==='delete'||(kind==='edit'&&m.kind==='text'&&text.trim()))))throw Error('Можно изменять только свои сообщения');
    if(this.state.outbox.length>=50)throw Error('Дождитесь отправки сообщений из очереди');
    const body=seal(message,await this.peerKey(peer),message.id);
    if(this.state.account?.id!==account||this.state.locked)throw Error('Аккаунт изменился до отправки');
    if(body.length>28*1024*1024)throw Error('Вложение слишком большое');
    if(target)this.apply(message);else {const local={...message,delivery:'pending'};delete local.profile;this.state.messages.push(local);}
    this.state.outbox.push({id:message.id,recipient:peer.id,body,next:0,pieceSize:32768,silent:!!target||kind==='profile'});await this.save();
  }
  async flush(){
    if(this.state.outbox.length&&this.directoryAccount!==this.state.account.id){await this.request('directory/'+this.state.account.id,{key:publicKey(this.state.identity)});this.directoryAccount=this.state.account.id;}
    const item=[...this.state.outbox].sort((a,b)=>a.body.length-b.body.length)[0];if(!item)return;
    let complete=false;const query=item.silent?{silent:'1'}:undefined,size=item.pieceSize||8192;
    if(item.body.length<=size){await this.request('send/'+item.recipient,{id:item.id,body:item.body},query);complete=true;}
    else {
      const total=Math.ceil(item.body.length/size),start=item.next||0,indices=Array.from({length:Math.min(4,total-start)},(_,i)=>start+i);
      const replies=await Promise.all(indices.map(index=>this.request('chunk/'+item.recipient,{id:item.id,index,total,body:item.body.slice(index*size,(index+1)*size)},query)));
      complete=replies.some(reply=>reply.complete);if(!complete)item.next=(start+indices.length)%total;
    }
    if(complete){this.state.outbox=this.state.outbox.filter(m=>m.id!==item.id);const m=this.state.messages.find(m=>m.id===item.id&&m.chatID===item.recipient&&m.mine);if(m)delete m.delivery;}
    await this.save();
  }
  async inbox(){
    const peer=this.state.peer;
    const account=this.state.account.id,info=await this.request('inbox/'+account,undefined,{small:'1',chunked:'1',mirror:'1',peer:peer?.id||''});this.online=info.peerOnline;
    const ack=[];
    for(const envelope of info.messages){
      let body=envelope.body;
      if(envelope.parts){
        if(envelope.parts<1||envelope.parts>3584)throw Error('Недопустимый размер сообщения');
        const parts=this.downloads.get(envelope.id)||new Map();this.downloads.set(envelope.id,parts);
        const missing=Array.from({length:envelope.parts},(_,i)=>i).filter(i=>!parts.has(i)).slice(0,4);
        for(const [i,piece] of await Promise.all(missing.map(async index=>[index,(await this.request('piece/'+account,undefined,{small:'1',message:envelope.id,index})).body])))parts.set(i,piece);
        if(parts.size!==envelope.parts)continue;body=Array.from({length:envelope.parts},(_,i)=>parts.get(i)).join('');
      }
      let message,contact;
      const candidates=this.peers();
      const descriptor=envelope.outgoing ? envelope.outgoingTo:envelope.sender;
      if(descriptor&&!candidates.some(p=>p.id===descriptor.id)){try{this.validatePeer(descriptor);candidates.push(descriptor);}catch{}}
      for(const candidate of candidates){try{const decoded=open(body,await this.peerKey(candidate),envelope.id);if(decoded.id===envelope.id){message=decoded;contact=candidate;break;}}catch{}}
      if(!message)continue;
      if(!this.peers().some(p=>p.id===contact.id)){this.state.contacts.push(contact);if(!this.state.peer){this.state.peer=contact;this.state.remoteProfile={name:contact.name,bio:''};}}
      message.mine=!!envelope.outgoing;message.chatID=contact.id;delete message.delivery;
      if(!envelope.outgoing&&message.profile&&message.date>=(this.state.remoteProfileDates?.[contact.id]??-Infinity)){this.state.remoteProfiles||={};this.state.remoteProfileDates||={};this.state.remoteProfiles[contact.id]=message.profile;this.state.remoteProfileDates[contact.id]=message.date;if(this.state.peer?.id===contact.id){this.state.remoteProfile=message.profile;this.state.remoteProfileDate=message.date;}}delete message.profile;
      if(['edit','delete'].includes(message.kind))this.apply(message);
      else if(!this.state.messages.some(m=>m.id===message.id&&m.chatID===contact.id)){this.state.messages.push(message);const changeKey=contact.id+':'+message.id;if(this.state.changes?.[changeKey]){this.apply(this.state.changes[changeKey]);delete this.state.changes[changeKey];}}
      ack.push(envelope.id);this.downloads.delete(envelope.id);
    }
    if(ack.length){this.state.messages.sort((a,b)=>a.date-b.date);this.onInbox?.();await this.save();await this.request('ack/'+account,{ids:ack});}
  }
  async finishBackground(){await Promise.allSettled([this.sending,this.syncing].filter(Boolean));}
  async tick(detach=false){
    if(!this.signedIn)return;
    if(!this.state.server)await this.discover();
    else if(!this.discovering)this.discovering=this.discover().catch(()=>{}).finally(()=>{this.discovering=undefined;});
    await this.inbox();
    if(!this.sending)this.sending=this.flush().catch(error=>this.notice('Исходящие остаются в очереди: '+error.message)).finally(()=>{this.sending=undefined;this.onOutbox?.();});
    if(!this.syncing)this.syncing=this.maintenance().catch(error=>this.notice('Фоновая синхронизация будет повторена: '+error.message)).finally(()=>{this.syncing=undefined;this.onBackground?.();});
    if(!detach)await this.finishBackground();
  }
  async maintenance(){
    try{if(this.state.peer&&Date.now()-(this.badgeChecked||0)>30000){this.badges||={};this.badges[this.state.peer.id]=await this.request('peerbadge/'+this.state.account.id,undefined,{peer:this.state.peer.id});this.badgeChecked=Date.now();}}catch{}
    await this.syncProfile();await this.syncHistory(true);
    const missing=this.peers().filter(p=>!this.state.remoteProfiles?.[p.id]?.username),signature=missing.map(p=>p.id).sort().join(',');
    if(signature&&signature!==this.tagsChecked){const {tags}=await this.request('contacttags/'+this.state.account.id,{ids:missing.map(p=>p.id)});for(const [id,username] of Object.entries(tags)){this.state.remoteProfiles[id]={...(this.state.remoteProfiles[id]||{}),username};if(this.state.peer?.id===id)this.state.remoteProfile={...this.state.remoteProfile,username};}this.tagsChecked=signature;await this.save();}
    if(this.state.peer){const hash=await digest(this.state.profile),id=this.state.peer.id;this.state.ownProfilePublished||={};const old=this.state.ownProfilePublished[id];if(!old||old.hash!==hash||Date.now()-old.date>86400000){await this.queue('','profile');this.state.ownProfilePublished[id]={hash,date:Date.now()};await this.save();}}
  }
  async fingerprint(){const keys=[this.state.account.id+":"+publicKey(this.state.identity),this.state.peer.id+":"+this.state.peer.key].sort().join('|');const bytes=new Uint8Array(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(keys)));return [...bytes].map(b=>b.toString(16).padStart(2,'0')).join('');}
}
