"""Compare against the pre-persistence Rust version, on cloned synthetic databases."""
from pathlib import Path
import platform
import random
import shutil
import sqlite3
import statistics
import subprocess
import sys
import tempfile
import uuid

root = Path(__file__).resolve().parents[1]
previous = (Path(sys.argv[1]).resolve() if len(sys.argv) > 1
            else root / "bench/cold_pinyin/baseline/search-arm64")

def compile_app(project, executable):
    pasta = project / "Sources/Pasta"
    archive = project / "target/native/libpasta.a"
    if project != root and not archive.exists():
        archive = project / "target/native/libpasta_rust.a"  # Older benchmark checkout.
    subprocess.run(["swiftc", "-O", "-I", project/"Sources/RustSearch",
                    pasta/"ClipItem.swift", pasta/"ClipSearch.swift", pasta/"HistoryDB.swift",
                    root/"bench/cold_pinyin/main.swift", archive,
                    "-lsqlite3", "-framework", "Carbon", "-framework", "Vision",
                    "-framework", "ServiceManagement", "-o", executable], check=True)

def measure(app, db):
    run = subprocess.run([app, db, "search"], text=True, capture_output=True, check=True)
    lines = run.stdout.splitlines()
    timing = tuple(int(n)/1e6 for n in lines[0].split("\t"))
    second = [int(line.split("=")[1])/1e6 for line in run.stderr.splitlines() if line.startswith("second_ns=")]
    return timing + tuple(second), lines[1:]

def size_after_checkpoint(path):
    with sqlite3.connect(path) as db:
        assert db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0] == 0
    return path.stat().st_size

with tempfile.TemporaryDirectory() as temp:
    work = Path(temp)
    old, new = work/"old", work/"new"
    if previous.is_file():
        old = previous
    else:
        compile_app(previous, old)
    compile_app(root, new)
    base = work/"base.db"
    subprocess.run([old, base], check=True)
    rng = random.Random(723)
    labels = ["剪贴板", "会议记录", "发票", "设计稿", "项目计划", "季度报告", "账单", "日志"]
    records = []
    for i in range(5000):
        label = rng.choice(labels)
        kind = rng.choice(["text", "image", "file"])
        value = f"{label} Project {rng.randrange(200)} 编号{i:04} 🐈"
        if kind == "file":
            value = "/Users/demo/" + value + ".pdf"
        records.append((str(uuid.UUID(int=i+1)).upper(), kind, None if kind=="image" else value,
                        i, value if kind=="image" else None, 10000+i if kind=="image" else None))
    with sqlite3.connect(base) as db:
        db.executemany("INSERT INTO items(id,kind,text,date,ocr_text,image_byte_count) VALUES(?,?,?,?,?,?)", records)
    before = size_after_checkpoint(base)
    expected = measure(old, base)[1]
    assert len(expected) == 10 and expected[0] and expected[-1] == ""
    samples = {"before": [], "first_backfill": [], "restart": []}
    persisted = root/"bench/cold_pinyin/baseline/persisted-search-arm64"
    background = root/"bench/cold_pinyin/baseline/background-search-arm64"
    extra = {}
    sizes = []
    for i in range(7):
        copy = work/f"upgrade-{i}.db"
        shutil.copyfile(base, copy)
        timing, result = measure(new, copy)
        assert result == expected
        samples["first_backfill"].append(timing)
        sizes.append(size_after_checkpoint(copy))
        with sqlite3.connect(copy) as db:
            assert db.execute("SELECT count(*) FROM items WHERE pinyin_full IS NOT NULL AND pinyin_initials IS NOT NULL").fetchone() == (5000,)
        order = [("before", old, base), ("restart", new, copy)]
        if platform.machine() == "arm64":
            samples.setdefault("previous_persisted", [])
            order.extend([("previous_persisted", persisted, copy), ("previous_background", background, copy)])
            samples.setdefault("previous_background", [])
        for key, app, path in (order if i%2==0 else reversed(order)):
            timing, result = measure(app,path)
            assert result == expected
            samples[key].append(timing)
            if key in ("previous_background", "restart"):
                for mode in (("ocr", "burst", "ocr_primed") if key == "restart" else ("ocr", "burst")):
                    lines = subprocess.check_output([app, path, mode], text=True, timeout=30).splitlines()
                    if mode == "burst":
                        assert lines[1] == expected[1]
                    extra.setdefault((key,mode), []).append(int(lines[0])/1e6)
    for key, runs in samples.items():
        print(key, "median ms (load, first after load, total, immediate second if available)",
              *(round(statistics.median(col),3) for col in zip(*runs)))
    for (key, mode), runs in extra.items():
        print(key, mode, "median ms", round(statistics.median(runs), 3))
    total = lambda k: statistics.median(row[2] for row in samples[k])
    print("restart speedup",round(total("before")/total("restart"),2))
    print("db bytes before / after / delta:",before,statistics.median(sizes),statistics.median(sizes)-before)
    if "previous_persisted" in samples:
        print("first vs previous persisted:", round(total("previous_persisted") / total("restart"), 2), "x")
