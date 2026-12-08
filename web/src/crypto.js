import {chacha20poly1305} from '@noble/ciphers/chacha.js';
import {x25519,ed25519} from '@noble/curves/ed25519.js';
export const utf8=s=>new TextEncoder().encode(s);
export const text=b=>new TextDecoder('utf-8',{fatal:true}).decode(b);
export const un64=s=>Uint8Array.from(atob(s),c=>c.charCodeAt(0));
export function b64(bytes){let s='';for(let i=0;i<bytes.length;i+=8192)s+=String.fromCharCode(...bytes.subarray(i,i+8192));return btoa(s);}
export function concat(...parts){const out=new Uint8Array(parts.reduce((n,p)=>n+p.length,0));let i=0;for(const p of parts){out.set(p,i);i+=p.length;}return out;}
export const random=n=>crypto.getRandomValues(new Uint8Array(n));
export function validatePeerKey(identity,key){x25519.getSharedSecret(un64(identity),un64(key));}
export const publicKey=identity=>b64(x25519.getPublicKey(un64(identity)));
export const privateKey=()=>b64(random(32));
export function seal(plain,key,id){const nonce=random(12);return b64(concat(nonce,chacha20poly1305(key,nonce,utf8(id)).encrypt(utf8(JSON.stringify(plain)))));}
export function open(body,key,id){const bytes=un64(body);return JSON.parse(text(chacha20poly1305(key,bytes.subarray(0,12),utf8(id)).decrypt(bytes.subarray(12))));}
export async function derive(identity,salt,info){
  const key=await crypto.subtle.importKey('raw',un64(identity),'HKDF',false,['deriveBits']);
  return new Uint8Array(await crypto.subtle.deriveBits({name:'HKDF',hash:'SHA-256',salt:utf8(salt),info:utf8(info)},key,256));
}
export async function sharedKey(identity,peer,account){
  const shared=x25519.getSharedSecret(un64(identity),un64(peer.key));
  return derive(b64(shared),'Tiho-v1',[account,peer.id].sort().join(':'));
}
async function passwordKey(password,salt){
  const key=await crypto.subtle.importKey('raw',utf8(password),'PBKDF2',false,['deriveKey']);
  return crypto.subtle.deriveKey({name:'PBKDF2',hash:'SHA-256',salt,iterations:600000},key,{name:'AES-GCM',length:256},false,['encrypt','decrypt']);
}
export async function vaultOpen(body,password){
  const bytes=un64(body),key=await passwordKey(password,bytes.subarray(0,16));
  const plain=await crypto.subtle.decrypt({name:'AES-GCM',iv:bytes.subarray(16,28),additionalData:utf8('stupidchat-vault-v1')},key,bytes.subarray(28));
  return JSON.parse(text(plain));
}
export async function vaultSeal(vault,password){
  const salt=random(16),nonce=random(12),key=await passwordKey(password,salt);
  const cipher=await crypto.subtle.encrypt({name:'AES-GCM',iv:nonce,additionalData:utf8('stupidchat-vault-v1')},key,utf8(JSON.stringify(vault)));
  return b64(concat(salt,nonce,new Uint8Array(cipher)));
}
export function verifyEndpoint(envelope,pinnedKey,lastIssued=0){
  const payload=un64(envelope.payload);
  if(!ed25519.verify(un64(envelope.signature),payload,un64(pinnedKey)))throw Error('Неверная подпись адреса сервера');
  const info=JSON.parse(text(payload)),url=new URL(info.url),now=Date.now()/1000;
  if(url.protocol!=='https:'||url.username||url.password||url.search||url.hash||url.pathname!=='/'||info.issuedAt<Math.max(now-86400,lastIssued)||info.issuedAt>now+300)throw Error('Адрес сервера устарел или недопустим');
  return info;
}
export async function digest(value){return b64(new Uint8Array(await crypto.subtle.digest('SHA-256',utf8(canonical(value)))));}
export function canonical(value){if(Array.isArray(value))return '['+value.map(canonical).join(',')+']';if(value&&typeof value==='object')return '{'+Object.keys(value).filter(k=>value[k]!==undefined).sort().map(k=>JSON.stringify(k)+':'+canonical(value[k])).join(',')+'}';return JSON.stringify(value);}
