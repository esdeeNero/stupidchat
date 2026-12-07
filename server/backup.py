#!/usr/bin/env python3
"""Create a consistent private SQLite snapshot while the relay is running."""
import argparse
import os
import pathlib
import sqlite3
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument("--database", type=pathlib.Path, default=pathlib.Path(__file__).with_name("relay.sqlite3"))
parser.add_argument("--output", type=pathlib.Path, required=True)
args = parser.parse_args()
source = args.database.resolve()
destination = args.output.resolve()
if not source.is_file():
    parser.error("Database does not exist")
if destination.exists():
    parser.error("Choose a new backup filename")
destination.parent.mkdir(parents=True, exist_ok=True)
fd, temporary = tempfile.mkstemp(prefix=".relay-backup-", dir=destination.parent)
os.close(fd)
try:
    with sqlite3.connect(source.as_uri() + "?mode=ro", uri=True, timeout=30) as database:
        with sqlite3.connect(temporary) as snapshot:
            database.backup(snapshot)
            if snapshot.execute("PRAGMA integrity_check").fetchone()[0] != "ok":
                raise RuntimeError("Backup integrity check failed")
    # Hard-link gives no-overwrite publication on the same filesystem.
    os.link(temporary, destination)
finally:
    os.unlink(temporary)
print("Private relay backup created")
