"""Compile both release engines and compare every result position on synthetic history."""
import math
import random
import subprocess
import sys
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]
swift = Path(sys.argv[1]).resolve() / "Sources/Pasta"
rng = random.Random(723)
with tempfile.TemporaryDirectory() as scratch:
    temp = Path(scratch)
    rows = []
    labels = ["剪贴板", "会议记录", "发票", "设计稿", "项目计划", "季度报告", "账单", "日志"]
    for i in range(5000):
        label = rng.choice(labels)
        kind = rng.choice(["text", "image", "file"])
        txt = f"{label} Project {rng.randrange(200)} 编号{i:04} 🐈"
        if kind == "file":
            txt = f"/Users/demo/{txt}.pdf"
        rows.append(f"{kind}\t{txt}")
    data = temp / "clips"
    data.write_text("\n".join(rows))
    pool = ["jtb", "jiantieban", "会议", "hyjl", "发票", "项目计划", ".pdf", "🐈", "编号4999", "image", "不存在", "notpresent", "7", "季", "计划 project 9"]
    queries = temp / "queries"
    queries.write_text("\n".join(["jtb"] + [rng.choice(pool) for _ in range(300)]))
    subprocess.run(["swiftc", "-O", swift/"ClipItem.swift", swift/"ClipSearch.swift", root/"bench/main.swift", "-o", temp/"baseline"],check=True)
    subprocess.run(["cargo","build","--lib","--release","--example","search_bench"],cwd=root,check=True)
    def run(bin):
        return [line.split("\t") for line in subprocess.check_output([bin,data,queries],text=True).splitlines()]
    ref = run(temp/"baseline")
    native = root / "Sources/Pasta"
    subprocess.run(["swiftc","-O","-D","RUST_INDEX","-I",root/"Sources/RustSearch",native/"ClipItem.swift",native/"ClipSearch.swift",root/"bench/main.swift",root/"target/release/libpasta.a","-lsqlite3","-framework","Carbon","-framework","Vision","-framework","ServiceManagement","-o",temp/"port"],check=True)
    port = run(temp/"port")
    build,*actual = run(root/"target/release/examples/search_bench")
    assert len(ref) == len(actual)
    assert [(q,r) for q,_,r in ref] == [(q,r) for q,_,r in port]
    for (q,_,r),(u,_,s) in zip(ref,actual):
        assert q == u and r == s, q
    def p95(records):
        values = sorted(int(row[1]) for row in records[1:])
        return values[math.ceil(.95*len(values))-1]
    print(f"Rust index build {int(build[1])/1e6:.2f} ms, warm engine P95 {p95(actual)/1e6:.3f} ms")
    print(f"app search callback: cold Swift {int(ref[0][1])/1e6:.2f} ms, port {int(port[0][1])/1e6:.2f} ms")
    print(f"app search callback: warm P95 Swift {p95(ref)/1e6:.3f} ms, port {p95(port)/1e6:.3f} ms, speedup {p95(ref)/p95(port):.2f}x")
    if p95(ref) < 100 * p95(port):
        raise SystemExit("Warm P95 target missed")

    def compare_scenario(label, commands, action):
        queries.write_text("\n".join(commands))
        baseline, optimized = run(temp/"baseline"), run(temp/"port")
        assert [(q,r) for q,_,r in baseline] == [(q,r) for q,_,r in optimized]
        samples = [i for i, command in enumerate(commands) if command.startswith(action+"\t")]
        rank = math.ceil(.95*len(samples))-1
        timings = [sorted(int(records[i][1]) for i in samples)[rank]/1e6 for records in (baseline,optimized)]
        print(f"{label}: Swift {timings[0]:.3f} ms, port {timings[1]:.3f} ms, {timings[0]/timings[1]:.2f}x")
        if timings[0] < 100 * timings[1]:
            raise SystemExit(f"{label}: P95 target missed")
    compare_scenario("first search after reorder", ["jtb"]+["move\tjtb"]*51, "move")
    compare_scenario("first search returning from favorites", ["jtb"]+["pinned\tjtb","return\tjtb"]*51, "return")
    data.write_text("\n".join(f"text\t会议记录 编号{i} 剪贴板 Project 🐈" for i in range(5000)))
    compare_scenario("reorder all-match history", ["jtb"]+["move\tjtb"]*51, "move")
    compare_scenario("return to all-match history", ["jtb"]+["pinned\tjtb","return\tjtb"]*51, "return")
    for size in (2048,2049):
        data.write_text("\n".join("text\t"+f"{i} example ".ljust(size if i<250 else 60,"z") for i in range(5000)))
        compare_scenario(f"250 long records of {size} bytes", ["不存在"]+["miss\t不存在"]*50,"miss")
