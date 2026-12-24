#!/usr/bin/env python3
"""Times Pleat against other Mac archivers on the same files. See bench/README.md.

  bench.py                 download, run everything, write results.json and RESULTS.md
  bench.py --rounds 1      a quick look
  bench.py --only enwik9   one set of files
"""
import argparse, hashlib, json, os, platform, random, re, shutil, stat, statistics, subprocess, sys, tarfile, time, zipfile, zlib
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
WORK = Path(os.environ.get("PLEAT_BENCH_WORK", Path.home() / "Library/Caches/pleat-bench"))

# name: (url, sha256, Homebrew installs in the year to 24 December 2026)
APPS = {
    "Keka": ("https://github.com/aonez/Keka/releases/download/v1.6.8/Keka-1.6.8.dmg",
             "25a4daf0492b7e3bca043c8a7ba1ae97507dd8dbf872811daf74b01f16a12125", 46621),
    "The Unarchiver": ("https://dl.devmate.com/com.macpaw.site.theunarchiver/147/1742287964/TheUnarchiver-147.zip",
                       "d0d8dd2e028519ece5eeb0f018b3392f67e1c85053472ccbbaee64e87f173a28", 22896),
    "MacPacker": ("https://github.com/sarensw/MacPacker/releases/download/v1.4.0/MacPacker_v1.4.0.zip",
                  "3427070585a3aa1d63d42a06f6b4be2da134c30a30c974d379c7cabc039c7014", 11469),
    "BetterZip": ("https://macitbetter.com/dl/BetterZip-6.2.1.zip",
                  "aae324b9ea73f77cca714ae1411dde0b54cf5be844161b6f9b1f44b8949c3fad", 3716),
}
FILES = {
    "enwik9.zip": ("https://mattmahoney.net/dc/enwik9.zip",
                   "99cdb5ac84392252d3f0912ccedd195bc95bd80cbef3b0cdf2eee4ad9a3b7a51"),
    "val2017.zip": ("http://images.cocodataset.org/zips/val2017.zip",
                    "4f7e2ccb2866ec5041993c9cf2a952bbed69647b115d0f74da7ce8f4bef82f05"),
    "linux.tar.gz": ("https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.12.tar.gz",
                     "1376ce98485a0c8de4635d0bfb88760924e4a818c0439d830738bb1c690b7ca4"),
    "electron.zip": ("https://github.com/electron/electron/releases/download/v38.0.0/electron-v38.0.0-darwin-arm64.zip",
                     "602d669ce7e7e390fecaaf71f6c5feeceb406006d6821a7527b8e77c4153d53a"),
}
SETS = {
    "enwik9": "One 1 GB text file",
    "electron": "Electron.app",
    "val2017": "5,000 photos",
    "linux": "Linux source, 92,000 files",
}


def run(*command, **options):
    return subprocess.run([str(c) for c in command], check=True, **options)


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as file:
        while piece := file.read(1 << 22):
            digest.update(piece)
    return digest.hexdigest()


def fetch(url, digest, target):
    if not target.exists():
        print("downloading", url, file=sys.stderr)
        part = target.with_name(target.name + ".part")
        run("curl", "-fL", "--retry", "3", "-o", part, url)
        part.rename(target)
    if sha256(target) != digest:
        sys.exit(f"{target} is not the file this benchmark was written for. Delete it and try again.")
    return target


# Setup ---------------------------------------------------------------------------------


