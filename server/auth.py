"""Password accounts, encrypted key vaults and revocable device sessions."""
import base64
import hashlib
import re
import secrets
import sqlite3
import threading
import time

attempts = {}
attempt_lock = threading.Lock()


def schema(db):
    db.executescript("""
CREATE TABLE IF NOT EXISTS logins(username TEXT PRIMARY KEY, mailbox TEXT UNIQUE, salt BLOB, verifier BLOB, vault TEXT);
CREATE TABLE IF NOT EXISTS sessions(digest TEXT PRIMARY KEY, mailbox TEXT, expires REAL);
""")


def token_account(db, token):
    digest=hashlib.sha256(token.encode()).hexdigest()
    row=db.execute("SELECT id FROM accounts WHERE token=? UNION SELECT mailbox FROM sessions WHERE digest=? AND expires>? LIMIT 1",(digest,digest,time.time())).fetchone()
    return row[0] if row else None


def valid_token(db, mailbox, token):
    digest = hashlib.sha256(token.encode()).hexdigest()
    legacy = db.execute("SELECT token FROM accounts WHERE id=?", (mailbox,)).fetchone()
    return bool((legacy and secrets.compare_digest(legacy[0], digest)) or db.execute(
        "SELECT 1 FROM sessions WHERE digest=? AND mailbox=? AND expires>?",
        (digest, mailbox, time.time())).fetchone())


def handle(path, payload, token, client, connect, lock):
    if path not in ("signup", "login", "logout", "recover"):
        return 404, {"error": "Not found"}
    if path == "logout":
        with lock, connect() as db:
            db.execute("DELETE FROM sessions WHERE digest=?", (hashlib.sha256(token.encode()).hexdigest(),))
        return 200, {"ok": True}
    username = payload.get("username", "")
    if not isinstance(username, str):
        return 400, {"error": "Invalid username"}
    username = username.strip().lower()
    password = payload.get("password", "")
    if not isinstance(password, str) or not re.fullmatch(r"[a-z0-9_]{3,32}", username) or not 12 <= len(password) <= 128:
        return 400, {"error": "Логин: 3–32 латинских символа, цифры или _. Пароль: 12–128 символов."}
    # Limit by login name as proxy source addresses can change across tunnels.
    with attempt_lock:
        now = time.monotonic()
        for name in list(attempts):
            if attempts[name][1] < now - 300:
                del attempts[name]
        count, stamp = attempts.get(username, (0, now))
        if count >= 10 or len(attempts) >= 2048:
            return 429, {"error": "Слишком много попыток. Подождите 5 минут."}
        attempts[username] = (count + 1, stamp)
    if path == "signup":
        vault = payload.get("vault")
        if not isinstance(vault, str) or len(vault) > 16384:
            return 400, {"error": "Invalid encrypted vault"}
        try:
            if len(base64.b64decode(vault, validate=True)) < 60:
                raise ValueError()
        except ValueError:
            return 400, {"error": "Invalid encrypted vault"}
        salt = secrets.token_bytes(16)
        verifier = hashlib.scrypt(password.encode(), salt=salt, n=16384, r=8, p=1)
        with lock, connect() as db:
            mailbox = payload.get("mailbox")
            if not isinstance(mailbox, str) or not valid_token(db, mailbox, token):
                return 401, {"error": "Сначала создайте адрес на этом устройстве."}
            try:
                db.execute("INSERT INTO logins VALUES (?,?,?,?,?)", (username, mailbox, salt, verifier, vault))
            except sqlite3.IntegrityError:
                return 409, {"error": "Логин занят или адрес уже связан с аккаунтом."}
    else:
        with connect() as db:
            row = db.execute("SELECT mailbox,salt,verifier,vault FROM logins WHERE username=?", (username,)).fetchone()
        salt = row[1] if row else bytes(16)
        candidate = hashlib.scrypt(password.encode(), salt=salt, n=16384, r=8, p=1)
        if row is None or not secrets.compare_digest(candidate, row[2]):
            return 401, {"error": "Неверный логин или пароль."}
        mailbox, _, _, vault = row
        if path == "recover":
            legacy=payload.get("mailbox")
            replacement=payload.get("vault")
            proof=payload.get("legacyToken",token)
            if not isinstance(legacy,str) or not isinstance(proof,str) or not isinstance(replacement,str) or len(replacement)>16384:
                return 400, {"error":"Invalid recovery request"}
            try:
                if len(base64.b64decode(replacement,validate=True))<60:raise ValueError()
            except ValueError:
                return 400, {"error":"Invalid encrypted vault"}
            with lock, connect() as db:
                original=db.execute("SELECT token FROM accounts WHERE id=?",(legacy,)).fetchone()
                if not original or not secrets.compare_digest(original[0],hashlib.sha256(proof.encode()).hexdigest()):
                    return 401, {"error":"Не удалось подтвердить владение старым адресом"}
                owner=db.execute("SELECT username FROM logins WHERE mailbox=?",(legacy,)).fetchone()
                if owner and owner[0] != username:
                    return 409, {"error":"Старый адрес уже привязан к другому логину"}
                current=db.execute("SELECT mailbox FROM logins WHERE username=?",(username,)).fetchone()
                if not current or current[0] != mailbox:
                    return 409, {"error":"Аккаунт изменился, повторите вход"}
                db.execute("UPDATE logins SET mailbox=?,vault=? WHERE username=?",(legacy,replacement,username))
                db.execute("DELETE FROM sessions WHERE mailbox IN (?,?)",(mailbox,legacy))
                mailbox,vault=legacy,replacement
    session = secrets.token_urlsafe(32)
    with lock, connect() as db:
        db.execute("DELETE FROM sessions WHERE expires<?", (time.time(),))
        db.execute("DELETE FROM sessions WHERE mailbox=? AND digest NOT IN (SELECT digest FROM sessions WHERE mailbox=? ORDER BY expires DESC LIMIT 19)", (mailbox, mailbox))
        db.execute("INSERT INTO sessions VALUES (?,?,?)",
                   (hashlib.sha256(session.encode()).hexdigest(), mailbox, time.time() + 30 * 86400))
    return 200, {"id": mailbox, "token": session, "username": username, "vault": vault}
