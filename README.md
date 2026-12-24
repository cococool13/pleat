# Pleat

A Mac app that zips and unzips files on every core. Free, and about half a megabyte.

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
| Unzipping a 1 GB text file | 0.32 s | 2.71 s | 1.21 s | 1.16 s | 2.67 s | 0.92 s |
| Zipping a 1 GB text file | 3.45 s | 56.9 s |  |  | 58.1 s | 18.1 s |
| Zipping an app, Electron.app | 0.81 s | 7.12 s |  |  | 7.11 s | 5.62 s |
| Zipping 5,000 photos | 0.58 s | 0.81 s |  |  | 0.88 s | 10.8 s |
| Zipping the Linux source, 92,000 files | 2.27 s | 5.38 s |  |  | 6.61 s | 38.5 s |
| Unzipping an app, Electron.app | 0.15 s | 0.83 s | 0.44 s | 0.45 s | 0.81 s | 0.43 s |
| Unzipping 5,000 photos | 0.21 s | 0.51 s | 0.67 s | 0.67 s | 0.50 s | 1.14 s |
| Unzipping the Linux source, 92,000 files | 3.17 s | 9.35 s | 9.63 s | 9.26 s | 8.93 s | 21.3 s |
| Unpacking a .tar.gz of the Linux source, 92,000 files | 2.90 s | 7.58 s | 9.50 s | 9.44 s | 7.17 s | 7.46 s |
| App size | 0.5 MB | 38.3 MB | 50.4 MB | 34.7 MB | 55.7 MB |  |
<!-- /results -->

Median times. [bench/RESULTS.md](bench/RESULTS.md) has the ranges, archive sizes and memory use. Pleat needs far more memory than the others to unzip large files: 185 MB for a 1 GB file, against 2 to 4 MB.

## Run the benchmark

```sh
python3 bench/bench.py
```

It needs Pleat in Applications, the Xcode command line tools and 10 GB of disk space. It downloads the test files and the other apps, checks their hashes, and writes to `~/Library/Caches/pleat-bench`. [bench/README.md](bench/README.md) explains the method.

## How it works

A DEFLATE stream can normally only be read from the start, because each part refers to the 32 KB before it. Pleat starts at many points at once, leaves a placeholder wherever a part refers to bytes it doesn't have yet, and fills those in when the part before is done. A part only counts if the one before it ended on exactly the same bit, and the archive's checksum covers the whole file. [pugz](https://github.com/Piezoid/pugz) and [rapidgzip](https://github.com/mxmlnkn/rapidgzip) pioneered this.

For ZIPs it makes, Pleat compresses 1 MB pieces in parallel. Each piece can refer back to the one before, so the result is an ordinary ZIP that any tool opens.

The compressor and the core of the decoder come from [libdeflate](https://github.com/ebiggers/libdeflate). Formats other than ZIP and gzip are read by the libarchive that ships with macOS.

## Command line

```sh
/Applications/Pleat.app/Contents/MacOS/Pleat extract photos.zip ~/Desktop
/Applications/Pleat.app/Contents/MacOS/Pleat compress photos --to ~/Desktop
```

Set `PLEAT_PASSWORD` for archives with a password.

MIT license.