def prepare(pleat_app):
    for name in ("downloads", "apps", "source", "archives", "tools"):
        (WORK / name).mkdir(parents=True, exist_ok=True)
    downloads, apps, source, archives, tools = (WORK / n for n in ("downloads", "apps", "source", "archives", "tools"))

    found = {}
    for name, (url, digest, _) in APPS.items():
        package = fetch(url, digest, downloads / url.rsplit("/", 1)[1])
        app = apps / f"{name}.app"
        if not app.exists():
            if package.suffix == ".dmg":
                mount = WORK / "mount"
                run("hdiutil", "attach", "-quiet", "-nobrowse", "-readonly", "-mountpoint", mount, package)
                try:
                    run("ditto", mount / f"{name}.app", app)
                finally:
                    run("hdiutil", "detach", "-quiet", mount)
            else:
                box = WORK / "unpack"
                shutil.rmtree(box, ignore_errors=True)
                run("ditto", "-xk", package, box)
                next(box.glob("**/*.app")).rename(app)
                shutil.rmtree(box)
        found[name] = app

    # Keka's copy of 7-Zip only starts inside Keka's sandbox. Signing a copy again drops
    # that restriction; the code that runs is the same.
    seven = tools / "keka7zz"
    if not seven.exists():
        inside = found["Keka"] / "Contents/MacOS"
        shutil.copy2(inside / "keka7zz", seven)
        shutil.copy2(inside / "7z.so", tools / "7z.so")
        for item in (seven, tools / "7z.so"):
            run("codesign", "-f", "-s", "-", item, stderr=subprocess.DEVNULL)
    xad = tools / "xad"
    if not xad.exists() or xad.stat().st_mtime < (HERE / "xad.m").stat().st_mtime:
        run("clang", "-O2", "-fobjc-arc", "-arch", "arm64", "-framework", "Foundation", HERE / "xad.m", "-o", xad)

    for name, (url, digest) in FILES.items():
        fetch(url, digest, archives / name)
    for name in SETS:
        if (source / name).exists():
            continue
        box = source / (name + ".part")
        shutil.rmtree(box, ignore_errors=True)
        box.mkdir()
        if name == "linux":
            run("tar", "xf", archives / "linux.tar.gz", "-C", box)
        else:
            run("ditto", "-xk", archives / f"{name}.zip", box)
        box.rename(source / name)
    if not (archives / "linux.zip").exists():
        run("zip", "-qry", archives / "linux.zip", "linux-6.12", cwd=source / "linux")

    pleat = Path(pleat_app).resolve()
    return found | {"Pleat": pleat}, tools


def tools_for(apps, tools):
    """How each app's own engine is started. {a} is the archive, {o} the output, {i} the item.

    -snl and -snld20 are the switches Keka passes to 7-Zip so that links survive.
    """
    pleat = apps["Pleat"] / "Contents/Helpers/pleat"
    better = apps["BetterZip"] / "Contents/Helpers/7za"
    seven = tools / "keka7zz"

    def xad(name):
        frameworks = apps[name] / "Contents/Frameworks"
        return (["env", f"DYLD_FRAMEWORK_PATH={frameworks}", tools / "xad", frameworks / "XADMaster.framework", "{a}", "{o}"],)

    extract = {
        "Pleat": ([pleat, "extract", "{a}", "{o}"],),
        "Keka": ([seven, "x", "-y", "-bso0", "-bsp0", "-snld20", "-o{o}", "{a}"],),
        "BetterZip": ([better, "x", "-y", "-bso0", "-bsp0", "-snld20", "-o{o}", "{a}"],),
        "The Unarchiver": xad("The Unarchiver"),
        "MacPacker": xad("MacPacker"),
        "macOS": (["/usr/bin/ditto", "-xk", "{a}", "{o}"],),
    }
    untar = {
        "Pleat": extract["Pleat"],
        "Keka": ([seven, "x", "-so", "-bsp0", "{a}"], [seven, "x", "-y", "-bso0", "-bsp0", "-si", "-ttar", "-snld20", "-o{o}"]),
        "BetterZip": ([better, "x", "-so", "-bsp0", "{a}"], [better, "x", "-y", "-bso0", "-bsp0", "-si", "-ttar", "-snld20", "-o{o}"]),
        "The Unarchiver": extract["The Unarchiver"],
        "MacPacker": extract["MacPacker"],
        "macOS": (["/usr/bin/tar", "xf", "{a}", "-C", "{o}"],),
    }
    compress = {
        "Pleat": ([pleat, "compress", "{i}", "--to", "{o}"],),
        "Keka": ([seven, "a", "-tzip", "-snl", "-bso0", "-bsp0", "{o}/out.zip", "{i}"],),
        "BetterZip": ([better, "a", "-tzip", "-snl", "-bso0", "-bsp0", "{o}/out.zip", "{i}"],),
        "macOS": (["/usr/bin/ditto", "-ck", "--sequesterRsrc", "--keepParent", "{i}", "{o}/out.zip"],),
    }
    return extract, untar, compress


