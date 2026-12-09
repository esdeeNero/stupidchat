"""Prototype premium grants. No payment processing or client-controlled roles."""
import time

def schema(db):
    db.executescript('''CREATE TABLE IF NOT EXISTS subscription_owner(account TEXT PRIMARY KEY);
CREATE TABLE IF NOT EXISTS subscriptions(account TEXT PRIMARY KEY,expires REAL,badge TEXT);
CREATE TABLE IF NOT EXISTS subscription_grants(actor TEXT,target TEXT,created REAL,expires REAL);''')

def info(db,account):
    row=db.execute('SELECT expires,badge FROM subscriptions WHERE account=?',(account,)).fetchone()
    owner=bool(db.execute('SELECT 1 FROM subscription_owner WHERE account=?',(account,)).fetchone())
    return {'premium':owner or bool(row and (row[0] is None or row[0]>time.time())), 'owner':owner,'badge':row[1] if row else 'star'}

def dispatch(db,action,account,method,payload):
    own=info(db,account)
    if action=='subscription' and method=='GET':return 200,own
    if action=='subscription' and method=='POST':
        if not own['premium']:return 403,{'error':'Нужна подписка'}
        badge=payload.get('badge')
        if badge not in ('star','spark','orbit'):return 400,{'error':'Недопустимый значок'}
        db.execute('UPDATE subscriptions SET badge=? WHERE account=?',(badge,account));return 200,info(db,account)
    if action=='grantpremium' and method=='POST':
        if not own['owner']:return 403,{'error':'Только владелец может выдавать подписку'}
        username=payload.get('username','')
        if not isinstance(username,str) or len(username)>33:return 400,{'error':'Invalid username'}
        username=username.strip().lower().lstrip('@')
        target=db.execute('SELECT mailbox FROM logins WHERE username=?',(username,)).fetchone()
        if not target:return 404,{'error':'Аккаунт не найден'}
        days=payload.get('days',30)
        if type(days)!=int or not 1<=days<=3650:return 400,{'error':'Срок: 1–3650 дней'}
        expiry=time.time()+days*86400
        db.execute("INSERT INTO subscriptions VALUES (?,?,'star') ON CONFLICT(account) DO UPDATE SET expires=excluded.expires",(target[0],expiry))
        db.execute('INSERT INTO subscription_grants VALUES (?,?,?,?)',(account,target[0],time.time(),expiry))
        return 200,{'ok':True}
    return 404,{'error':'Not found'}
