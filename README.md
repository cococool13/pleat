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
| Unzipping a 1 GB text file | 0.27 s | 2.71 s | 1.15 s | 1.14 s | 2.65 s | 0.92 s |
| Zipping a 1 GB text file | 2.99 s | 56.1 s |  |  | 56.1 s | 18.0 s |
| Zipping an app, Electron.app | 0.64 s | 7.10 s |  |  | 7.08 s | 5.58 s |
| Zipping 5,000 photos | 0.40 s | 0.78 s |  |  | 0.87 s | 10.7 s |
| Zipping the Linux source, 92,000 files | 1.65 s | 5.32 s |  |  | 6.47 s | 37.3 s |
| Unzipping an app, Electron.app | 0.14 s | 0.82 s | 0.43 s | 0.43 s | 0.80 s | 0.43 s |
| Unzipping 5,000 photos | 0.20 s | 0.47 s | 0.63 s | 0.63 s | 0.45 s | 1.06 s |
| Unzipping the Linux source, 92,000 files | 2.86 s | 9.05 s | 8.95 s | 8.95 s | 8.65 s | 20.6 s |
| Unpacking a .tar.gz of the Linux source, 92,000 files | 2.90 s | 7.34 s | 8.97 s | 8.92 s | 6.86 s | 6.86 s |
| App size | 0.8 MB | 38.3 MB | 50.4 MB | 34.7 MB | 55.7 MB |  |
<!-- /results -->

Median times.

<!-- memory -->
| Test | Pleat | Keka | The Unarchiver | MacPacker | BetterZip | macOS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Unzipping a 1 GB text file | 2.1 MB | 3.1 MB | 4.0 MB | 4.0 MB | 3.6 MB | 2.2 MB |
| Zipping a 1 GB text file | 2.3 MB | 8.0 MB |  |  | 8.7 MB | 2.4 MB |
| Zipping an app, Electron.app | 3.3 MB | 361.5 MB |  |  | 361.6 MB | 3.4 MB |
| Zipping 5,000 photos | 3.9 MB | 352.4 MB |  |  | 352.5 MB | 4.9 MB |
| Zipping the Linux source, 92,000 files | 11.2 MB | 445.7 MB |  |  | 452.0 MB | 55.5 MB |
| Unzipping an app, Electron.app | 2.1 MB | 3.9 MB | 5.7 MB | 5.7 MB | 4.7 MB | 2.4 MB |
| Unzipping 5,000 photos | 1.1 MB | 4.0 MB | 12.7 MB | 12.7 MB | 4.7 MB | 2.4 MB |
| Unzipping the Linux source, 92,000 files | 2.1 MB | 36.7 MB | 202.4 MB | 202.4 MB | 38.3 MB | 3.7 MB |
| Unpacking a .tar.gz of the Linux source, 92,000 files | 3.0 MB | 3.8 MB | 49.9 MB | 49.9 MB | 4.5 MB | 4.0 MB |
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

The Huffman codes are built with [libdeflate](https://github.com/ebiggers/libdeflate), and the decoder borrows an idea from the standard library of [Blood](https://github.com/anomalyco/blood): one table lookup for two short codes. Formats other than ZIP and gzip are read by the libarchive that ships with macOS.

## Command line

```sh
pleat extract photos.zip ~/Desktop
pleat compress photos --to ~/Desktop
```

Homebrew installs it. Otherwise it is at `/Applications/Pleat.app/Contents/Helpers/pleat`. Set `PLEAT_PASSWORD` for archives with a password.

MIT license.
