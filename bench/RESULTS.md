# Results

2026-12-24, Apple M5 Max, 18 cores, 48 GB, macOS 27.3. Median of 5 runs, slowest and fastest in brackets.

Written by `bench.py`. Every run is in `results.json`.

Pleat 1.2.0 was timed right after the other apps, on the same day, because its final build came after them. The double-click test was run side by side.

## App size

| App | Version | On disk |
| --- | --- | ---: |
| Pleat | 1.2.0 | 0.8 MB |
| MacPacker | 1.4.0 | 34.7 MB |
| Keka | 1.6.8 | 38.3 MB |
| The Unarchiver | 4.3.9 | 50.4 MB |
| BetterZip | 6.2.1 | 55.7 MB |

## Zip: One 1 GB text file

| Tool | Time | Compared with Pleat | Peak memory | Archive | Check |
| --- | ---: | ---: | ---: | ---: | --- |
| Pleat | 2.99 s (2.99–3.02) |  | 2.3 MB | 312.2 MB | identical |
| macOS | 18.01 s (17.98–18.04) | 6.0× | 2.4 MB | 323.9 MB | identical |
| BetterZip | 56.06 s (55.92–56.43) | 18.8× | 8.7 MB | 312.7 MB | identical |
| Keka | 56.13 s (56.08–56.30) | 18.8× | 8.0 MB | 312.7 MB | identical |

## Unzip: One 1 GB text file

| Tool | Time | Compared with Pleat | Peak memory | Check |
| --- | ---: | ---: | ---: | --- |
| Pleat | 0.27 s (0.27–0.34) |  | 2.1 MB | identical |
| macOS | 0.92 s (0.90–0.93) | 3.4× | 2.2 MB | identical |
| MacPacker | 1.14 s (1.14–1.34) | 4.2× | 4.0 MB | identical |
| The Unarchiver | 1.15 s (1.15–1.59) | 4.2× | 4.0 MB | identical |
| BetterZip | 2.65 s (2.65–2.66) | 9.7× | 3.6 MB | identical |
| Keka | 2.71 s (2.69–2.72) | 9.9× | 3.1 MB | identical |

## Zip: Electron.app

| Tool | Time | Compared with Pleat | Peak memory | Archive | Check |
| --- | ---: | ---: | ---: | ---: | --- |
| Pleat | 0.64 s (0.64–0.66) |  | 3.3 MB | 107.4 MB | identical |
| macOS | 5.58 s (5.57–5.58) | 8.7× | 3.4 MB | 110.8 MB | identical |
| BetterZip | 7.08 s (7.07–7.10) | 11.0× | 361.6 MB | 107.5 MB | identical |
| Keka | 7.10 s (7.08–7.11) | 11.0× | 361.5 MB | 107.5 MB | identical |

## Unzip: Electron.app

| Tool | Time | Compared with Pleat | Peak memory | Check |
| --- | ---: | ---: | ---: | --- |
| Pleat | 0.14 s (0.13–0.14) |  | 2.1 MB | identical |
| macOS | 0.43 s (0.42–0.43) | 3.0× | 2.4 MB | identical |
| MacPacker | 0.43 s (0.43–0.44) | 3.0× | 5.7 MB | identical |
| The Unarchiver | 0.43 s (0.43–0.45) | 3.0× | 5.7 MB | identical |
| BetterZip | 0.80 s (0.80–0.80) | 5.6× | 4.7 MB | identical |
| Keka | 0.82 s (0.82–0.83) | 5.8× | 3.9 MB | identical |

## Zip: 5,000 photos

| Tool | Time | Compared with Pleat | Peak memory | Archive | Check |
| --- | ---: | ---: | ---: | ---: | --- |
| Pleat | 0.40 s (0.39–0.40) |  | 3.9 MB | 809.8 MB | identical |
| Keka | 0.78 s (0.77–0.78) | 2.0× | 352.4 MB | 810.1 MB | identical |
| BetterZip | 0.87 s (0.86–0.87) | 2.2× | 352.5 MB | 810.1 MB | identical |
| macOS | 10.73 s (10.73–10.74) | 27.0× | 4.9 MB | 811.5 MB | identical |

## Unzip: 5,000 photos

| Tool | Time | Compared with Pleat | Peak memory | Check |
| --- | ---: | ---: | ---: | --- |
| Pleat | 0.20 s (0.19–0.20) |  | 1.1 MB | identical |
| BetterZip | 0.45 s (0.43–0.46) | 2.3× | 4.7 MB | identical |
| Keka | 0.47 s (0.46–0.48) | 2.4× | 4.0 MB | identical |
| The Unarchiver | 0.63 s (0.62–0.66) | 3.2× | 12.7 MB | identical |
| MacPacker | 0.63 s (0.62–0.64) | 3.2× | 12.7 MB | identical |
| macOS | 1.06 s (0.88–1.15) | 5.4× | 2.4 MB | identical |

## Zip: Linux source, 92,000 files

| Tool | Time | Compared with Pleat | Peak memory | Archive | Check |
| --- | ---: | ---: | ---: | ---: | --- |
| Pleat | 1.65 s (1.65–1.66) |  | 11.2 MB | 290.4 MB | identical |
| Keka | 5.32 s (5.30–5.35) | 3.2× | 445.7 MB | 291.2 MB | identical |
| BetterZip | 6.47 s (6.36–6.77) | 3.9× | 452.0 MB | 291.2 MB | identical |
| macOS | 37.34 s (37.22–37.57) | 22.6× | 55.5 MB | 328.8 MB | identical |

## Unzip: Linux source, 92,000 files

| Tool | Time | Compared with Pleat | Peak memory | Check |
| --- | ---: | ---: | ---: | --- |
| Pleat | 2.86 s (2.85–3.00) |  | 2.1 MB | identical |
| BetterZip | 8.65 s (8.43–8.74) | 3.0× | 38.3 MB | identical |
| MacPacker | 8.95 s (8.90–9.22) | 3.1× | 202.4 MB | identical |
| The Unarchiver | 8.95 s (8.88–9.05) | 3.1× | 202.4 MB | identical |
| Keka | 9.05 s (8.88–9.13) | 3.2× | 36.7 MB | identical |
| macOS | 20.63 s (20.35–20.88) | 7.2× | 3.7 MB | identical |

## Unpack .tar.gz: Linux source, 92,000 files

| Tool | Time | Compared with Pleat | Peak memory | Check |
| --- | ---: | ---: | ---: | --- |
| Pleat | 2.90 s (2.88–2.91) |  | 3.0 MB | identical |
| macOS | 6.86 s (6.82–6.90) | 2.4× | 4.0 MB | 13 missing or changed, 0 unexpected |
| BetterZip | 6.86 s (6.71–7.01) | 2.4× | 4.5 MB | 13 missing or changed, 0 unexpected |
| Keka | 7.34 s (7.12–7.42) | 2.5× | 3.8 MB | 13 missing or changed, 0 unexpected |
| MacPacker | 8.92 s (8.87–9.08) | 3.1× | 49.9 MB | 13 missing or changed, 0 unexpected |
| The Unarchiver | 8.97 s (8.95–9.07) | 3.1× | 49.9 MB | 13 missing or changed, 0 unexpected |

## Double-click a .zip, from closed app to finished file: One 1 GB text file

| Tool | Time | Compared with Pleat | Check |
| --- | ---: | ---: | --- |
| Pleat | 0.51 s (0.50–0.57) |  | identical |
| Archive Utility | 1.53 s (1.52–1.57) | 3.0× | identical |
