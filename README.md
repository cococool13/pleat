# Pleat

A Mac app that zips and unzips files on every core. Free, and under a megabyte.

[Download](https://github.com/cococool13/pleat/releases/latest/download/Pleat.zip), or:

```sh
brew install --cask cococool13/tap/pleat
```

Needs macOS 26 and Apple silicon. Opens ZIP, gzip, tar, 7z, RAR, xz and bzip2, and ZIPs with a password. Makes ZIP.

Drop files on the window, double-click an archive, or right-click files in Finder and choose Compress with Pleat. ⌘Z moves the result to the Trash.

## Results

<!-- results -->
| Test | Pleat | Keka | The Unarchiver | MacPacker | BetterZip | macOS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Unzipping a 1 GB text file | 0.60 s | 2.71 s | 1.21 s | 1.16 s | 2.67 s | 0.92 s |
| Zipping a 1 GB text file | 9.77 s | 56.9 s |  |  | 58.1 s | 18.1 s |
| Zipping an app, Electron.app | 1.79 s | 7.12 s |  |  | 7.11 s | 5.62 s |
| Zipping 5,000 photos | 0.58 s | 0.81 s |  |  | 0.88 s | 10.8 s |
| Zipping the Linux source, 92,000 files | 4.02 s | 5.38 s |  |  | 6.61 s | 38.5 s |
| Unzipping an app, Electron.app | 0.19 s | 0.83 s | 0.44 s | 0.45 s | 0.81 s | 0.43 s |
| Unzipping 5,000 photos | 0.20 s | 0.51 s | 0.67 s | 0.67 s | 0.50 s | 1.14 s |
| Unzipping the Linux source, 92,000 files | 3.95 s | 9.35 s | 9.63 s | 9.26 s | 8.93 s | 21.3 s |
| Unpacking a .tar.gz of the Linux source, 92,000 files | 4.07 s | 7.58 s | 9.50 s | 9.44 s | 7.17 s | 7.46 s |
| App size | 0.8 MB | 38.3 MB | 50.4 MB | 34.7 MB | 55.7 MB |  |
<!-- /results -->

Median times.

<!-- memory -->
| Test | Pleat | Keka | The Unarchiver | MacPacker | BetterZip | macOS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Unzipping a 1 GB text file | 2.1 MB | 3.1 MB | 4.0 MB | 4.0 MB | 3.6 MB | 2.2 MB |
| Zipping a 1 GB text file | 2.3 MB | 8.1 MB |  |  | 8.6 MB | 2.4 MB |
| Zipping an app, Electron.app | 2.9 MB | 361.2 MB |  |  | 361.6 MB | 3.4 MB |
| Zipping 5,000 photos | 4.0 MB | 353.0 MB |  |  | 353.5 MB | 4.9 MB |
| Zipping the Linux source, 92,000 files | 14.4 MB | 445.4 MB |  |  | 451.3 MB | 53.6 MB |
| Unzipping an app, Electron.app | 2.1 MB | 3.9 MB | 5.7 MB | 5.8 MB | 4.7 MB | 2.4 MB |
| Unzipping 5,000 photos | 1.6 MB | 4.0 MB | 12.7 MB | 12.7 MB | 4.8 MB | 2.4 MB |
| Unzipping the Linux source, 92,000 files | 2.1 MB | 36.8 MB | 202.7 MB | 202.4 MB | 38.2 MB | 3.7 MB |
| Unpacking a .tar.gz of the Linux source, 92,000 files | 3.4 MB | 3.8 MB | 50.2 MB | 50.0 MB | 4.5 MB | 4.1 MB |
<!-- /memory -->

Peak memory of each app's engine, without its window. [bench/RESULTS.md](bench/RESULTS.md) has the ranges and archive sizes.

## Run the benchmark

```sh
python3 bench/bench.py
```

It needs Pleat in Applications, the Xcode command line tools and 10 GB of disk space. It downloads the test files and the other apps, checks their hashes, and writes to `~/Library/Caches/pleat-bench`. [bench/README.md](bench/README.md) explains the method.

## How it works

A DEFLATE stream can normally only be read from the start, because each part refers to the 32 KB before it. Pleat starts at many points at once and leaves a placeholder wherever a part refers to bytes it doesn't have yet. It keeps only the last 32 KB of each part. Once the part before is done, those are filled in, and each part is decoded again, now with everything it needs, straight to its place in the file. A part only counts if the one before it ended on exactly the same bit, and the archive's checksum covers the whole file. [pugz](https://github.com/Piezoid/pugz) and [rapidgzip](https://github.com/mxmlnkn/rapidgzip) pioneered this. They keep all parts in memory, which takes longer than decoding twice.

To make ZIPs, all threads share one index of where the same bytes occurred before. Each takes the next 4 KB, finds the cheapest way to write it, and hands it on. The pieces are joined into blocks in order, so the result is an ordinary ZIP that any tool opens, and the same files always give the same ZIP.

The core of the decoder comes from [libdeflate](https://github.com/ebiggers/libdeflate). Formats other than ZIP and gzip are read by the libarchive that ships with macOS.

## Command line

```sh
pleat extract photos.zip ~/Desktop
pleat compress photos --to ~/Desktop
```

Homebrew installs it. Otherwise it is at `/Applications/Pleat.app/Contents/Helpers/pleat`. Set `PLEAT_PASSWORD` for archives with a password.

MIT license.