# Measuring -----------------------------------------------------------------------------


def measure(commands, **places):
    """Wall time from start to exit, and the peak memory of the biggest process."""
    ready = [["/usr/bin/time", "-l"] + [str(part).format(**places) if "{" in str(part) else str(part) for part in command]
             for command in commands]
    load = os.getloadavg()[0]
    start = time.perf_counter()
    running, before = [], subprocess.DEVNULL
    for command in ready:
        last = command is ready[-1]
        process = subprocess.Popen(command, stdin=before, stdout=subprocess.DEVNULL if last else subprocess.PIPE,
                                   stderr=subprocess.PIPE)
        if before is not subprocess.DEVNULL:
            before.close()
        before = process.stdout
        running.append(process)
    notes = [process.stderr.read().decode(errors="replace") for process in running]
    codes = [process.wait() for process in running]
    seconds = time.perf_counter() - start
    memory = max(int(re.search(r"(\d+)\s+peak memory footprint", note)[1]) for note in notes)
    cpu = sum(float(x) for note in notes for x in re.search(r"([\d.]+) user\s+([\d.]+) sys", note).groups())
    return {"seconds": round(seconds, 4), "cpu": round(cpu, 2), "memory": memory, "ok": not any(codes), "load": round(load, 1)}


def double_click(app, archive, folder, count, size):
    """Time from opening an archive, app not running, until every byte is in place."""
    copy = folder / archive.name
    run("cp", "-c", archive, copy)
    subprocess.run(["killall", "-q", app.stem], stderr=subprocess.DEVNULL)
    time.sleep(1.5)
    load, start = os.getloadavg()[0], time.perf_counter()
    run("open", "-a", app, copy)
    while time.perf_counter() - start < 120:
        # The archive itself is one of the files. Hidden ones are not finished yet.
        files = [os.path.join(where, name) for where, _, names in os.walk(folder) if "/." not in where for name in names]
        if len(files) > count and sum(os.stat(path).st_size for path in files) >= size + archive.stat().st_size:
            return {"seconds": round(time.perf_counter() - start, 4), "ok": True, "load": round(load, 1)}
        time.sleep(0.005)
    return {"seconds": 120.0, "ok": False, "load": round(load, 1), "problem": "failed"}


# Checking ------------------------------------------------------------------------------


def expected(archive):
    """Size and CRC-32 of every file, and the target of every link, as Python reads them."""
    cache = WORK / f"{archive.name}.expected.json"
    if cache.exists() and cache.stat().st_mtime > archive.stat().st_mtime:
        return Counter({tuple(k): n for k, n in json.loads(cache.read_text())})
    found = Counter()
    if archive.suffix == ".zip":
        with zipfile.ZipFile(archive) as file:
            for item in file.infolist():
                if stat.S_ISLNK(item.external_attr >> 16):
                    found["link", file.read(item).decode()] += 1
                elif not item.is_dir() and not item.filename.startswith("__MACOSX/"):
                    found[item.file_size, item.CRC] += 1
    else:
        with tarfile.open(archive) as file:
            for item in file:
                if item.issym():
                    found["link", item.linkname] += 1
                elif item.isreg():
                    found[item.size, zlib.crc32(file.extractfile(item).read())] += 1
    cache.write_text(json.dumps([[k, n] for k, n in found.items()]))
    return found


