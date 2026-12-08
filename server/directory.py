"""Exact @username lookup; public keys are published by authenticated accounts."""
import base64
import re
import auth


def schema(db):
    db.execute("CREATE TABLE IF NOT EXISTS directory(account TEXT PRIMARY KEY, public_key TEXT)")


def publish(db, account, key):
    if not isinstance(key, str):
        return 400, {"error": "Invalid public key"}
    try:
        if len(base64.b64decode(key, validate=True)) != 32:
            raise ValueError()
    except ValueError:
        return 400, {"error": "Invalid public key"}
    old=db.execute("SELECT public_key FROM directory WHERE account=?", (account,)).fetchone()
    if old and old[0] != key:
        return 409, {"error": "Этот адрес уже связан с другим ключом"}
    db.execute("INSERT OR IGNORE INTO directory VALUES (?,?)", (account,key))
    return 200, {"ok": True}


def lookup(db, tag, query, token):
    actor=query.get("account", [""])[0]
    if not auth.valid_token(db, actor, token):
        return 401, {"error": "Войдите в аккаунт"}
    tag=tag.lower().lstrip("@")
    if not re.fullmatch(r"[a-z0-9_]{3,32}",tag):
        return 400, {"error": "Введите полный @логин"}
    row=db.execute("SELECT l.mailbox,d.public_key FROM logins l JOIN directory d ON d.account=l.mailbox WHERE l.username=?", (tag,)).fetchone()
    if not row:
        return 404, {"error": "Пользователь не найден или ещё не обновил приложение"}
    return 200, {"id":row[0], "key":row[1], "name":"@"+tag}
