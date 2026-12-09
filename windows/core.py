"""Wire-compatible Windows client. Keys/history are protected with Windows DPAPI."""
import base64
import hashlib
import json
import os
import pathlib
import re
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from cryptography.hazmat.primitives.ciphers.aead import AESGCM, ChaCha20Poly1305

EPOCH = 978307200
VERSION = "0.11.1"


def b64(data):
    return base64.b64encode(data).decode()


def un64(value):
    return base64.b64decode(value, validate=True)


def encode(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode()


def vault_seal(identity, name, password, peer=None):
    salt=os.urandom(16)
    key=hashlib.pbkdf2_hmac("sha256",password.encode(),salt,600000,32)
    nonce=os.urandom(12)
    return b64(salt+nonce+AESGCM(key).encrypt(nonce,encode({"identity":b64(identity),"name":name,"peer":peer}),b"stupidchat-vault-v1"))


def vault_open(value, password):
    data=un64(value)
    key=hashlib.pbkdf2_hmac("sha256",password.encode(),data[:16],600000,32)
    return json.loads(AESGCM(key).decrypt(data[16:28],data[28:],b"stupidchat-vault-v1"))


def dpapi(data, decrypt=False):
    import ctypes
    from ctypes import wintypes
    if sys.platform=="darwin":
        from mac_keychain import storage_key
        key=storage_key()
        if decrypt:
            return AESGCM(key).decrypt(data[:12],data[12:],b"stupidchat-desktop-v1")
        nonce=os.urandom(12)
        return nonce+AESGCM(key).encrypt(nonce,data,b"stupidchat-desktop-v1")
    if os.name!="nt":
        raise RuntimeError("Поддерживаются Windows и macOS.")
    class Blob(ctypes.Structure):
        _fields_=[("size",wintypes.DWORD),("data",ctypes.POINTER(ctypes.c_ubyte))]
    buffer=ctypes.create_string_buffer(data)
    source=Blob(len(data),ctypes.cast(buffer,ctypes.POINTER(ctypes.c_ubyte)))
    result=Blob()
    crypt=ctypes.WinDLL("crypt32",use_last_error=True)
    fn=crypt.CryptUnprotectData if decrypt else crypt.CryptProtectData
    fn.restype=wintypes.BOOL
    fn.argtypes=[ctypes.POINTER(Blob),ctypes.c_void_p if decrypt else wintypes.LPCWSTR,
                 ctypes.c_void_p,ctypes.c_void_p,ctypes.c_void_p,wintypes.DWORD,ctypes.POINTER(Blob)]
    second=None if decrypt else "stupidchat"
    if not fn(ctypes.byref(source),second,None,None,None,1,ctypes.byref(result)):
        raise ctypes.WinError(ctypes.get_last_error())
    try:return ctypes.string_at(result.data,result.size)
    finally:
        kernel=ctypes.WinDLL("kernel32",use_last_error=True)
        kernel.LocalFree.argtypes=[ctypes.c_void_p]
        kernel.LocalFree(ctypes.cast(result.data,ctypes.c_void_p))


def has_display_name(name):
    return bool(str(name or '').strip()) and str(name).strip() not in ('Я','Собеседник')
def display_name(profile, fallback='Пользователь'):
    name=profile.get('name','')
    return name.strip() if has_display_name(name) else ('@'+profile['username'] if profile.get('username') else fallback if has_display_name(fallback) else 'Пользователь')

class Client:
    def __init__(self, path=None, load=True):
        default=pathlib.Path.home()/"Library/Application Support/stupidchat-desktop" if sys.platform=="darwin" else pathlib.Path(os.getenv("LOCALAPPDATA","."))/"stupidchat"
        self.path=path or default/"account.sealed"
        self.state={"server":"","accessKey":"","messages":[],"outbox":[],"profile":{"name":"","bio":"На связи, в своём ритме"}}
        self.locked=True
        self.online=None
        self.downloads={}
        self.peer_keys={}
        self.subscription={}
        self.peer_badge={}
        self.entitlement_check=0
        self.history_check=0
        self.discovery_attempt=0
        self.discovery_time=self.state.get("endpointIssued",0)
        if load and self.path.exists():
            self.state=json.loads(dpapi(self.path.read_bytes(),True))
        self.config={}
        config=pathlib.Path(__file__).with_name("public-connection.json")
        if config.exists():self.config=json.loads(config.read_text())
        if not self.state["server"]:self.state["server"]=self.config.get("server","")
        self.migrate_chats()
        self.locked=bool(self.state.get("locked",not bool(self.state.get("username") and self.state.get("account"))))

    def save(self):
        self.migrate_chats()
        cipher=dpapi(encode(self.state))
        self.path.parent.mkdir(parents=True,exist_ok=True)
        fd,temp=tempfile.mkstemp(dir=self.path.parent,prefix=".account-")
        try:
            with os.fdopen(fd,"wb") as stream:
                stream.write(cipher);stream.flush();os.fsync(stream.fileno())
            os.replace(temp,self.path)
        finally:
            if os.path.exists(temp):os.unlink(temp)

    def discover(self, force=False):
        if self.state.get("manualServer") or not self.config or (not force and time.time()-self.discovery_attempt<60):return
        self.discovery_attempt=time.time()
        for url in self.config.get("discovery",[]):
            try:
                url+=("&" if "?" in url else "?")+"v="+str(int(time.time()/15))
                request=urllib.request.Request(url,headers={"Accept":"application/vnd.github.raw+json","User-Agent":"stupidchat"})
                with urllib.request.urlopen(request,timeout=8) as response:envelope=json.load(response)
                payload=un64(envelope["payload"])
                Ed25519PublicKey.from_public_bytes(un64(self.config["publicKey"])).verify(un64(envelope["signature"]),payload)
                info=json.loads(payload)
                parsed=urllib.parse.urlsplit(info["url"])
                if parsed.scheme!="https" or not parsed.hostname or parsed.path not in ("","/") or parsed.username or parsed.query or parsed.fragment:continue
                if not max(time.time()-86400,self.discovery_time)<=info["issuedAt"]<=time.time()+300:continue
                with urllib.request.urlopen(info["url"]+"/health",timeout=8) as health:
                    if health.status!=200 or not json.load(health).get("ok"):continue
                if not self.state.get("manualServer"):
                    self.state["server"]=info["url"];self.state["discovered"]=info["url"]
                    self.discovery_time=info["issuedAt"];self.state["endpointIssued"]=info["issuedAt"]
                return
            except Exception:
                continue

    def request(self, path, body=None, query=None, retry=True):
        base=self.state["server"].rstrip("/")
        parsed=urllib.parse.urlsplit(base)
        local=parsed.hostname in ("localhost","127.0.0.1")
        if parsed.scheme!="https" and not (local and parsed.scheme=="http"):
            raise ValueError("Укажите HTTPS-адрес сервера Mac.")
        url=base+"/"+path
        if query:url+="?"+urllib.parse.urlencode(query)
        headers={"Content-Type":"application/json","User-Agent":"stupidchat/"+VERSION,"X-Tiho-Access":self.state.get("accessKey","")}
        if self.state.get("account"):headers["Authorization"]="Bearer "+self.state["account"]["token"]
        if parsed.hostname and parsed.hostname.endswith(".serveousercontent.com"):headers["serveo-skip-browser-warning"]="true"
        req=urllib.request.Request(url,data=encode(body) if body is not None else None,headers=headers)
        try:
            with urllib.request.urlopen(req,timeout=20) as response:return json.load(response)
        except urllib.error.HTTPError as error:
            if retry and error.code in (502,503,504):
                error.close()
                self.discover(True)
                return self.request(path,body,query,False)
            if error.code==401 and not path.startswith("auth/"):self.locked=True
            try:message=json.load(error).get("error","HTTP "+str(error.code))
            except Exception:message=("Сервер временно недоступен. Повторите вход через несколько секунд." if error.code in (502,503,504) else "HTTP "+str(error.code))
            raise RuntimeError(message) from error
        except (urllib.error.URLError,TimeoutError):
            if retry:
                self.discover(True)
                if self.state["server"]!=base:return self.request(path,body,query,False)
            raise

    def public_key(self):
        private=X25519PrivateKey.from_private_bytes(un64(self.state["identity"]))
        return b64(private.public_key().public_bytes(serialization.Encoding.Raw,serialization.PublicFormat.Raw))

    def login(self, username, password, signup=False):
        username=username.strip().lower().lstrip("@")
        if not 12<=len(password)<=128:raise ValueError("Пароль должен содержать 12–128 символов.")
        self.discover(True)
        previous=self.state.copy()
        try:
            if signup:
                if not self.state.get("account"):
                    self.state["account"]=self.request("register",{},query=None if self.state.get("accessKey") else {"public":"1"})
                if not self.state.get("identity"):
                    self.state["identity"]=b64(X25519PrivateKey.generate().private_bytes(serialization.Encoding.Raw,serialization.PrivateFormat.Raw,serialization.NoEncryption()))
                payload={"username":username,"password":password,"mailbox":self.state["account"]["id"],
                         "vault":vault_seal(un64(self.state["identity"]),self.state["profile"]["name"],password,self.state.get("peer"))}
            else:payload={"username":username,"password":password}
            reply=self.request("auth/signup" if signup else "auth/login",payload)
            restored=vault_open(reply["vault"],password)
            old=self.state.get("account",{}).get("id")
            if old and old!=reply["id"]:
                # Preserve the old account in an independently protected local file.
                archive=self.path.with_name(hashlib.sha256(old.encode()).hexdigest()+".sealed")
                archive.write_bytes(dpapi(encode(self.state)))
                self.state=json.loads(dpapi(self.path.with_name(hashlib.sha256(reply["id"].encode()).hexdigest()+".sealed").read_bytes(),True)) if self.path.with_name(hashlib.sha256(reply["id"].encode()).hexdigest()+".sealed").exists() else {"server":self.state["server"],"accessKey":self.state.get("accessKey",""),"discovered":self.state.get("discovered"),"messages":[],"outbox":[],"profile":{"name":restored["name"],"bio":""},"peer":restored.get("peer")}
                for key in ("profileRevision","profileHash","historyRevision","historyHash","historyUpload"):self.state.pop(key,None)
            self.state["identity"]=restored["identity"]
            self.state["account"]={"id":reply["id"],"token":reply["token"]}
            self.state["username"]=reply["username"]
            if not old:self.state["peer"]=restored.get("peer")
            self.migrate_chats();self.peer_keys.clear();self.subscription={};self.peer_badge={};self.entitlement_check=0
            self.request("directory/"+reply["id"],{"key":self.public_key()})
            self.state["locked"]=False;self.save();self.locked=False
        except Exception:
            self.state=previous
            raise

    def lookup(self, tag):
        return self.request("lookup/"+urllib.parse.quote(tag.strip().lower().lstrip("@")),query={"account":self.state["account"]["id"]})

    def peers(self):
        peers=list(self.state.get("contacts",[]))
        peer=self.state.get("peer")
        if peer and not any(p["id"]==peer["id"] for p in peers):peers.append(peer)
        return sorted(peers,key=lambda p:p["id"])

    def migrate_chats(self):
        self.state.setdefault("contacts",[])
        peer=self.state.get("peer")
        if peer and not any(p["id"]==peer["id"] for p in self.state["contacts"]):self.state["contacts"].append(peer)
        for message in self.state["messages"]:message.setdefault("chatID",peer["id"] if peer else "__unassigned__")
        self.state.setdefault("remoteProfiles",{});self.state.setdefault("remoteProfileDates",{})
        if peer:
            self.state["remoteProfiles"][peer["id"]]=self.state.get("remoteProfile",{"name":peer["name"],"bio":""})
            if self.state.get("remoteProfileDate") is not None:self.state["remoteProfileDates"][peer["id"]]=self.state["remoteProfileDate"]
        changes={}
        for event in self.state.get("changes",{}).values():
            event.setdefault("chatID",peer["id"] if peer else "__unassigned__")
            changes[event["chatID"]+":"+event["target"]]=event
        self.state["changes"]=changes

    def active_messages(self,ident=None):
        ident=ident or (self.state.get("peer") or {}).get("id")
        return [m for m in self.state["messages"] if m.get("chatID",(self.state.get("peer") or {}).get("id"))==ident]

    def validate_peer(self,user):
        if user["id"]==self.state["account"]["id"] or not re.fullmatch(r"[A-Za-z0-9_-]{16,128}",user["id"]) or len(un64(user["key"]))!=32:raise ValueError("Недопустимый контакт")
        self.shared_key(user)
        existing=next((p for p in self.peers() if p["id"]==user["id"]),None)
        if existing and existing["key"]!=user["key"]:raise ValueError("Ключ контакта изменился. Контакт не заменён. Сверьте код безопасности.")

    def add_peer(self, user):
        self.validate_peer(user);self.migrate_chats()
        if not any(p["id"]==user["id"] for p in self.peers()):
            if len(self.peers())>=256:raise ValueError("Достигнут предел 256 контактов")
            self.state["contacts"].append(user)
        self.select_peer(user["id"])

    def select_peer(self,ident):
        self.migrate_chats();peer=next(p for p in self.peers() if p["id"]==ident)
        self.state["peer"]=peer;self.state["remoteProfile"]=self.state["remoteProfiles"].get(ident,{"name":peer["name"],"bio":""})
        self.state["remoteProfileDate"]=self.state["remoteProfileDates"].get(ident)
        self.online=None;self.entitlement_check=0;self.save()

    def shared_key(self,peer=None):
        peer=peer or self.state.get("peer")
        if not peer:raise ValueError("Сначала найдите собеседника по @логину.")
        cache=(self.state["identity"],self.state["account"]["id"],peer["id"],peer["key"])
        if cache not in self.peer_keys:
            secret=X25519PrivateKey.from_private_bytes(un64(self.state["identity"])).exchange(X25519PublicKey.from_public_bytes(un64(peer["key"])))
            context=":".join(sorted([self.state["account"]["id"],peer["id"]])).encode()
            self.peer_keys[cache]=HKDF(algorithm=hashes.SHA256(),length=32,salt=b"Tiho-v1",info=context).derive(secret)
        return self.peer_keys[cache]

    def queue(self,text="",kind="text",data=None,target=None):
        if not self.state.get("peer"):raise ValueError("Сначала найдите собеседника")
        mid=str(uuid.uuid4()).upper()
        message={"id":mid,"text":text,"kind":kind,"date":time.time()-EPOCH,"mine":True,"chatID":self.state["peer"]["id"]}
        if data is not None:
            if len(data)>18*1024*1024:raise ValueError("Вложение больше 18 МБ.")
            message["data"]=b64(data)
        if kind=="profile":message["profile"]={**self.state["profile"],"username":self.state.get("username")}
        if target:
            if not any(m["id"]==target and m["mine"] and not m.get("deleted") and (kind=="delete" or (kind=="edit" and m["kind"]=="text" and text.strip())) for m in self.active_messages()):raise ValueError("Можно изменять только свои сообщения этого чата")
            message["target"]=target
        nonce=os.urandom(12)
        body=b64(nonce+ChaCha20Poly1305(self.shared_key()).encrypt(nonce,encode(message),mid.encode()))
        self.state["outbox"].append({"recipient":self.state["peer"]["id"],"id":mid,"body":body,"next":0,"silent":bool(target) or kind=="profile"})
        if target:self.apply(message)
        else:self.state["messages"].append({k:v for k,v in {**message,"delivery":"pending"}.items() if k!="profile"})
        self.save()

    def apply(self,message):
        for old in self.state["messages"]:
            if old["id"]==message.get("target") and old.get("chatID",self.state["peer"]["id"])==message.get("chatID",self.state["peer"]["id"]) and old["mine"]==message["mine"]:
                if message["kind"]=="delete":old.update(deleted=True,text="",data=None)
                elif message["kind"]=="edit" and old["kind"]=="text" and not old.get("deleted") and message["date"]>=old.get("edited",0):old.update(text=message["text"],edited=message["date"])
                return
        changes=self.state.setdefault("changes",{});key=message.get("chatID",self.state["peer"]["id"])+":"+message["target"]
        previous=changes.get(key)
        if not previous or (previous["kind"]!="delete" and (message["kind"]=="delete" or message["date"]>previous["date"])):changes[key]=message

    def flush_one(self):
        pending=self.state["outbox"]
        if not pending:return
        item=min(pending,key=lambda x:len(x["body"]))
        body=item["body"]
        query={"silent":"1"} if item.get("silent") else None
        if len(body)<=8192:
            self.request("send/"+item["recipient"],{"id":item["id"],"body":body},query=query)
            complete=True
        else:
            total=(len(body)+8191)//8192
            index=min(item["next"],total-1)
            reply=self.request("chunk/"+item["recipient"],{"id":item["id"],"index":index,"total":total,"body":body[index*8192:(index+1)*8192]},query=query)
            complete=reply["complete"]
            item["next"]=(index+1)%total
        if complete:
            pending.remove(item)
            for message in self.state["messages"]:
                if message["id"]==item["id"] and message.get("chatID")==item["recipient"] and message["mine"]:message.pop("delivery",None)
        self.save()

    def set_profile_name(self,name):
        name=name.strip()
        if not 1<=len(name)<=64:raise ValueError('Имя: от 1 до 64 символов')
        self.sync_profile()
        account=self.state['account']['id'];info=self.request('selfprofile/'+account)
        if info['revision']!=self.state.get('profileRevision',0):raise ValueError('Профиль ещё загружается. Попробуйте через несколько секунд.')
        profile={**self.state['profile'],'name':name};mid=str(uuid.uuid4());nonce=os.urandom(12)
        key=HKDF(algorithm=hashes.SHA256(),length=32,salt=b'stupidchat-self-profile-v1',info=account.encode()).derive(un64(self.state['identity']))
        body=b64(nonce+ChaCha20Poly1305(key).encrypt(nonce,encode({'profile':profile}),mid.encode()));parts=[body[i:i+8192] for i in range(0,len(body),8192)]
        for index,piece in enumerate(parts):reply=self.request('selfchunk/'+account,{'id':mid,'base':info['revision'],'index':index,'total':len(parts),'body':piece})
        self.state['profile']=profile;self.state['profileRevision']=reply['revision'];self.save()
        if self.state.get('peer'):self.queue(kind='profile')

    def sync_profile(self):
        account=self.state["account"]["id"]
        info=self.request("selfprofile/"+account)
        if not info["revision"] or info["revision"]==self.state.get("profileRevision"):return
        body=info.get("body","")
        cache=self.downloads.setdefault("profile:"+info["id"],{})
        if not body:
            for index in [i for i in range(info["parts"]) if i not in cache][:4]:
                cache[index]=self.request("selfpiece/"+account,query={"revision":info["revision"],"index":index})["body"]
            if len(cache)!=info["parts"]:return
            body="".join(cache[i] for i in range(info["parts"]))
        cipher=un64(body)
        key=HKDF(algorithm=hashes.SHA256(),length=32,salt=b"stupidchat-self-profile-v1",info=account.encode()).derive(un64(self.state["identity"]))
        snapshot=json.loads(ChaCha20Poly1305(key).decrypt(cipher[:12],cipher[12:],info["id"].encode()))
        self.state["profile"]=snapshot["profile"];self.state["profileRevision"]=info["revision"]
        self.downloads.pop("profile:"+info["id"],None);self.save()

    def history_snapshot(self):
        self.migrate_chats()
        messages=[{k:v for k,v in m.items() if k!="delivery"} for m in self.state["messages"]]
        active=(self.state.get("peer") or {}).get("id")
        result={"messages":sorted([m for m in messages if m.get("chatID")==active],key=lambda m:(m.get("chatID",""),m["id"])),"otherMessages":sorted([m for m in messages if m.get("chatID")!=active],key=lambda m:(m.get("chatID",""),m["id"])),
                "remoteProfile":self.state.get("remoteProfile",{"name":"Собеседник","bio":"На связи, в своём ритме"}),"contacts":self.peers(),"remoteProfiles":self.state["remoteProfiles"],"remoteProfileDates":self.state["remoteProfileDates"]}
        if self.state.get("peer"):result["peer"]=self.state["peer"]
        if self.state.get("remoteProfileDate") is not None:result["remoteProfileDate"]=self.state["remoteProfileDate"]
        return result

    def sync_history(self,background=False):
        if background and any(not item.get("silent") for item in self.state.get("outbox",[])):return
        if background and self.state.get("historyHash") and not self.state.get("historyUpload") and not any(k.startswith("history:") for k in self.downloads) and time.time()-self.history_check<60:return
        self.history_check=time.time()
        account=self.state["account"]["id"]
        key=HKDF(algorithm=hashes.SHA256(),length=32,salt=b"stupidchat-self-history-v1",info=account.encode()).derive(un64(self.state["identity"]))
        info=self.request("selfhistory/"+account)
        revision=info["revision"]
        if revision<self.state.get("historyRevision",0):raise ValueError("Сервер вернул прежнюю версию истории")
        def digest(value):
            canonical={**value,"messages":sorted(value["messages"]+value.get("otherMessages",[]),key=lambda m:(m.get("chatID",""),m["id"])),"remoteProfile":{"name":"Я","bio":"На связи, в своём ритме"}}
            if "contacts" in canonical:canonical["contacts"]=sorted([{"id":p["id"],"key":p["key"],"name":""} for p in canonical["contacts"]],key=lambda p:p["id"])
            for field in ("peer","otherMessages","remoteProfileDate"):canonical.pop(field,None)
            return hashlib.sha256(json.dumps(canonical,ensure_ascii=False,sort_keys=True,separators=(",",":")).encode()).hexdigest()
        if revision!=self.state.get("historyRevision",0):
            self.state.pop("historyUpload",None)
            if not 1<=info["parts"]<=8192:raise ValueError("Invalid history size")
            cache_id="history:"+info["id"]
            for old in list(self.downloads):
                if old.startswith("history:") and old!=cache_id:self.downloads.pop(old)
            cache=self.downloads.setdefault(cache_id,{})
            body=info.get("body","")
            if not body:
                for index in [i for i in range(info["parts"]) if i not in cache][:32]:
                    cache[index]=self.request("historypiece/"+account,query={"revision":revision,"index":index})["body"]
                if len(cache)!=info["parts"]:return
                body="".join(cache[i] for i in range(info["parts"]))
            cipher=un64(body)
            snapshot=json.loads(ChaCha20Poly1305(key).decrypt(cipher[:12],cipher[12:],info["id"].encode()))
            self.migrate_chats()
            contacts=list(snapshot.get("contacts",[]));peer=snapshot.get("peer")
            if peer and not any(p["id"]==peer["id"] for p in contacts):contacts.append(peer)
            for contact in contacts:self.validate_peer(contact)
            if len({p["id"] for p in self.peers()+contacts})>256:raise ValueError("Достигнут предел 256 контактов")
            for contact in contacts:
                if not any(p["id"]==contact["id"] for p in self.peers()):self.state["contacts"].append(contact)
            message_key=lambda m:(m.get("chatID","__unassigned__"),m["id"])
            messages={message_key(m):m for m in self.state["messages"]}
            for original in snapshot["messages"]+snapshot.get("otherMessages",[]):
                incoming={**original,"chatID":original.get("chatID") or (peer["id"] if peer else "__unassigned__")}
                local=messages.get(message_key(incoming))
                if local and local["mine"]!=incoming["mine"]:continue
                if local is None or (not local.get("deleted") and (incoming.get("deleted") or incoming.get("edited",incoming["date"])>local.get("edited",local["date"]))):messages[message_key(incoming)]=incoming
            self.state["messages"]=sorted(messages.values(),key=lambda m:(m["date"],m["id"]))
            if not self.state.get("peer"):self.state["peer"]=peer or (self.peers()[0] if self.peers() else None)
            profiles=dict(snapshot.get("remoteProfiles",{}));dates=dict(snapshot.get("remoteProfileDates",{}))
            if peer and snapshot.get("remoteProfileDate") is not None:profiles[peer["id"]]=snapshot["remoteProfile"];dates[peer["id"]]=snapshot["remoteProfileDate"]
            for ident,profile in profiles.items():
                if any(p["id"]==ident for p in self.peers()) and (ident not in self.state["remoteProfiles"] or dates.get(ident,float("-inf"))>self.state["remoteProfileDates"].get(ident,float("-inf"))):
                    self.state["remoteProfiles"][ident]=profile
                    if ident in dates:self.state["remoteProfileDates"][ident]=dates[ident]
            if self.state.get("peer"):
                ident=self.state["peer"]["id"];self.state["remoteProfile"]=self.state["remoteProfiles"].get(ident,{"name":self.state["peer"]["name"],"bio":""});self.state["remoteProfileDate"]=self.state["remoteProfileDates"].get(ident)
            self.state["historyRevision"]=revision;self.state["historyHash"]=digest(snapshot)
            self.downloads.pop(cache_id,None);self.save()
        snapshot=self.history_snapshot()
        if not self.state.get("historyUpload"):
            if (not snapshot["messages"] and not snapshot.get("otherMessages")) or digest(snapshot)==self.state.get("historyHash"):return
            mid=str(uuid.uuid4());nonce=os.urandom(12)
            body=b64(nonce+ChaCha20Poly1305(key).encrypt(nonce,encode(snapshot),mid.encode()))
            if len(body)>64*1024*1024:raise ValueError("История превышает 64 МБ")
            self.state["historyUpload"]={"id":mid,"base":revision,"body":body,"hash":digest(snapshot),"next":0}
            self.save()
        upload=self.state["historyUpload"];total=(len(upload["body"])+8191)//8192
        for index in range(upload["next"],min(total,upload["next"]+32)):
            try:reply=self.request("historychunk/"+account,{"id":upload["id"],"base":upload["base"],"index":index,"total":total,"body":upload["body"][index*8192:(index+1)*8192]})
            except Exception as error:
                if isinstance(error.__cause__,urllib.error.HTTPError) and error.__cause__.code==409:self.state.pop("historyUpload",None);self.save()
                raise
            if reply["complete"]:
                self.state["historyRevision"]=reply["revision"];self.state["historyHash"]=upload["hash"]
                self.state.pop("historyUpload",None);break
            upload["next"]=index+1
        self.save()

    def poll(self):
        if self.locked:return
        self.discover()
        self.flush_one()
        if time.time()-self.entitlement_check>30:
            self.subscription=self.request("subscription/"+self.state["account"]["id"])
            if self.state.get("peer"):self.peer_badge=self.request("peerbadge/"+self.state["account"]["id"],query={"peer":self.state["peer"]["id"]})
            self.entitlement_check=time.time()
        self.sync_profile()
        missing=[p['id'] for p in self.peers() if not self.state.get('remoteProfiles',{}).get(p['id'],{}).get('username')]
        if missing and missing!=getattr(self,'tags_checked',None):
            tags=self.request('contacttags/'+self.state['account']['id'],{'ids':missing})['tags']
            for ident,username in tags.items():
                self.state.setdefault('remoteProfiles',{}).setdefault(ident,{})['username']=username
                if self.state.get('peer',{}).get('id')==ident:self.state.setdefault('remoteProfile',{})['username']=username
            self.tags_checked=missing;self.save()
        self.sync_history(background=True)
        selected=self.state.get("peer")
        if selected:
            profile_hash=hashlib.sha256(json.dumps(self.state["profile"],sort_keys=True,ensure_ascii=False).encode()).hexdigest()
            published=self.state.setdefault("ownProfilePublished",{})
            previous=published.get(selected["id"],{})
            if previous.get("hash")!=profile_hash or time.time()-previous.get("date",0)>86400:
                self.queue(kind="profile");published[selected["id"]]={"hash":profile_hash,"date":time.time()};self.save()
        peer=self.state.get("peer")
        account=self.state["account"]["id"]
        inbox=self.request("inbox/"+account,query={"small":"1","chunked":"1","mirror":"1","peer":peer["id"] if peer else ""})
        self.online=inbox.get("peerOnline")
        ack=[]
        for envelope in inbox["messages"]:
            mid=envelope["id"]
            body=envelope["body"]
            if envelope.get("parts"):
                pieces=self.downloads.setdefault(mid,{})
                for index in [i for i in range(envelope["parts"]) if i not in pieces][:4]:
                    pieces[index]=self.request("piece/"+account,query={"small":"1","message":mid,"index":index})["body"]
                if len(pieces)!=envelope["parts"]:continue
                body="".join(pieces[i] for i in range(envelope["parts"]))
            cipher=un64(body)
            message=None;contact=None
            candidates=self.peers()
            descriptor=envelope.get("outgoingTo") if envelope.get("outgoing") else envelope.get("sender")
            if descriptor and not any(p["id"]==descriptor["id"] for p in candidates):
                try:self.validate_peer(descriptor);candidates.append(descriptor)
                except ValueError:pass
            for candidate in candidates:
                try:
                    decoded=json.loads(ChaCha20Poly1305(self.shared_key(candidate)).decrypt(cipher[:12],cipher[12:],mid.encode()))
                    if decoded["id"]==mid:message=decoded;contact=candidate;break
                except Exception:continue
            if message is None:continue
            if not any(p["id"]==contact["id"] for p in self.peers()):
                self.state["contacts"].append(contact)
                if not self.state.get("peer"):self.state["peer"]=contact
            message["mine"]=bool(envelope.get("outgoing"));message["chatID"]=contact["id"];message.pop("delivery",None)
            self.migrate_chats()
            if not envelope.get("outgoing") and message.get("profile") and message["date"]>=self.state["remoteProfileDates"].get(contact["id"],float("-inf")):
                self.state["remoteProfiles"][contact["id"]]=message["profile"];self.state["remoteProfileDates"][contact["id"]]=message["date"]
                if self.state["peer"]["id"]==contact["id"]:self.state["remoteProfile"]=message["profile"];self.state["remoteProfileDate"]=message["date"]
            message.pop("profile",None)
            if message["kind"] in ("edit","delete"):self.apply(message)
            elif not any(m["id"]==mid and m.get("chatID")==contact["id"] for m in self.state["messages"]):
                self.state["messages"].append(message)
                change=self.state.get("changes",{}).pop(contact["id"]+":"+mid,None)
                if change:self.apply(change)
            ack.append(mid);self.downloads.pop(mid,None)
        self.state["messages"].sort(key=lambda m:m["date"])
        if ack:
            self.save()
            self.request("ack/"+account,{"ids":ack})

    def logout(self):
        self.request("auth/logout",{})
        self.locked=True;self.state["locked"]=True;self.save()

    def fingerprint(self):
        keys=sorted([self.state["account"]["id"]+":"+self.public_key(),self.state["peer"]["id"]+":"+self.state["peer"]["key"]])
        return hashlib.sha256("|".join(keys).encode()).hexdigest()
