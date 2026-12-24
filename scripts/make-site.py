#!/usr/bin/env python3
"""Writes site/index.html and the tables in README.md from bench/results.json."""
import json, re, shutil, statistics, sys, time
from html import escape
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
report = json.loads(Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / "bench/results.json").read_text())
runs, apps, machine = report["runs"], report["apps"], report["machine"]
REPO = "https://github.com/cococool13/pleat"
SETS = {"enwik9": "a 1 GB text file", "electron": "an app, Electron.app", "val2017": "5,000 photos", "linux": "the Linux source, 92,000 files"}
VERBS = {"open": "Double-clicking a .zip of", "extract": "Unzipping", "untar": "Unpacking a .tar.gz of", "compress": "Zipping"}


def middle(key, tool, field="seconds"):
    return statistics.median(run[field] for run in runs[key][tool])


def seconds(value):
    return f"{value:.2f} s" if value < 10 else f"{value:.1f} s"


def megabytes(value):
    return f"{value / 1e6:.1f} MB"


def bars(rows, show, live=False):
    """One bar per row, longest at full width. `live` fills each bar in its measured time."""
    longest = max(value for _, value, _ in rows)
    out = [f'<ul class="bars{" live" if live else ""}">']
    for name, value, note in sorted(rows, key=lambda row: row[1]):
        style = f"--w:{value / longest * 100:.2f}%" + (f";--t:{value:.2f}s" if live else "")
        out.append(f'<li{" class=pleat" if name == "Pleat" else ""}><span>{escape(name)}</span>'
                   f'<i style="{style}"></i><b>{show(value)}{note}</b></li>')
    return "\n".join(out + ["</ul>"])


def chart(key, live=False):
    def note(tool):
        problem = next((run["problem"] for run in runs[key][tool] if run.get("problem")), "")
        missing = re.match(r"(\d+) missing", problem)
        if missing:
            return f' <small>{missing[1]} files lost</small>'
        if problem:
            return f" <small>{escape(problem)}</small>"
        if key.startswith("compress"):
            return f' <small>{megabytes(middle(key, tool, "bytes"))}</small>'
        return ""
    return bars([(tool, middle(key, tool), note(tool)) for tool in runs[key]], seconds, live)


def title(key):
    kind, name = key.split("/")
    return f"{VERBS[kind]} {SETS[name]}"


def times(key, tool):
    return middle(key, tool) / middle(key, "Pleat")


ours = apps["Pleat"]["bytes"]
smallest = min(app["bytes"] for name, app in apps.items() if name != "Pleat")
order = [f"{kind}/{name}" for kind in ("compress", "extract", "untar", "open") for name in SETS]
order = [key for key in order if key in runs and key != "extract/enwik9"]
memory = [(tool, middle("extract/enwik9", tool, "memory")) for tool in runs["extract/enwik9"]]
engine = [key for key in runs if not key.startswith("open")]
for field in ("seconds", "memory", "bytes"):
    for key in engine:
        if field in runs[key]["Pleat"][0] and min(runs[key], key=lambda tool: middle(key, tool, field)) != "Pleat":
            print(f"Pleat does not win {field} in {key}: fix the text on the page")
NOTES = {"untar/linux": "The Linux source has 13 files whose names differ from another file’s only in capital letters, which a normal "
         "Mac disk can’t hold side by side. The other tools keep one of each pair. Pleat keeps both and numbers the second."}
charts = "\n".join(f"<section><h3>{escape(title(key))}</h3>{chart(key)}"
                   + (f'<p class="note">{NOTES[key]}</p>' if key in NOTES else "") + "</section>" for key in order)
date = time.strftime("%-d %B %Y", time.strptime(report["date"], "%Y-%m-%d"))

