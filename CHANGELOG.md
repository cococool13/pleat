# Changelog

## 1.2.1

- Unpacks archives whose top folder is read-only. They used to fail with "Permission denied".

## 1.2.0

- Zips a 1 GB file about three times as fast as 1.1.0, and faster than 1.0.0, in the same 2 MB of memory.
- Zips folders and apps more than twice as fast.
- Unzips a 1 GB file about twice as fast.
- Opens archives that macOS has to read from the disk first up to three times as fast.

## 1.1.0

- Uses 2 MB of memory to unzip a 1 GB file, down from 185 MB, and at most 4 MB for most jobs.
- Zipping large files is slower than in 1.0.0, because it now uses 2 MB of memory instead of 140 MB.
- Adds a small `pleat` command for Terminal, at `Contents/Helpers/pleat`. Homebrew installs it. The app itself no longer takes commands.

## 1.0.0

- Unpacks ZIP, gzip, tar, 7z, RAR, xz, bzip2 and other archives, and makes ZIPs.
