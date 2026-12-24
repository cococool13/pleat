#!/usr/bin/env python3
"""Writes site/public/index.html and the table in README.md from bench/results.json."""
import json, re, shutil, statistics, sys
from html import escape
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
report = json.loads(Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / "bench/results.json").read_text())
runs, apps, machine = report["runs"], report["apps"], report["machine"]
REPO = "https://github.com/cococool13/pleat"
SETS = {"enwik9": "a 1 GB text file", "electron": "an app, Electron.app", "val2017": "5,000 photos", "linux": "the Linux source, 92,000 files"}
VERBS = {"open": "Double-clicking", "extract": "Unzipping", "untar": "Unpacking a .tar.gz of", "compress": "Zipping"}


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
memory = [(tool, max(middle(key, tool, "memory") for key in runs if tool in runs[key] and not key.startswith("open")))
          for tool in runs["extract/enwik9"]]
charts = "\n".join(f"<section><h3>{escape(title(key))}</h3>{chart(key)}</section>" for key in order)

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

<h2>Every test</h2>
<div class="tests">
{charts}
</div>

<section>
<h2>App size</h2>
{bars([(name, app["bytes"], "") for name, app in apps.items()], megabytes)}
</section>

<section>
<h2>Where Pleat is worse</h2>
<p>It uses the most memory, because it works on many parts of a file at once. This is the highest median across the tests.</p>
{bars([(tool, value, "") for tool, value in memory], lambda value: f"{value / 1e6:.0f} MB")}
<p>With thousands of small files the lead shrinks, because macOS limits how fast files can be created. Pleat can’t open Zstandard archives, or 7z and RAR archives with a password.</p>
</section>

<section>
<h2>How it was measured</h2>
<p>{report["rounds"]} rounds on {report["date"]} on an {escape(machine["chip"])} with {machine["cores"]} cores, macOS {escape(machine["macos"])}. Tools ran in a new order each round, and the charts show the median. Every output was compared file by file with the archive’s own checksums.</p>
<p>For the other apps, the test runs the engine inside each app without its window, at its default level. Keka and BetterZip use 7-Zip. The Unarchiver and MacPacker use XADMaster. “macOS” is Apple’s <code>ditto</code>, or <code>tar</code> for the .tar.gz. Double-clicking was timed only for Pleat and Archive Utility, from the closed app to the finished file.</p>
<p>To run it yourself, with 20 GB free:</p>
<pre><code>git clone {REPO}
python3 pleat/bench/bench.py</code></pre>
<p><a href="{REPO}/blob/main/bench/RESULTS.md">All results with ranges</a></p>
</section>

<footer><a href="{REPO}">Source code</a> <span>Pleat collects nothing.</span></footer>
</main>
</body>
</html>
"""
(ROOT / "site/public/index.html").write_text(page)
shutil.copy(ROOT / "App/Assets.xcassets/AppIcon.appiconset/icon_256@1x.png", ROOT / "site/public/icon.png")

lines = ["| Test | Pleat | " + " | ".join(name for name in runs["extract/enwik9"] if name != "Pleat") + " |"]
others = [name for name in runs["extract/enwik9"] if name != "Pleat"]
lines.append("| --- |" + " ---: |" * (len(others) + 1))
for key in ["extract/enwik9"] + [key for key in order if not key.startswith("open")]:
    lines.append(f"| {title(key)} | {seconds(middle(key, 'Pleat'))} | "
                 + " | ".join(seconds(middle(key, tool)) if tool in runs[key] else "" for tool in others) + " |")
lines.append(f"| App size | {megabytes(ours)} | "
             + " | ".join(megabytes(apps[name]["bytes"]) if name in apps else "" for name in others) + " |")
readme = ROOT / "README.md"
readme.write_text(re.sub(r"(<!-- results -->\n).*?(<!-- /results -->)", lambda m: m[1] + "\n".join(lines) + "\n" + m[2],
                         readme.read_text(), flags=re.S))
