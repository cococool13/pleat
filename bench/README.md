# Method

`bench.py` times what each app does between starting and finishing a job.

- **Apps.** Keka, The Unarchiver and MacPacker are the three most installed free archivers with a window on Homebrew (46,621, 22,896 and 11,469 installs in the year to 24 December 2026). BetterZip is the most installed paid one. macOS's own `ditto` and `tar` are the baseline.
- **Engines.** The other apps can't be driven without clicking, so the test runs the engine from inside each app. That leaves out their windows and launch time, which favours them. Pleat's is the `pleat` command line tool inside its app, built from the same code.
  - Keka and BetterZip: their copies of 7-Zip, with the link switches Keka uses, at the default level.
  - The Unarchiver and MacPacker: their copies of XADMaster, started by `xad.m`. Neither is timed making ZIPs.
  - Keka's 7-Zip only starts inside Keka's sandbox. The test signs a copy again without that restriction. The code isn't changed.
- **Files.** All public, with fixed SHA-256 hashes: [enwik9](https://mattmahoney.net/dc/textdata.html), [COCO val2017](https://cocodataset.org), [Linux 6.12](https://kernel.org) and [Electron 38](https://github.com/electron/electron). `linux.zip` is made from the Linux source on your Mac with `/usr/bin/zip`.
- **Runs.** Five rounds. Tools take turns in a new order each round. Files are read into memory first, so the disk's read speed doesn't matter. Output goes to a new folder on the same disk.
- **Checks.** In the first round, the size and CRC-32 of every output file, and the target of every link, are compared with what Python reads from the archive. Every ZIP made is also tested with `unzip -t`.
- **Memory** is the peak footprint of the largest process, from `/usr/bin/time -l`. That is the memory only this process uses, as in Activity Monitor. Parts of the files that macOS keeps in memory and can drop at any time don't count, for any tool. Every app needs more on top for its window.
- **Double-click** uses the real apps: `open` the archive with the app closed, and stop when every byte is there. Only Pleat and Archive Utility are timed, since the others ask questions first.

Not covered: Intel Macs, external disks, and Archiver, which is only sold in the Mac App Store.
