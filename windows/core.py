"""Wire-compatible Windows client. Keys/history are protected with Windows DPAPI."""
import base64
import hashlib
import json
import os
import pathlib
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
VERSION = "0.8.2"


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


class Client:
    def __init__(self, path=None, load=True):
        default=pathlib.Path.home()/"Library/Application Support/stupidchat-desktop" if sys.platform=="darwin" else pathlib.Path(os.getenv("LOCALAPPDATA","."))/"stupidchat"
        self.path=path or default/"account.sealed"
        self.state={"server":"","accessKey":"","messages":[],"outbox":[],"profile":{"name":"Я","bio":"На связи, в своём ритме"}}
        self.locked=True
        self.online=None
        self.downloads={}
        self.discovery_attempt=0
        self.discovery_time=self.state.get("endpointIssued",0)
        if load and self.path.exists():
            self.state=json.loads(dpapi(self.path.read_bytes(),True))
        self.config={}
        config=pathlib.Path(__file__).with_name("public-connection.json")
        if config.exists():self.config=json.loads(config.read_text())
        if not self.state["server"]:self.state["server"]=self.config.get("server","")
        self.locked=bool(self.state.get("locked",not bool(self.state.get("username") and self.state.get("account"))))

    def save(self):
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
        req=urllib.request.Request(url,data=encode(body) if body is not None else None,headers=headers)
        try:
            with urllib.request.urlopen(req,timeout=75) as response:return json.load(response)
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
                    self.state["account"]=self.request("register",{},query={"public":"1"})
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
                self.state={**self.state,"messages":[],"outbox":[],"profile":{"name":restored["name"],"bio":""},"peer":restored.get("peer")}
                for key in ("profileRevision","profileHash","historyRevision","historyHash","historyUpload"):self.state.pop(key,None)
            self.state["identity"]=restored["identity"]
            self.state["account"]={"id":reply["id"],"token":reply["token"]}
            self.state["username"]=reply["username"]
            if not old:self.state["peer"]=restored.get("peer")
            self.request("directory/"+reply["id"],{"key":self.public_key()})
            self.state["locked"]=False;self.save();self.locked=False
        except Exception:
            self.state=previous
            raise

    def lookup(self, tag):
        return self.request("lookup/"+urllib.parse.quote(tag.strip().lower().lstrip("@")),query={"account":self.state["account"]["id"]})

    def add_peer(self, user):
        current=self.state.get("peer")
        if current and current["id"]!=user["id"]:raise ValueError("В этой версии поддерживается один активный собеседник.")
        if user["id"]==self.state["account"]["id"]:raise ValueError("Это ваш аккаунт.")
        self.state["peer"]=user;self.save()

    def shared_key(self):
        peer=self.state.get("peer")
        if not peer:raise ValueError("Сначала найдите собеседника по @логину.")
        secret=X25519PrivateKey.from_private_bytes(un64(self.state["identity"])).exchange(X25519PublicKey.from_public_bytes(un64(peer["key"])))
        context=":".join(sorted([self.state["account"]["id"],peer["id"]])).encode()
        return HKDF(algorithm=hashes.SHA256(),length=32,salt=b"Tiho-v1",info=context).derive(secret)

    def queue(self,text="",kind="text",data=None,target=None):
        mid=str(uuid.uuid4()).upper()
        message={"id":mid,"text":text,"kind":kind,"date":time.time()-EPOCH,"mine":True}
        if data is not None:
            if len(data)>18*1024*1024:raise ValueError("Вложение больше 18 МБ.")
            message["data"]=b64(data)
        if target:message["target"]=target
        nonce=os.urandom(12)
        body=b64(nonce+ChaCha20Poly1305(self.shared_key()).encrypt(nonce,encode(message),mid.encode()))
        self.state["outbox"].append({"recipient":self.state["peer"]["id"],"id":mid,"body":body,"next":0})
        if target:self.apply(message)
        else:self.state["messages"].append({**message,"delivery":"pending"})
        self.save()

    def apply(self,message):
        for old in self.state["messages"]:
            if old["id"]==message.get("target") and old["mine"]==message["mine"]:
                if message["kind"]=="delete":old.update(deleted=True,text="",data=None)
                elif not old.get("deleted") and message["date"]>=old.get("edited",0):old.update(text=message["text"],edited=message["date"])
                return
        self.state.setdefault("changes",{})[message["target"]]=message

    def flush_one(self):
        pending=self.state["outbox"]
        if not pending:return
        item=min(pending,key=lambda x:len(x["body"]))
        body=item["body"]
        if len(body)<=8192:
            self.request("send/"+item["recipient"],{"id":item["id"],"body":body})
            complete=True
        else:
            total=(len(body)+8191)//8192
            index=min(item["next"],total-1)
            reply=self.request("chunk/"+item["recipient"],{"id":item["id"],"index":index,"total":total,"body":body[index*8192:(index+1)*8192]})
            complete=reply["complete"]
            item["next"]=(index+1)%total
        if complete:
            pending.remove(item)
            for message in self.state["messages"]:
                if message["id"]==item["id"]:message.pop("delivery",None)
        self.save()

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
        messages=[{k:v for k,v in m.items() if k!="delivery"} for m in self.state["messages"]]
        result={"messages":sorted(messages,key=lambda m:m["id"]),
                "remoteProfile":self.state.get("remoteProfile",{"name":"Собеседник","bio":"На связи, в своём ритме"})}
        if self.state.get("peer"):result["peer"]=self.state["peer"]
        if self.state.get("remoteProfileDate") is not None:result["remoteProfileDate"]=self.state["remoteProfileDate"]
        return result

    def sync_history(self):
        account=self.state["account"]["id"]
        key=HKDF(algorithm=hashes.SHA256(),length=32,salt=b"stupidchat-self-history-v1",info=account.encode()).derive(un64(self.state["identity"]))
        info=self.request("selfhistory/"+account)
        revision=info["revision"]
        if revision<self.state.get("historyRevision",0):raise ValueError("Сервер вернул прежнюю версию истории")
        digest=lambda value:hashlib.sha256(encode(value)).hexdigest()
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
            peer=snapshot.get("peer")
            if peer and self.state.get("peer") and peer["id"]!=self.state["peer"]["id"]:
                raise ValueError("На устройствах выбраны разные собеседники. История сохранена отдельно.")
            messages={m["id"]:m for m in self.state["messages"]}
            for incoming in snapshot["messages"]:
                local=messages.get(incoming["id"])
                if local is None or (not local.get("deleted") and (incoming.get("deleted") or
                    incoming.get("edited",incoming["date"])>local.get("edited",local["date"]))):messages[incoming["id"]]=incoming
            self.state["messages"]=sorted(messages.values(),key=lambda m:(m["date"],m["id"]))
            if not self.state.get("peer") and peer:self.state["peer"]=peer
            if snapshot.get("remoteProfileDate",float("-inf"))>self.state.get("remoteProfileDate",float("-inf")):
                self.state["remoteProfile"]=snapshot["remoteProfile"];self.state["remoteProfileDate"]=snapshot["remoteProfileDate"]
            self.state["historyRevision"]=revision;self.state["historyHash"]=digest(snapshot)
            self.downloads.pop(cache_id,None);self.save()
        snapshot=self.history_snapshot()
        if not self.state.get("historyUpload"):
            if not snapshot["messages"] or digest(snapshot)==self.state.get("historyHash"):return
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
        self.sync_profile()
        self.sync_history()
        peer=self.state.get("peer")
        if not peer:return
        account=self.state["account"]["id"]
        inbox=self.request("inbox/"+account,query={"small":"1","chunked":"1","peer":peer["id"]})
        self.online=inbox.get("peerOnline")
        ack=[]
        for envelope in inbox["messages"]:
            mid=envelope["id"]
            if any(m["id"]==mid for m in self.state["messages"]):ack.append(mid);continue
            body=envelope["body"]
            if envelope.get("parts"):
                pieces=self.downloads.setdefault(mid,{})
                for index in [i for i in range(envelope["parts"]) if i not in pieces][:4]:
                    pieces[index]=self.request("piece/"+account,query={"small":"1","message":mid,"index":index})["body"]
                if len(pieces)!=envelope["parts"]:continue
                body="".join(pieces[i] for i in range(envelope["parts"]))
            cipher=un64(body)
            try:message=json.loads(ChaCha20Poly1305(self.shared_key()).decrypt(cipher[:12],cipher[12:],mid.encode()))
            except Exception:continue
            if message["id"]!=mid:continue
            message["mine"]=False;message.pop("delivery",None)
            if message.get("profile"):self.state["remoteProfile"]=message["profile"]
            message.pop("profile",None)
            if message["kind"] in ("edit","delete"):self.apply(message)
            else:
                self.state["messages"].append(message)
                change=self.state.get("changes",{}).pop(mid,None)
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
        keys=sorted([self.public_key(),self.state["peer"]["key"]])
        return hashlib.sha256("".join(keys).encode()).hexdigest()
