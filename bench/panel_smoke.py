"""Exercise AppKit in a temporary user home, without polling the system clipboard."""
import base64
import json
import sqlite3
import time
import uuid
import os
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as temp:
    sources = sorted(p for p in (root / "Sources/Pasta").glob("*.swift") if p.name != "main.swift")
    executable = Path(temp) / "panel"
    subprocess.run(["swiftc", "-O", "-I", root / "Sources/RustSearch", *sources,
                    root / "bench/panel/main.swift", root / "bench/panel/consistency.swift", root / "target/native/libpasta.a",
                    "-lsqlite3","-framework","Carbon","-framework","Vision","-framework","ServiceManagement", "-o", executable], check=True)
    failures = []
    for case in ("restore-delete", "restore-undo", "unsaved-import", "failed-undo-import", "clear", "expiry", "trim", "single-delete"):
        with tempfile.TemporaryDirectory() as home:
            env = {**os.environ, "HOME": home, "CFFIXED_USER_HOME": home}
            run = subprocess.run([executable, home, "consistency-"+case], env=env, cwd=home, timeout=30)
            if run.returncode:
                failures.append(case)
    assert not failures, failures
    env = {**os.environ, "HOME": temp, "CFFIXED_USER_HOME": temp}
    subprocess.run([executable, temp], env=env, cwd=temp, check=True, timeout=30)

    with tempfile.TemporaryDirectory() as home:
        env = {**os.environ, "HOME": home, "CFFIXED_USER_HOME": home}
        support = Path(home) / "Library/Application Support/Pasta"
        support.mkdir(parents=True)
        stamp = time.time() - 978307200  # Foundation reference date
        ids = [str(uuid.uuid4()).upper() for _ in range(2)]
        rows = [dict(kind="text", id=ids[0], date=stamp, pinned=False, text="legacy",
                     rtfData=base64.b64encode(bytes([0,42,255])).decode()),
                dict(kind="image", id=ids[1], date=stamp, pinned=False,
                     imageData=base64.b64encode(bytes([1,2,3])).decode())]
        (support/"history.json").write_text(json.dumps(rows))
        db = sqlite3.connect(support/"history.db")
        db.execute("CREATE TABLE items(id TEXT PRIMARY KEY,kind TEXT NOT NULL,text TEXT,rtf BLOB,pinned INTEGER DEFAULT 0,date REAL NOT NULL,source_bundle_id TEXT)")
        db.execute("CREATE TRIGGER fail_second BEFORE INSERT ON items WHEN new.kind='image' BEGIN SELECT RAISE(ABORT,'synthetic write failure'); END")
        db.commit()
        def launch(mode):
            subprocess.run([executable, home, mode], env=env, cwd=home, check=True, timeout=30)
        launch("failed-migration")
        assert db.execute("SELECT count(*) FROM items").fetchone() == (0,)
        db.execute("DROP TRIGGER fail_second")
        # Simulate a row committed by an older, non-transactional migrator.
        db.execute("INSERT INTO items(id,kind,text,rtf,date) VALUES(?,?,?,?,?)",
                   (ids[0], "text", "retained local text", bytes([0,42,255]), time.time()))
        db.commit()
        launch("restored-migration")
        assert db.execute("SELECT text FROM items WHERE id=?", (ids[0],)).fetchone() == ("retained local text",)
        # Simulate a restart between committing the migration and archiving the input.
        (support/"history.json.v2.bak").rename(support/"history.json")
        db.execute("UPDATE items SET date=0 WHERE kind='text'")
        db.commit()
        launch("expired-with-ocr")
        assert not (support/"history.json").exists()
        assert (support/"history.json.v2.bak").is_file()
        db.close()
        print("Second-row failure rolled back; restart restored JSON, RTF and image. Startup expired the text and queued image OCR.")
