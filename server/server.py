#!/usr/bin/env python3
"""Opaque relay: bodies and upload/download pieces are ciphertext only."""
import quota
import browser_push
import subscriptions
import directory
import profile_sync
import history_sync
import auth
import re
import push
import base64, hashlib, json, os, secrets, sqlite3, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit, parse_qs
DB=os.environ.get('TIHO_DB',os.path.join(os.path.dirname(__file__),'relay.sqlite3'))
LIMIT=28*1024*1024;QUOTA=256*1024*1024;PIECE=32768
ACCESS_KEY=os.environ.get('TIHO_ACCESS_KEY','');lock=threading.Lock()
ACCOUNT_LIMIT=max(1,min(10000,int(os.environ.get('TIHO_ACCOUNT_LIMIT','1024'))))
WEB_ORIGINS=set(os.environ.get('TIHO_WEB_ORIGINS','https://esdeenero.github.io').split(','))
def connect():
    db=sqlite3.connect(DB);db.execute('PRAGMA secure_delete=ON');db.execute('PRAGMA recursive_triggers=ON');return db
with connect() as db:
    db.executescript('''CREATE TABLE IF NOT EXISTS accounts(id TEXT PRIMARY KEY, token TEXT);
CREATE TABLE IF NOT EXISTS messages(id TEXT PRIMARY KEY, recipient TEXT, body TEXT, created REAL);
CREATE TABLE IF NOT EXISTS devices(recipient TEXT PRIMARY KEY, token TEXT);
CREATE TABLE IF NOT EXISTS chunks(id TEXT, recipient TEXT, idx INTEGER, total INTEGER, body TEXT, created REAL, PRIMARY KEY(id,recipient,idx));
CREATE TABLE IF NOT EXISTS receipts(id TEXT, recipient TEXT, created REAL, PRIMARY KEY(id,recipient));''')
    db.execute('CREATE TABLE IF NOT EXISTS device_receipts(id TEXT,recipient TEXT,session TEXT,created REAL,PRIMARY KEY(id,recipient,session))')
    auth.schema(db)
    profile_sync.schema(db)
    history_sync.schema(db)
    directory.schema(db)
    subscriptions.schema(db)
    browser_push.schema(db)
    db.execute("CREATE TABLE IF NOT EXISTS envelope_senders(id TEXT PRIMARY KEY,recipient TEXT,sender TEXT,created REAL)")
    if "created" not in [row[1] for row in db.execute("PRAGMA table_info(envelope_senders)")]:
        db.execute("ALTER TABLE envelope_senders ADD COLUMN created REAL")
        db.execute("UPDATE envelope_senders SET created=? WHERE created IS NULL",(time.time(),))
enroll_attempts = {}
with connect() as db:
    quota.schema(db)
    db.execute('CREATE INDEX IF NOT EXISTS messages_recipient ON messages(recipient)')
    db.execute('CREATE INDEX IF NOT EXISTS senders_sender ON envelope_senders(sender,id)')