def on_disk(folder):
    paths = [os.path.join(where, name) for where, _, names in os.walk(folder) for name in names]
    paths += [os.path.join(where, name) for where, names, _ in os.walk(folder) for name in names
              if os.path.islink(os.path.join(where, name))]
    paths = [p for p in paths if os.path.basename(p) != ".DS_Store"]

    def check(path):
        if os.path.islink(path):
            return "link", os.readlink(path)
        crc, size = 0, 0
        with open(path, "rb") as file:
            while piece := file.read(1 << 22):
                crc, size = zlib.crc32(piece, crc), size + len(piece)
        return size, crc

    with ThreadPoolExecutor(8) as pool:
        return Counter(pool.map(check, paths, chunksize=64))


def verdict(want, have):
    missing, extra = sum((want - have).values()), sum((have - want).values())
    return "" if not missing and not extra else f"{missing} missing or changed, {extra} unexpected"


def clear(folder):
    # Finder may add a .DS_Store while this deletes, so look again.
    while folder.exists():
        subprocess.run(["chmod", "-R", "u+rwx", folder], stderr=subprocess.DEVNULL)
        shutil.rmtree(folder, ignore_errors=True)
    folder.mkdir()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--app", default="/Applications/Pleat.app", help="the Pleat.app to test")
    parser.add_argument("--rounds", type=int, default=5)
    parser.add_argument("--only", choices=SETS)
    parser.add_argument("--prepare", action="store_true", help="download everything, then stop")
    options = parser.parse_args()
    if not Path(options.app).exists():
        sys.exit(f"No Pleat at {options.app}. Install it or pass --app.")

    apps, tools = prepare(options.app)
    if options.prepare:
        return
    extract, untar, compress = tools_for(apps, tools)
    archives, source, out = WORK / "archives", WORK / "source", WORK / "out"
    chosen = [options.only] if options.only else list(SETS)

    jobs = []
    for name in chosen:
        jobs += [("extract", name, archives / f"{name}.zip", tool, command) for tool, command in extract.items()]
        if name == "linux":
            jobs += [("untar", name, archives / "linux.tar.gz", tool, command) for tool, command in untar.items()]
        item = {"enwik9": "enwik9/enwik9", "electron": "electron/Electron.app", "val2017": "val2017/val2017",
                "linux": "linux/linux-6.12"}[name]
        jobs += [("compress", name, source / item, tool, command) for tool, command in compress.items()]

    runs = {}
    order = random.Random(1)
    for round_number in range(options.rounds):
        # Tools take turns in a new order each round, so no one always gets the quiet moment.
        order.shuffle(jobs)
        jobs.sort(key=lambda job: (chosen.index(job[1]), job[0], str(job[2])))
        warm = None
        for kind, name, subject, tool, command in jobs:
            if subject != warm:
                # Everyone reads from memory, so the test is about the tools, not the disk.
                run("sh", "-c", 'find "$0" -type f -print0 | xargs -0 cat > /dev/null', subject)
                warm = subject
            clear(out)
            time.sleep(0.5)
            result = measure(command, a=subject, o=out, i=subject)
            if kind == "compress":
                made = next(out.glob("*.zip"), None)
                result["bytes"] = made.stat().st_size if made else 0
                result["ok"] &= made is not None
            if not result["ok"]:
                result["problem"] = "failed"
            elif round_number == 0:
                if kind == "compress":
                    tested = subprocess.run(["/usr/bin/unzip", "-tqq", made], capture_output=True).returncode == 0
                    result["problem"] = verdict(on_disk(subject) if subject.is_dir() else on_disk(subject.parent),
                                                expected_fresh(made)) if tested else "unzip reports damage"
                else:
                    result["problem"] = verdict(expected(subject), on_disk(out))
            runs.setdefault(f"{kind}/{name}", {}).setdefault(tool, []).append(result)
            print(f"{round_number + 1}/{options.rounds} {kind:8} {name:9} {tool:15} {result['seconds']:8.2f} s "
                  f"{result['memory'] / 1e6:6.1f} MB {result.get('bytes', '')} {result.get('problem', '')}", flush=True)
    if "enwik9" in chosen:
        utility = Path("/System/Library/CoreServices/Applications/Archive Utility.app")
        for round_number in range(options.rounds):
            for tool, app in order.sample([("Pleat", apps["Pleat"]), ("Archive Utility", utility)], 2):
                clear(out)
                result = double_click(app, archives / "enwik9.zip", out, 1, 1_000_000_000)
                if result["ok"] and round_number == 0:
                    (out / "enwik9.zip").unlink()
                    result["problem"] = verdict(expected(archives / "enwik9.zip"), on_disk(out))
                runs.setdefault("open/enwik9", {}).setdefault(tool, []).append(result)
                print(f"{round_number + 1}/{options.rounds} open     enwik9    {tool:15} {result['seconds']:8.2f} s "
                      f"{result.get('problem', '')}", flush=True)
    clear(out)
    out.rmdir()

    def size(app):
        return int(subprocess.check_output(["du", "-sk", app]).split()[0]) * 1024

    def version(app):
        return subprocess.check_output(["defaults", "read", str(app / "Contents/Info"), "CFBundleShortVersionString"], text=True).strip()

    report = {
        "date": time.strftime("%Y-%m-%d"),
        "machine": {
            "chip": subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"], text=True).strip(),
            "cores": os.cpu_count(), "memory_gb": round(os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 2**30),
            "macos": platform.mac_ver()[0],
        },
        "rounds": options.rounds,
        "apps": {name: {"version": version(app), "bytes": size(app)} | ({"installs": APPS[name][2]} if name in APPS else {})
                 for name, app in apps.items()},
        "runs": runs,
    }
    target = WORK if options.only else HERE
    (target / "results.json").write_text(json.dumps(report, indent=1) + "\n")
    (target / "RESULTS.md").write_text(table(report))
    print("\n" + table(report))


