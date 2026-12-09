"""Generic Web Push notifications; message contents never enter this module."""
import base64,json,os,pathlib,subprocess,threading,sqlite3
from urllib.parse import urlsplit
ALLOWED=('fcm.googleapis.com','updates.push.services.mozilla.com','push.services.mozilla.com','web.push.apple.com')
slots=threading.BoundedSemaphore(4)
def schema(db):db.execute('CREATE TABLE IF NOT EXISTS browser_push(account TEXT,endpoint TEXT PRIMARY KEY,subscription TEXT)')
def public_key():
    path=os.environ.get('TIHO_WEBPUSH_KEY','')
    if not path or not pathlib.Path(path).is_file():raise ValueError('Web Push not configured')
    raw=subprocess.check_output(['openssl','pkey','-in',path,'-pubout','-outform','DER'],stderr=subprocess.DEVNULL)
    return base64.urlsafe_b64encode(raw[-65:]).decode().rstrip('=')
def dispatch(db,account,method,payload):
    if method=='GET':return 200,{'publicKey':public_key()}
    endpoint=payload.get('endpoint','');parsed=urlsplit(endpoint)
    if parsed.scheme!='https' or not parsed.hostname or parsed.username or parsed.password or parsed.port not in (None,443) or not any(parsed.hostname==h or parsed.hostname.endswith('.'+h) for h in ALLOWED):return 400,{'error':'Invalid push endpoint'}
    if len(json.dumps(payload))>5000:return 400,{'error':'Push subscription too large'}
    if payload.get('remove') is True:
        db.execute('DELETE FROM browser_push WHERE endpoint=? AND account=?',(endpoint,account));return 200,{'ok':True}
    for key,size in [('p256dh',65),('auth',16)]:
        value=payload.get('keys',{}).get(key,'')
        try:
            if len(base64.b64decode(value+'='*((-len(value))%4),altchars=b'-_',validate=True))!=size:raise ValueError()
        except Exception:return 400,{'error':'Invalid push key'}
    old=db.execute('SELECT account FROM browser_push WHERE endpoint=?',(endpoint,)).fetchone()
    if old and old[0]!=account:return 409,{'error':'Push endpoint already bound'}
    if not old and db.execute('SELECT count(*) FROM browser_push WHERE account=?',(account,)).fetchone()[0]>=10:return 429,{'error':'Push device limit'}
    db.execute('INSERT OR REPLACE INTO browser_push VALUES (?,?,?)',(account,endpoint,json.dumps(payload)))
    return 200,{'ok':True}
def enqueue(account):
    interpreter=os.environ.get('TIHO_WEBPUSH_PYTHON','');key=os.environ.get('TIHO_WEBPUSH_KEY','')
    if not interpreter or not key or not slots.acquire(False):return
    def send():
        try:
            with sqlite3.connect(os.environ['TIHO_DB']) as db:subscriptions=db.execute('SELECT subscription FROM browser_push WHERE account=?',(account,)).fetchall()
            for (subscription,) in subscriptions:
                subprocess.run([interpreter,str(pathlib.Path(__file__).with_name('browser_push_worker.py'))],input=subscription.encode(),env={**os.environ,'TIHO_WEBPUSH_KEY':key},stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=25)
        except Exception:pass
        finally:slots.release()
    threading.Thread(target=send,daemon=True).start()
