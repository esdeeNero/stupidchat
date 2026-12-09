"""Transactional byte accounting avoids rescanning encrypted media per packet."""
TABLES=('messages','chunks','account_profiles','profile_uploads','account_histories','history_uploads')
def schema(db):
    db.execute('CREATE TABLE IF NOT EXISTS storage_usage(id INTEGER PRIMARY KEY CHECK(id=1),bytes INTEGER NOT NULL)')
    if not db.execute('SELECT 1 FROM storage_usage WHERE id=1').fetchone():
        total=sum(db.execute('SELECT coalesce(sum(length(body)),0) FROM '+table).fetchone()[0] for table in TABLES)
        db.execute('INSERT INTO storage_usage VALUES (1,?)',(total,))
    for table in TABLES:
        db.executescript(f'''CREATE TRIGGER IF NOT EXISTS quota_{table}_insert AFTER INSERT ON {table} BEGIN UPDATE storage_usage SET bytes=bytes+length(new.body) WHERE id=1; END;
CREATE TRIGGER IF NOT EXISTS quota_{table}_delete AFTER DELETE ON {table} BEGIN UPDATE storage_usage SET bytes=bytes-length(old.body) WHERE id=1; END;
CREATE TRIGGER IF NOT EXISTS quota_{table}_update AFTER UPDATE OF body ON {table} BEGIN UPDATE storage_usage SET bytes=bytes+length(new.body)-length(old.body) WHERE id=1; END;''')
def used(db):return db.execute('SELECT bytes FROM storage_usage WHERE id=1').fetchone()[0]
