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
<!-- /results -->

Median times. [bench/RESULTS.md](bench/RESULTS.md) has the ranges, archive sizes and memory use. Pleat uses more memory than the others in most tests.

## Run the benchmark

```sh
python3 bench/bench.py
```

It needs Pleat in Applications, the Xcode command line tools and 20 GB of disk space. It downloads the test files and the other apps, checks their hashes, and writes to `~/Library/Caches/pleat-bench`. [bench/README.md](bench/README.md) explains the method.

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