presence = {}  # Foreground polls only, cleared when the relay restarts.
def used(db):return quota.used(db)
def dispatch(db,action,ident,method,payload,query,token):
    if action=='lookup' and method=='GET':
        return directory.lookup(db,ident,query,token)
    account=db.execute('SELECT token FROM accounts WHERE id=?',(ident,)).fetchone()
    if not account:return 404,{'error':'Unknown mailbox'}
    if action in ('send','chunk') and method=='POST':
        body=payload['body'];mid=payload['id']
        sender=auth.token_account(db,token)
        binding=db.execute('SELECT recipient,sender FROM envelope_senders WHERE id=?',(mid,)).fetchone()
        if binding and binding!=(ident,sender):return 409,{'error':'Sender binding conflict'}
        if not isinstance(body,str) or not isinstance(mid,str) or not 1<=len(mid)<=64:return 400,{'error':'Invalid envelope'}
        base64.b64decode(body,validate=True)
        if db.execute('SELECT 1 FROM receipts WHERE id=? AND recipient=?',(mid,ident)).fetchone() or db.execute('SELECT 1 FROM messages WHERE id=? AND recipient=?',(mid,ident)).fetchone():return 200,{'ok':True,'complete':True}
        if used(db)+len(body)>QUOTA:return 429,{'error':'Relay storage quota'}
        if db.execute('SELECT count(*) FROM messages m WHERE recipient=? AND NOT EXISTS (SELECT 1 FROM receipts r WHERE r.id=m.id AND r.recipient=m.recipient)',(ident,)).fetchone()[0]>=100:return 429,{'error':'Mailbox full'}
        if action=='chunk':
            index,total=payload['index'],payload['total']
            if type(index)!=int or type(total)!=int or not 1<=total<=3584 or not 0<=index<total or not 0<len(body)<=PIECE:return 400,{'error':'Invalid piece'}
            existing=db.execute('SELECT total,body FROM chunks WHERE id=? AND recipient=? AND idx=?',(mid,ident,index)).fetchone()
            first=db.execute('SELECT total FROM chunks WHERE id=? AND recipient=? LIMIT 1',(mid,ident)).fetchone()
            if (existing and existing!=(total,body)) or (first and first[0]!=total):return 409,{'error':'Piece conflict'}
            if not first and db.execute('SELECT count(DISTINCT id) FROM chunks WHERE recipient=?',(ident,)).fetchone()[0]>=100:return 429,{'error':'Too many pending uploads'}
            current_size=db.execute('SELECT coalesce(sum(length(body)),0) FROM chunks WHERE id=? AND recipient=?',(mid,ident)).fetchone()[0]
            if current_size+(0 if existing else len(body))>LIMIT:return 413,{'error':'Upload too large'}
            if sender:db.execute('INSERT OR IGNORE INTO envelope_senders VALUES (?,?,?,?)',(mid,ident,sender,time.time()))
            db.execute('INSERT OR IGNORE INTO chunks VALUES (?,?,?,?,?,?)',(mid,ident,index,total,body,time.time()))
            rows=db.execute('SELECT body FROM chunks WHERE id=? AND recipient=? ORDER BY idx',(mid,ident)).fetchall()
            if len(rows)!=total:return 200,{'ok':True,'complete':False}
            body=''.join(r[0] for r in rows);base64.b64decode(body,validate=True)
        if len(body)>LIMIT:return 413,{'error':'Upload too large'}
        other=db.execute('SELECT recipient FROM messages WHERE id=?',(mid,)).fetchone()
        if other and other[0]!=ident:return 409,{'error':'Envelope conflict'}
        if sender:db.execute('INSERT OR IGNORE INTO envelope_senders VALUES (?,?,?,?)',(mid,ident,sender,time.time()))
        db.execute('INSERT OR IGNORE INTO messages VALUES (?,?,?,?)',(mid,ident,body,time.time()))
        db.execute('DELETE FROM chunks WHERE id=? AND recipient=?',(mid,ident))
        if query.get('silent') != ['1']:
            device=db.execute('SELECT token FROM devices WHERE recipient=?',(ident,)).fetchone()
            if device:push.enqueue(device[0])
            browser_push.enqueue(ident)
        return 200,{'ok':True,'complete':True}
    if not auth.valid_token(db,ident,token):return 401,{'error':'Unauthorized'}
    if action in ('webpushkey','webpush'):return browser_push.dispatch(db,ident,method,payload)
    if action=='peerbadge' and method=='GET':
        peer=query.get('peer',[''])[0];badge=subscriptions.info(db,peer);login=db.execute('SELECT username FROM logins WHERE mailbox=?',(peer,)).fetchone();return 200,{'premium':badge['premium'],'badge':badge['badge'],'username':login[0] if login else None}
    if action in ('subscription','grantpremium'):return subscriptions.dispatch(db,action,ident,method,payload)
    if action=='contacttags' and method=='POST':
        ids=payload.get('ids',[])
        if not isinstance(ids,list) or len(ids)>256 or any(not isinstance(i,str) or len(i)>64 for i in ids):return 400,{'error':'Invalid contacts'}
        return 200,{'tags':dict(db.execute('SELECT mailbox,username FROM logins WHERE mailbox IN ('+','.join('?' for _ in ids)+')',ids).fetchall())}
    if action=='directory' and method=='POST':return directory.publish(db,ident,payload.get('key'))
    if action in ('selfprofile','selfpiece','selfchunk'):
        return profile_sync.dispatch(db,action,ident,method,payload,query)
    if action in ('selfhistory','historypiece','historychunk'):
        return history_sync.dispatch(db,action,ident,method,payload,query)
    if action=='session' and method=='GET':return 200,{'ok':True}
    download_size=8192 if query.get('small')==['1'] else PIECE
    if action=='inbox' and method=='GET':
        device=query.get('_device')
        if device=='off':db.execute('DELETE FROM devices WHERE recipient=?',(ident,))
        elif device and re.fullmatch('[0-9a-f]{32,256}',device):
            db.execute('INSERT OR REPLACE INTO devices VALUES (?,?)',(ident,device))
        peer = query.get('peer', [''])[0]
        now = time.monotonic()
        presence[ident] = (peer, now)
        contact, seen = presence.get(peer, (None, 0))
        online = contact == ident and now - seen < 30
        chunked=query.get('chunked')==['1']
        order='CASE WHEN length(body)>8192 THEN 1 ELSE 0 END,created DESC' if chunked else 'created'
        session=hashlib.sha256(token.encode()).hexdigest()
        rows=db.execute('SELECT m.id,m.body,m.recipient FROM messages m WHERE (m.id IN (SELECT id FROM messages WHERE recipient=? UNION SELECT id FROM envelope_senders WHERE ?=1 AND sender=?)) AND NOT EXISTS (SELECT 1 FROM device_receipts r WHERE r.id=m.id AND r.recipient=? AND r.session=?) ORDER BY '+order+' LIMIT 10',(ident,int(query.get('mirror')==['1']),ident,ident,session)).fetchall()
        envelopes=[]
        for mid,body,destination in rows:
            envelope={'id':mid,'body':'','parts':(len(body)+download_size-1)//download_size} if chunked and len(body)>download_size else {'id':mid,'body':body}
            sender=db.execute('SELECT d.account,d.public_key,l.username FROM envelope_senders e JOIN directory d ON d.account=e.sender JOIN logins l ON l.mailbox=e.sender WHERE e.id=? AND e.recipient=?',(mid,ident)).fetchone()
            if sender:envelope['sender']={'id':sender[0],'key':sender[1],'name':'@'+sender[2]}
            if destination!=ident:
                envelope['outgoing']=True
                target=db.execute('SELECT d.account,d.public_key,l.username FROM directory d JOIN logins l ON l.mailbox=d.account WHERE d.account=?',(destination,)).fetchone()
                if target:envelope['outgoingTo']={'id':target[0],'key':target[1],'name':'@'+target[2]}

            envelopes.append(envelope)
        return 200,{'peerOnline':online,'messages':envelopes}
    if action=='piece' and method=='GET':
        mid=query['message'][0];index=int(query['index'][0])
        row=db.execute('SELECT body FROM messages m WHERE id=? AND (recipient=? OR EXISTS (SELECT 1 FROM envelope_senders s WHERE s.id=m.id AND s.sender=?))',(mid,ident,ident)).fetchone()
        if not row:return 404,{'error':'Unknown envelope'}
        if not 0<=index<(len(row[0])+download_size-1)//download_size:return 400,{'error':'Invalid piece index'}
        return 200,{'body':row[0][index*download_size:(index+1)*download_size]}
    if action=='ack' and method=='POST':
        for mid in payload.get('ids',[])[:100]:
            if db.execute('SELECT 1 FROM messages m WHERE id=? AND (recipient=? OR EXISTS (SELECT 1 FROM envelope_senders s WHERE s.id=m.id AND s.sender=?))',(mid,ident,ident)).fetchone():
                db.execute('INSERT OR IGNORE INTO receipts VALUES (?,?,?)',(mid,ident,time.time()))
                db.execute('INSERT OR IGNORE INTO device_receipts VALUES (?,?,?,?)',(mid,ident,hashlib.sha256(token.encode()).hexdigest(),time.time()))
        return 200,{'ok':True}
    return 404,{'error':'Not found'}
class Handler(BaseHTTPRequestHandler):
    def log_message(self,*args):pass
    def end_headers(self):
        origin=self.headers.get('Origin')
        self.send_header('Vary','Origin')
        if origin in WEB_ORIGINS:
            self.send_header('Access-Control-Allow-Origin',origin)
            self.send_header('Access-Control-Allow-Methods','GET, POST, OPTIONS')
            self.send_header('Access-Control-Allow-Headers','Authorization, Content-Type, X-Tiho-Access, X-Push-Device, serveo-skip-browser-warning')
            self.send_header('Access-Control-Max-Age','600')
        super().end_headers()
    def do_OPTIONS(self):
        if self.headers.get('Origin') not in WEB_ORIGINS:return self.reply(403,{'error':'Origin not allowed'})
        self.send_response(204);self.send_header('Content-Length','0');self.end_headers()
    def reply(self,code,obj):
        data=json.dumps(obj).encode();self.send_response(code);self.send_header('Cache-Control','no-store');self.send_header('Content-Type','application/json');self.send_header('Content-Length',str(len(data)));self.end_headers();self.wfile.write(data)
    def do_GET(self):self.handle_request('GET')
    def do_POST(self):self.handle_request('POST')
    def handle_request(self,method):
        try:
            if self.headers.get('Origin') and self.headers['Origin'] not in WEB_ORIGINS:
                return self.reply(403,{'error':'Origin not allowed'})
            parsed=urlsplit(self.path);path=parsed.path.strip('/').split('/');query=parse_qs(parsed.query)
            query['_device']=self.headers.get('X-Push-Device')
            public_enroll=path==['register'] and method=='POST' and query.get('public')==['1']
            if ACCESS_KEY and not public_enroll and path not in (['health'],['auth','login'],['auth','recover']) and not secrets.compare_digest(self.headers.get('X-Tiho-Access',''),ACCESS_KEY):
                with connect() as db:
                    authorized=auth.token_account(db,self.headers.get('Authorization','').removeprefix('Bearer '))
                if not authorized:return self.reply(401,{'error':'Private relay access required'})
            size=int(self.headers.get('Content-Length',0))
            if not 0<=size<=LIMIT:return self.reply(413,{'error':'Maximum payload 28 MB'})
            if path[:1]==['auth'] and size>20000:return self.reply(413,{'error':'Auth request too large'})
            payload=json.loads(self.rfile.read(size)) if size else {}
            if not isinstance(payload,dict):return self.reply(400,{'error':'Object expected'})
            if path[:1]==['auth'] and len(path)==2 and method=='POST':
                if size>20000:return self.reply(413,{'error':'Auth request too large'})
                result=auth.handle(path[1],payload,self.headers.get('Authorization','').removeprefix('Bearer '),self.client_address[0],connect,lock)
                return self.reply(*result)
            with lock,connect() as db:
                cutoff=time.time()-7*86400
                for table in ('messages','chunks','receipts','envelope_senders','device_receipts'):db.execute('DELETE FROM '+table+' WHERE created < ?',(cutoff,))
                if path==['health'] and method=='GET':result=(200,{'ok':True})
                elif path==['register'] and method=='POST':
                    recent=[t for t in enroll_attempts.get(self.client_address[0],[]) if t>time.time()-3600]
                    if public_enroll and len(recent)>=5:result=(429,{'error':'Слишком много регистраций. Попробуйте позже.'})
                    elif db.execute('SELECT count(*) FROM accounts').fetchone()[0]>=ACCOUNT_LIMIT:result=(429,{'error':'Account limit'})
                    else:
                        if public_enroll:enroll_attempts[self.client_address[0]]=recent+[time.time()]
                        ident=secrets.token_urlsafe(24);token=secrets.token_urlsafe(32)
                        db.execute('INSERT INTO accounts VALUES (?,?)',(ident,hashlib.sha256(token.encode()).hexdigest()));result=(200,{'id':ident,'token':token})
                elif len(path)==2:result=dispatch(db,path[0],path[1],method,payload,query,self.headers.get('Authorization','').removeprefix('Bearer '))
                else:result=(404,{'error':'Not found'})
            # Slow network writes must never hold the global SQLite/dispatch lock.
            self.reply(*result)
        except (ValueError,KeyError,TypeError):self.reply(400,{'error':'Invalid request'})
        except (BrokenPipeError,ConnectionResetError,TimeoutError):pass
        except Exception:self.reply(500,{'error':'Internal error'})
if __name__=='__main__':
    print('stupidchat relay listening on port '+os.environ.get('PORT','8787'),flush=True)
    class Server(ThreadingHTTPServer):
        daemon_threads=True
        def get_request(self):
            sock,address=super().get_request();sock.settimeout(60);return sock,address
    Server((os.environ.get('TIHO_BIND','127.0.0.1'),int(os.environ.get('PORT','8787'))),Handler).serve_forever()
