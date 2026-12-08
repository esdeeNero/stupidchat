"""Authenticated encrypted account history snapshots with optimistic concurrency."""
import base64
import time

PIECE = 8192
LIMIT = 64 * 1024 * 1024


def schema(db):
    db.executescript("""
CREATE TABLE IF NOT EXISTS account_histories(account TEXT PRIMARY KEY, revision INTEGER, id TEXT, body TEXT);
CREATE TABLE IF NOT EXISTS history_uploads(account TEXT,id TEXT,base INTEGER,idx INTEGER,total INTEGER,body TEXT,created REAL,PRIMARY KEY(account,id,idx));
""")


def dispatch(db, action, account, method, payload, query):
    current = db.execute("SELECT revision,id,body FROM account_histories WHERE account=?", (account,)).fetchone()
    revision = current[0] if current else 0
    if action == "selfhistory" and method == "GET":
        if current is None:
            return 200, {"revision": 0}
        body = current[2]
        return 200, {"revision": revision, "id": current[1],
                     "body": body if len(body) <= PIECE else "",
                     "parts": (len(body) + PIECE - 1) // PIECE}
    if action == "historypiece" and method == "GET":
        if not current or int(query["revision"][0]) != revision:
            return 409, {"error": "Profile revision changed"}
        index = int(query["index"][0])
        if not 0 <= index < (len(current[2]) + PIECE - 1) // PIECE:
            return 400, {"error": "Invalid piece"}
        return 200, {"body": current[2][index * PIECE:(index + 1) * PIECE]}
    if action != "historychunk" or method != "POST":
        return 404, {"error": "Not found"}
    mid, base, index, total, body = (payload[k] for k in ("id", "base", "index", "total", "body"))
    if not isinstance(mid, str) or not 1 <= len(mid) <= 64 or not isinstance(body, str):
        return 400, {"error": "Invalid profile"}
    if current and current[1] == mid:
        return 200, {"ok": True, "complete": True, "revision": revision}
    if type(base) != int or base != revision:
        return 409, {"error": "Profile revision changed"}
    if type(index) != int or type(total) != int or not 1 <= total <= 8192 or not 0 <= index < total or not 0 < len(body) <= PIECE:
        return 400, {"error": "Invalid piece"}
    base64.b64decode(body, validate=True)
    db.execute("DELETE FROM history_uploads WHERE created<?", (time.time() - 86400,))
    first = db.execute("SELECT base,total FROM history_uploads WHERE account=? AND id=? LIMIT 1", (account, mid)).fetchone()
    existing = db.execute("SELECT body FROM history_uploads WHERE account=? AND id=? AND idx=?", (account, mid, index)).fetchone()
    if (first and first != (base, total)) or (existing and existing[0] != body):
        return 409, {"error": "Conflicting profile upload"}
    if not first and db.execute("SELECT count(DISTINCT id) FROM history_uploads WHERE account=?", (account,)).fetchone()[0] >= 8:
        return 429, {"error": "Too many profile uploads"}
    if not existing:
        used=db.execute("SELECT (SELECT coalesce(sum(length(body)),0) FROM account_histories)+(SELECT coalesce(sum(length(body)),0) FROM history_uploads)+(SELECT coalesce(sum(length(body)),0) FROM messages)+(SELECT coalesce(sum(length(body)),0) FROM chunks)+(SELECT coalesce(sum(length(body)),0) FROM account_profiles)+(SELECT coalesce(sum(length(body)),0) FROM profile_uploads)").fetchone()[0]
        if used+len(body)>256*1024*1024:
            return 429, {"error": "Relay storage quota"}
    db.execute("INSERT OR IGNORE INTO history_uploads VALUES (?,?,?,?,?,?,?)", (account, mid, base, index, total, body, time.time()))
    rows = db.execute("SELECT body FROM history_uploads WHERE account=? AND id=? ORDER BY idx", (account, mid)).fetchall()
    if sum(len(r[0]) for r in rows) > LIMIT:
        return 413, {"error": "Profile too large"}
    if len(rows) != total:
        return 200, {"ok": True, "complete": False, "revision": revision}
    encrypted = "".join(r[0] for r in rows)
    base64.b64decode(encrypted, validate=True)
    db.execute("INSERT OR REPLACE INTO account_histories VALUES (?,?,?,?)", (account, revision + 1, mid, encrypted))
    db.execute("DELETE FROM history_uploads WHERE account=?", (account,))
    return 200, {"ok": True, "complete": True, "revision": revision + 1}
