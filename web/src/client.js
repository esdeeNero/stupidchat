import {b64,privateKey,publicKey,vaultOpen,vaultSeal,verifyEndpoint,derive,sharedKey,seal,open,digest,un64} from './crypto.js';
const empty=()=>({messages:[],outbox:[],profile:{name:'Я',bio:'На связи, в своём ритме'},remoteProfile:{name:'Собеседник',bio:'На связи, в своём ритме'}});
export const now=()=>Date.now()/1000-978307200;
export class Client {
  constructor(storage,config){this.storage=storage;this.config=config;this.state=empty();this.downloads=new Map();this.lastDiscovery=0;this.notice=()=>{};this.online=false;}
  async init(){this.state=await this.storage.load()||empty();return this;}
  save(){return this.storage.save(this.state);}
  get signedIn(){return !!this.state.username&&!this.state.locked;}
  async discover(force=false){
    if(!this.config||(!force&&Date.now()-this.lastDiscovery<60000))return;
    this.lastDiscovery=Date.now();
    for(const url of this.config.discovery){try {
      const requestURL=new URL(url);requestURL.searchParams.set('v',Math.floor(Date.now()/15000));
      const response=await fetch(requestURL,{cache:'no-store',credentials:'omit',headers:{Accept:'application/vnd.github.raw+json'},signal:AbortSignal.timeout(10000)});
      if(!response.ok)continue;
      const signed=verifyEndpoint(await response.json(),this.config.publicKey,this.state.endpointIssued||0);
      const health=await fetch(signed.url+'/health',{credentials:'omit',cache:'no-store',signal:AbortSignal.timeout(10000)});
      if(!health.ok||(await health.json()).ok!==true)continue;
      this.state.server=signed.url;this.state.endpointIssued=signed.issuedAt;return;
    }catch{}}
    if(!this.state.server)throw Error('Сервер пока недоступен. Mac владельца должен быть подключён к интернету.');
  }
  async request(path,body,query,retry=true){
    const url=new URL(path,this.state.server+'/');if(query)url.search=new URLSearchParams(query);
    const headers={'Content-Type':'application/json'};
    if(this.state.account)headers.Authorization='Bearer '+this.state.account.token;
    let response;
    try {response=await fetch(url,{method:body===undefined?'GET':'POST',body:body===undefined?undefined:JSON.stringify(body),headers,credentials:'omit',cache:'no-store',signal:AbortSignal.timeout(30000)});}
    catch(error){if(retry){await this.discover(true);return this.request(path,body,query,false);}throw Error('Нет связи с сервером. Сообщения остаются в очереди.');}
    if(retry&&[502,503,504].includes(response.status)){await this.discover(true);return this.request(path,body,query,false);}
    let result;try{result=await response.json();}catch{result={};}
    if(!response.ok){
      if(response.status===401&&!path.startsWith('auth/')){this.state.locked=true;await this.save();}
      const error=Error(result.error||'Сервер временно недоступен ('+response.status+')');error.status=response.status;throw error;
    }
    return result;
  }
  async login(username,password,signup=false){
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
      this.downloads.clear();
      await this.request('directory/'+reply.id,{key:publicKey(vault.identity)});
      await this.save();
    }catch(error){this.state=previous;throw error;}
  }
  async logout(){await this.request('auth/logout',{});this.state.locked=true;await this.save();}
  async lookup(tag){const user=await this.request('lookup/'+encodeURIComponent(tag.trim().replace(/^@/,'').toLowerCase()),undefined,{account:this.state.account.id});if(user.id===this.state.account.id)throw Error('Это ваш аккаунт');return user;}
  async addPeer(peer){if(this.state.peer&&this.state.peer.id!==peer.id)throw Error('Сейчас поддерживается один собеседник. Текущая переписка сохранена.');this.state.peer=peer;await this.save();}
  async key(salt){return derive(this.state.identity,salt,this.state.account.id);}
  snapshot(){
    const messages=this.state.messages.map(m=>{const copy={...m};delete copy.delivery;return copy;}).sort((a,b)=>a.id<b.id?-1:a.id>b.id?1:0);
    return {messages,peer:this.state.peer,remoteProfile:this.state.remoteProfile,remoteProfileDate:this.state.remoteProfileDate};
  }
  merge(snapshot){
    if(this.state.peer&&snapshot.peer&&this.state.peer.id!==snapshot.peer.id)throw Error('На устройствах выбраны разные собеседники. История сохранена отдельно.');
    const all=new Map(this.state.messages.map(m=>[m.id,m]));
    for(const incoming of snapshot.messages){const local=all.get(incoming.id);if(!local||(!local.deleted&&(incoming.deleted||(incoming.edited??incoming.date)>(local.edited??local.date))))all.set(incoming.id,incoming);}
    this.state.messages=[...all.values()].sort((a,b)=>a.date-b.date||a.id.localeCompare(b.id));
    this.state.peer||=snapshot.peer;
    if((snapshot.remoteProfileDate??-Infinity)>(this.state.remoteProfileDate??-Infinity)){this.state.remoteProfile=snapshot.remoteProfile;this.state.remoteProfileDate=snapshot.remoteProfileDate;}
    for(const [id,event] of Object.entries(this.state.changes||{}))if(this.state.messages.some(m=>m.id===id)){this.apply(event);delete this.state.changes[id];}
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
  async syncHistory(){
    const info=await this.request('selfhistory/'+this.state.account.id);
    if(info.revision<(this.state.historyRevision||0))throw Error('Сервер вернул прежнюю версию истории');
    if(info.revision!==(this.state.historyRevision||0)){
      delete this.state.historyUpload;
      const body=await this.download(info,'historypiece',8192);if(!body)return;
      const snapshot=open(body,await this.key('stupidchat-self-history-v1'),info.id);
      this.merge(snapshot);this.state.historyRevision=info.revision;this.state.historyHash=await digest(snapshot);await this.save();
    }
    const snapshot=this.snapshot(),hash=await digest(snapshot);
    if(!this.state.historyUpload){
      if(!snapshot.messages.length||hash===this.state.historyHash)return;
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
    const local=this.state.messages.find(m=>m.id===event.target);
    if(!local){this.state.changes||={};const old=this.state.changes[event.target];if(!old||(!old.deleted&&old.kind!=='delete'&&event.date>=old.date))this.state.changes[event.target]=event;return;}
    if(event.kind==='delete'){local.deleted=true;local.text='';delete local.data;}
    else if(!local.deleted&&event.date>=(local.edited||0)){local.text=event.text;local.edited=event.date;}
  }
  async queue(text='',kind='text',data,target,replyTo){
    if(!this.state.peer)throw Error('Сначала найдите собеседника по @логину');
    const message={id:crypto.randomUUID(),text,kind,date:now(),mine:true};if(data)message.data=b64(data);if(target)message.target=target;if(replyTo)message.replyTo=replyTo;
    if(target&&!this.state.messages.some(m=>m.id===target&&m.mine&&!m.deleted))throw Error('Можно изменять только свои сообщения');
    if(this.state.outbox.length>=50)throw Error('Дождитесь отправки сообщений из очереди');
    const body=seal(message,await sharedKey(this.state.identity,this.state.peer,this.state.account.id),message.id);
    if(body.length>28*1024*1024)throw Error('Вложение слишком большое');
    if(target)this.apply(message);else this.state.messages.push({...message,delivery:'pending'});
    this.state.outbox.push({id:message.id,recipient:this.state.peer.id,body,next:0,pieceSize:32768,silent:!!target});await this.save();
  }
  async flush(){
    const item=[...this.state.outbox].sort((a,b)=>a.body.length-b.body.length)[0];if(!item)return;
    let complete=false;const query=item.silent?{silent:'1'}:undefined,size=item.pieceSize||8192;
    if(item.body.length<=size){await this.request('send/'+item.recipient,{id:item.id,body:item.body},query);complete=true;}
    else {
      const total=Math.ceil(item.body.length/size),start=item.next||0,indices=Array.from({length:Math.min(4,total-start)},(_,i)=>start+i);
      const replies=await Promise.all(indices.map(index=>this.request('chunk/'+item.recipient,{id:item.id,index,total,body:item.body.slice(index*size,(index+1)*size)},query)));
      complete=replies.some(reply=>reply.complete);if(!complete)item.next=(start+indices.length)%total;
    }
    if(complete){this.state.outbox=this.state.outbox.filter(m=>m.id!==item.id);const m=this.state.messages.find(m=>m.id===item.id);if(m)delete m.delivery;}
    await this.save();
  }
  async inbox(){
    const peer=this.state.peer;if(!peer)return;
    const account=this.state.account.id,info=await this.request('inbox/'+account,undefined,{small:'1',chunked:'1',peer:peer.id});this.online=info.peerOnline;
    const ack=[],key=await sharedKey(this.state.identity,peer,account);
    for(const envelope of info.messages){
      if(this.state.messages.some(m=>m.id===envelope.id)){ack.push(envelope.id);continue;}
      let body=envelope.body;
      if(envelope.parts){
        if(envelope.parts<1||envelope.parts>3584)throw Error('Недопустимый размер сообщения');
        const parts=this.downloads.get(envelope.id)||new Map();this.downloads.set(envelope.id,parts);
        const missing=Array.from({length:envelope.parts},(_,i)=>i).filter(i=>!parts.has(i)).slice(0,4);
        for(const [i,piece] of await Promise.all(missing.map(async index=>[index,(await this.request('piece/'+account,undefined,{small:'1',message:envelope.id,index})).body])))parts.set(i,piece);
        if(parts.size!==envelope.parts)continue;body=Array.from({length:envelope.parts},(_,i)=>parts.get(i)).join('');
      }
      const message=open(body,key,envelope.id);if(message.id!==envelope.id)throw Error('Неверный ID сообщения');
      message.mine=false;delete message.delivery;
      if(message.profile&&message.date>=(this.state.remoteProfileDate||-Infinity)){this.state.remoteProfile=message.profile;this.state.remoteProfileDate=message.date;}delete message.profile;
      if(['edit','delete'].includes(message.kind))this.apply(message);
      else {this.state.messages.push(message);if(this.state.changes?.[message.id]){this.apply(this.state.changes[message.id]);delete this.state.changes[message.id];}}
      ack.push(envelope.id);this.downloads.delete(envelope.id);
    }
    if(ack.length){this.state.messages.sort((a,b)=>a.date-b.date);await this.save();await this.request('ack/'+account,{ids:ack});}
  }
  async tick(){if(!this.signedIn)return;await this.discover();await this.flush();await this.inbox();await this.syncProfile();await this.syncHistory();}
  async fingerprint(){const keys=[publicKey(this.state.identity),this.state.peer.key].sort().join('');const bytes=new Uint8Array(await crypto.subtle.digest('SHA-256',new TextEncoder().encode(keys)));return [...bytes].map(b=>b.toString(16).padStart(2,'0')).join('');}
}
