#!/usr/bin/env python3
"""Every engine row in under two minutes, for use on each change. bench.py is the real thing.

  quick.py                          the last scripts/build.sh against dist/Pleat.app
  quick.py old/pleat new/pleat      any builds of the command line tool, side by side
  quick.py --only zip/enwik9 ...    some rows, with --rounds as many times

Other apps are not run again: their times come from results.json. Every archive is tested with
unzip and against the checksums of the files that went in, and everything unpacked is read back.
"""
import argparse, json, os, re, stat, statistics, subprocess, sys, time, zipfile
from collections import Counter
from concurrent.futures import ProcessPoolExecutor, ThreadPoolExecutor
from pathlib import Path
from bench import WORK, HERE, clear, expected, measure, run

ITEMS = {"enwik9": "enwik9/enwik9", "electron": "electron/Electron.app", "val2017": "val2017/val2017", "linux": "linux/linux-6.12"}
# row: (name in results.json, set, rounds)
ROWS = {f"{verb}/{name}": (f"{kind}/{name}", name, rounds)
        for verb, kind, plan in (("zip", "compress", (3, 3, 3, 2)), ("unzip", "extract", (3, 3, 3, 1)))
        for name, rounds in zip(ITEMS, plan)} | {"untar/linux": ("untar/linux", "linux", 1)}


def check_files(paths):
    from bench import zlib
    found = Counter()
    for path in paths:
        if os.path.islink(path):
            found["link", os.readlink(path)] += 1
            continue
        crc = size = 0
        with open(path, "rb") as file:
            while piece := file.read(1 << 20):
                crc, size = zlib.crc32(piece, crc), size + len(piece)
        found[size, crc] += 1
    return found


def on_disk(folder, pool):
    paths = [str(folder)] if folder.is_file() else []
    for where, folders, names in os.walk(folder):
        paths += [os.path.join(where, n) for n in names if n != ".DS_Store"]
        paths += [os.path.join(where, n) for n in folders if os.path.islink(os.path.join(where, n))]
    return sum(pool.map(check_files, [paths[i::64] for i in range(min(64, len(paths)))]), Counter())


def in_archive(path):
    if subprocess.run(["/usr/bin/unzip", "-tqq", path], capture_output=True).returncode:
        return None
    found = Counter()
    with zipfile.ZipFile(path) as file:
        for item in file.infolist():
            if stat.S_ISLNK(item.external_attr >> 16):
                found["link", file.read(item).decode()] += 1
            elif not item.is_dir() and not item.filename.startswith("__MACOSX/"):
                found[item.file_size, item.CRC] += 1
    return found


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("tools", nargs="*", type=Path)
    parser.add_argument("--only", action="append", help="part of a row's name")
    parser.add_argument("--rounds", type=int)
    options = parser.parse_args()
    app = "Contents/Helpers/pleat"
    tools = options.tools or [HERE.parent / "dist/Pleat.app" / app, HERE.parent / "build/Build/Products/Release/Pleat.app" / app]
    names = [re.sub(r"(/build.*Release)?/[^/]*\.app/.*", "", str(t))[-24:] for t in tools]
    rows = [r for r in ROWS if not options.only or any(o in r for o in options.only)]
    stored = json.loads((HERE / "results.json").read_text())["runs"]
    box, began = WORK / "quick", time.time()
    clear(box)
    middle = lambda runs, key: statistics.median(r[key] for r in runs)
    print(f"{'':15}" + "".join(f"{n:>33}" for n in names) + "   best other app")
    warm, checks, made = None, [], 0
    for row in rows:
        key, name, rounds = ROWS[row]
        zipping = row.startswith("zip")
        subject = WORK / "source" / ITEMS[name] if zipping else \
            WORK / "archives" / ("linux.tar.gz" if row.startswith("untar") else f"{name}.zip")
        if subject != warm:
            run("sh", "-c", 'find "$0" -type f -print0 | xargs -0 -P 8 cat > /dev/null', subject)
            warm = subject
        runs = {t: [] for t in tools}
        for number in range(options.rounds or rounds):
            for tool in tools if number % 2 == 0 else tools[::-1]:
                made += 1
                out = box / str(made)
                out.mkdir()
                time.sleep(0.2)
                command = [tool, "compress", "{i}", "--to", "{o}"] if zipping else [tool, "extract", "{a}", "{o}"]
                result = measure([command], a=subject, i=subject, o=out)
                result["bytes"] = next(out.glob("*.zip")).stat().st_size if zipping and result["ok"] else 0
                runs[tool].append(result)
                if number == 0 or not result["ok"]:
                    checks.append((f"{row} {names[tools.index(tool)]}", result["ok"], zipping, subject, out))
                elif name != "linux":
                    clear(out)
        others = [r for t, r in stored[key].items() if t != "Pleat"]
        line = f"{row:15}"
        for tool in tools:
            r = runs[tool]
            line += f"{middle(r, 'seconds'):7.2f}s {middle(r, 'cpu'):6.1f} {middle(r, 'memory') / 1e6:6.2f}MB " + (f"{r[0]['bytes'] / 1e6:7.2f} " if zipping else " " * 8)
        best = {k: min(middle(r, k) for r in others) for k in ("seconds", "memory") + (("bytes",) if zipping else ())}
        line += f"  {best['seconds']:6.2f}s {best['memory'] / 1e6:6.2f}MB " + (f"{best['bytes'] / 1e6:7.2f}" if zipping else " " * 7)
        print(line + f"  {best['seconds'] / middle(runs[tools[-1]], 'seconds'):5.1f}x", flush=True)
    timed = time.time() - began

    # All at once, now that nothing is being timed.
    with ProcessPoolExecutor(12) as files, ThreadPoolExecutor(8) as pool:
        sources = {s: pool.submit(on_disk, s, files) for s in {c[3] for c in checks if c[2]}}
        def check(item):
            name, ok, zipping, subject, out = item
            if not ok:
                return f"{name} FAILED"
            want = sources[subject].result() if zipping else expected(subject)
            have = in_archive(next(out.glob("*.zip"))) if zipping else on_disk(out, files)
            return "" if have == want else f"{name} WRONG CONTENTS"
        problems = [p for p in pool.map(check, checks) if p]
        list(pool.map(lambda folder: subprocess.run(["rm", "-rf", folder]), box.iterdir()))
    clear(box)
    box.rmdir()
    print("\n".join(problems) or f"All {len(checks)} results identical to their source.")
    print(f"{timed:.0f} s timing, {time.time() - began - timed:.0f} s checking, load {os.getloadavg()[0]:.1f}")
    sys.exit(bool(problems))


if __name__ == "__main__":
    main()