page = f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Pleat, a fast ZIP app for Mac</title>
<meta name="description" content="A free {megabytes(ours)} Mac app that zips and unzips on every core, with a benchmark you can run yourself.">
<meta property="og:title" content="Pleat, a fast ZIP app for Mac">
<meta property="og:description" content="Unzips a 1 GB file in {seconds(middle("extract/enwik9", "Pleat"))}. Free, {megabytes(ours)}.">
<meta property="og:image" content="https://pleat.cohencool.workers.dev/icon.png">
<meta name="color-scheme" content="light dark">
<link rel="icon" href="/icon.png" type="image/png">
<link rel="stylesheet" href="/styles.css">
</head>
<body>
<main>
<header>
<img src="/icon.png" width="88" height="88" alt="">
<h1>Pleat zips and unzips files on every core of your Mac</h1>
<p>Free, and {megabytes(ours)}. Opens ZIP, gzip, tar, 7z, RAR, xz and bzip2. Makes ZIP.</p>
<p class="get"><a class="button" href="{REPO}/releases/latest/download/Pleat.zip">Download Pleat</a> <code>brew install --cask cococool13/tap/pleat</code></p>
<p class="needs">Needs macOS 26 and Apple silicon.</p>
</header>

<section class="race">
<h2>Unzipping a 1 GB file, at real speed</h2>
{chart("extract/enwik9", live=True)}
</section>

<div><h2>Every test</h2>
<p>Sizes next to a time are the finished ZIP.</p></div>
<div class="tests">
{charts}
</div>

<section>
<h2>App size</h2>
{bars([(name, app["bytes"], "") for name, app in apps.items()], megabytes)}
</section>

<section>
<h2>Memory while unzipping the 1 GB file</h2>
{bars([(tool, value, "") for tool, value in memory], megabytes)}
<p class="note">This is each app’s engine at its peak, without its window. Pleat used the least in all {len(engine)} tests.</p>
</section>

<section>
<h2>Where Pleat falls short</h2>
<p>With thousands of small files the lead shrinks, because macOS limits how fast files can be created. Pleat can’t open Zstandard archives, or 7z and RAR archives with a password.</p>
</section>

<section>
<h2>How it was measured</h2>
<p>{report["rounds"]} rounds on {date} on an {escape(machine["chip"])} with {machine["cores"]} cores, macOS {escape(machine["macos"])}. Tools ran in a new order each round, and the charts show the median. Other programs were running, so single runs vary. In the first round, every output was compared file by file with the archive’s own checksums.{" " + escape(report["note"]) if "note" in report else ""}</p>
<p>For the other apps, the test runs the engine inside each app without its window, at its default level. Keka and BetterZip use 7-Zip. The Unarchiver and MacPacker use XADMaster. “macOS” is Apple’s <code>ditto</code>, or <code>tar</code> for the .tar.gz. Double-clicking was timed only for Pleat and Archive Utility, from the closed app to the finished file.</p>
<p>To run it yourself, with 10 GB free:</p>
<pre><code>git clone {REPO}
python3 pleat/bench/bench.py</code></pre>
<p><a href="{REPO}/blob/main/bench/RESULTS.md">All results with ranges</a></p>
</section>

<footer><a href="{REPO}">Source code</a> <span>Pleat collects nothing.</span></footer>
</main>
</body>
</html>
"""
(ROOT / "site/index.html").write_text(page)
shutil.copy(ROOT / "App/Assets.xcassets/AppIcon.appiconset/icon_256@1x.png", ROOT / "site/icon.png")

others = ["Keka", "The Unarchiver", "MacPacker", "BetterZip", "macOS"]
lines = ["| Test | Pleat | " + " | ".join(others) + " |"]
lines.append("| --- |" + " ---: |" * (len(others) + 1))
for key in ["extract/enwik9"] + [key for key in order if not key.startswith("open")]:
    lines.append(f"| {title(key)} | {seconds(middle(key, 'Pleat'))} | "
                 + " | ".join(seconds(middle(key, tool)) if tool in runs[key] else "" for tool in others) + " |")
lines.append(f"| App size | {megabytes(ours)} | "
             + " | ".join(megabytes(apps[name]["bytes"]) if name in apps else "" for name in others) + " |")
used = lines[:2]
for key in ["extract/enwik9"] + [key for key in order if not key.startswith("open")]:
    used.append(f"| {title(key)} | {megabytes(middle(key, 'Pleat', 'memory'))} | "
                + " | ".join(megabytes(middle(key, tool, "memory")) if tool in runs[key] else "" for tool in others) + " |")
readme = ROOT / "README.md"
text = readme.read_text()
for name, table in (("results", lines), ("memory", used)):
    text = re.sub(rf"(<!-- {name} -->\n).*?(<!-- /{name} -->)", lambda m: m[1] + "\n".join(table) + "\n" + m[2], text, flags=re.S)
readme.write_text(text)
