import {random,utf8,text} from './crypto.js';
export class EncryptedStorage {
  async init(){
    this.db=await new Promise((resolve,reject)=>{const r=indexedDB.open('stupidchat',1);r.onupgradeneeded=()=>r.result.createObjectStore('vault');r.onsuccess=()=>resolve(r.result);r.onerror=()=>reject(r.error);});
    this.key=await this.get('key');
    if(!this.key){this.key=await crypto.subtle.generateKey({name:'AES-GCM',length:256},false,['encrypt','decrypt']);await this.put('key',this.key);}
    return this;
  }
  get(name){return new Promise((resolve,reject)=>{const r=this.db.transaction('vault').objectStore('vault').get(name);r.onsuccess=()=>resolve(r.result);r.onerror=()=>reject(r.error);});}
  put(name,value){return new Promise((resolve,reject)=>{const tx=this.db.transaction('vault','readwrite');tx.objectStore('vault').put(value,name);tx.oncomplete=()=>resolve();tx.onerror=()=>reject(tx.error);tx.onabort=()=>reject(tx.error);});}
  async load(name='active'){const stored=await this.get(name);if(!stored)return null;return JSON.parse(text(await crypto.subtle.decrypt({name:'AES-GCM',iv:stored.nonce,additionalData:utf8(name)},this.key,stored.cipher)));}
  save(state){
    const copy=JSON.stringify(state);
    const perform=async()=>{const state=JSON.parse(copy);
    const write=async name=>{const nonce=random(12),cipher=await crypto.subtle.encrypt({name:'AES-GCM',iv:nonce,additionalData:utf8(name)},this.key,utf8(JSON.stringify(state)));await this.put(name,{nonce,cipher});};
    if(state.account)await write('account:'+state.account.id);
    await write('active');};
    this.pending=(this.pending||Promise.resolve()).catch(()=>{}).then(perform);return this.pending;
  }
}