def expected_fresh(made):
    found = expected(made)
    (WORK / f"{made.name}.expected.json").unlink()
    return found


def middle(runs, key):
    return statistics.median(run[key] for run in runs)


def table(report):
    machine, lines = report["machine"], []
    lines += ["# Results", "",
              f"{report['date']}, {machine['chip']}, {machine['cores']} cores, {machine['memory_gb']} GB, "
              f"macOS {machine['macos']}. Median of {report['rounds']} runs, slowest and fastest in brackets.", "",
              "Written by `bench.py`. Every run is in `results.json`.", "", *([report["note"], ""] if "note" in report else []), "## App size", "",
              "| App | Version | On disk |", "| --- | --- | ---: |"]
    for name, app in sorted(report["apps"].items(), key=lambda item: item[1]["bytes"]):
        lines.append(f"| {name} | {app['version']} | {app['bytes'] / 1e6:.1f} MB |")
    titles = {"open": "Double-click a .zip, from closed app to finished file", "extract": "Unzip", "untar": "Unpack .tar.gz", "compress": "Zip"}
    for key, tools in report["runs"].items():
        kind, name = key.split("/")
        packing, engine = kind == "compress", kind != "open"
        lines += ["", f"## {titles[kind]}: {SETS[name]}", "",
                  "| Tool | Time | Compared with Pleat |" + (" Peak memory |" if engine else "") + (" Archive |" if packing else "") + " Check |",
                  "| --- | ---: | ---: |" + (" ---: |" if engine else "") + (" ---: |" if packing else "") + " --- |"]
        ours = middle(tools["Pleat"], "seconds")
        for tool, runs in sorted(tools.items(), key=lambda item: middle(item[1], "seconds")):
            times = [run["seconds"] for run in runs]
            problem = next((run["problem"] for run in runs if run.get("problem")), "")
            ratio = "" if tool == "Pleat" else f"{middle(runs, 'seconds') / ours:.1f}×"
            lines.append(f"| {tool} | {statistics.median(times):.2f} s ({min(times):.2f}–{max(times):.2f}) | {ratio} |"
                         + (f" {middle(runs, 'memory') / 1e6:.1f} MB |" if engine else "")
                         + (f" {middle(runs, 'bytes') / 1e6:.1f} MB |" if packing else "") + f" {problem or 'identical'} |")
    return "\n".join(lines) + "\n"


if __name__ == "__main__":
    main()
