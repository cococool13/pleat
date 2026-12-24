# Results

2026-12-24, Apple M5 Max, 18 cores, 48 GB, macOS 27.3. Median of 5 runs, slowest and fastest in brackets.

Written by `bench.py`. Every run is in `results.json`.

Pleat 1.1.0 was timed on its own, on the same day as the other apps but later and with more running on the Mac. Only the double-click test was run side by side.

## App size

| App | Version | On disk |
| --- | --- | ---: |
| Pleat | 1.1.0 | 0.8 MB |
| MacPacker | 1.4.0 | 34.7 MB |
| Keka | 1.6.8 | 38.3 MB |
| The Unarchiver | 4.3.9 | 50.4 MB |
| BetterZip | 6.2.1 | 55.7 MB |

## Zip: One 1 GB text file

| Tool | Time | Compared with Pleat | Peak memory | Archive | Check |
| --- | ---: | ---: | ---: | ---: | --- |
| Pleat | 9.77 s (7.00–12.08) |  | 2.3 MB | 311.9 MB | identical |
| macOS | 18.06 s (18.00–33.58) | 1.8× | 2.4 MB | 323.9 MB | identical |
| Keka | 56.89 s (56.15–62.47) | 5.8× | 8.1 MB | 312.7 MB | identical |
| BetterZip | 58.13 s (55.76–79.78) | 6.0× | 8.6 MB | 312.7 MB | identical |

## Unzip: One 1 GB text file

| Tool | Time | Compared with Pleat | Peak memory | Check |
| --- | ---: | ---: | ---: | --- |
| Pleat | 0.60 s (0.54–1.21) |  | 2.1 MB | identical |
| macOS | 0.92 s (0.90–1.00) | 1.5× | 2.2 MB | identical |
| MacPacker | 1.16 s (1.13–2.78) | 1.9× | 4.0 MB | identical |
| The Unarchiver | 1.21 s (1.15–1.32) | 2.0× | 4.0 MB | identical |
| BetterZip | 2.67 s (2.65–3.09) | 4.5× | 3.6 MB | identical |
| Keka | 2.71 s (2.70–3.04) | 4.5× | 3.1 MB | identical |

## Zip: Electron.app

| Tool | Time | Compared with Pleat | Peak memory | Archive | Check |
| --- | ---: | ---: | ---: | ---: | --- |
| Pleat | 1.79 s (1.67–1.83) |  | 2.9 MB | 107.5 MB | identical |
| macOS | 5.62 s (5.58–6.46) | 3.1× | 3.4 MB | 110.8 MB | identical |
| BetterZip | 7.11 s (7.08–8.11) | 4.0× | 361.6 MB | 107.5 MB | identical |
| Keka | 7.12 s (7.09–9.68) | 4.0× | 361.2 MB | 107.5 MB | identical |

## Unzip: Electron.app

| Tool | Time | Compared with Pleat | Peak memory | Check |
| --- | ---: | ---: | ---: | --- |
| Pleat | 0.19 s (0.18–0.22) |  | 2.1 MB | identical |
| macOS | 0.43 s (0.42–0.48) | 2.3× | 2.4 MB | identical |
| The Unarchiver | 0.44 s (0.43–0.49) | 2.4× | 5.7 MB | identical |
| MacPacker | 0.45 s (0.43–0.49) | 2.4× | 5.8 MB | identical |
| BetterZip | 0.81 s (0.80–0.89) | 4.3× | 4.7 MB | identical |
| Keka | 0.83 s (0.82–0.92) | 4.4× | 3.9 MB | identical |

## Zip: 5,000 photos

| Tool | Time | Compared with Pleat | Peak memory | Archive | Check |
| --- | ---: | ---: | ---: | ---: | --- |
| Pleat | 0.58 s (0.57–0.66) |  | 4.0 MB | 809.8 MB | identical |
| Keka | 0.81 s (0.79–0.93) | 1.4× | 353.0 MB | 810.1 MB | identical |
| BetterZip | 0.88 s (0.86–1.06) | 1.5× | 353.5 MB | 810.1 MB | identical |
| macOS | 10.78 s (10.77–13.13) | 18.6× | 4.9 MB | 811.5 MB | identical |

## Unzip: 5,000 photos

| Tool | Time | Compared with Pleat | Peak memory | Check |
| --- | ---: | ---: | ---: | --- |
| Pleat | 0.20 s (0.18–0.24) |  | 1.6 MB | identical |
| BetterZip | 0.50 s (0.48–0.62) | 2.4× | 4.8 MB | identical |
| Keka | 0.51 s (0.50–0.54) | 2.5× | 4.0 MB | identical |
| The Unarchiver | 0.67 s (0.64–0.71) | 3.3× | 12.7 MB | identical |
| MacPacker | 0.67 s (0.66–0.68) | 3.3× | 12.7 MB | identical |
| macOS | 1.14 s (1.12–1.33) | 5.5× | 2.4 MB | identical |

## Zip: Linux source, 92,000 files

| Tool | Time | Compared with Pleat | Peak memory | Archive | Check |
| --- | ---: | ---: | ---: | ---: | --- |
| Pleat | 4.02 s (3.91–6.63) |  | 14.4 MB | 286.4 MB | identical |
| Keka | 5.38 s (5.37–6.27) | 1.3× | 445.4 MB | 291.2 MB | identical |
| BetterZip | 6.61 s (6.49–7.52) | 1.6× | 451.3 MB | 291.2 MB | identical |
| macOS | 38.46 s (37.72–43.00) | 9.6× | 53.6 MB | 328.8 MB | identical |

## Unzip: Linux source, 92,000 files

| Tool | Time | Compared with Pleat | Peak memory | Check |
| --- | ---: | ---: | ---: | --- |
| Pleat | 3.95 s (3.10–6.46) |  | 2.1 MB | identical |
| BetterZip | 8.93 s (8.68–9.98) | 2.3× | 38.2 MB | identical |
| MacPacker | 9.26 s (9.21–11.25) | 2.3× | 202.4 MB | identical |
| Keka | 9.35 s (9.24–9.95) | 2.4× | 36.8 MB | identical |
| The Unarchiver | 9.63 s (9.19–10.89) | 2.4× | 202.7 MB | identical |
| macOS | 21.31 s (20.74–23.89) | 5.4× | 3.7 MB | identical |

## Unpack .tar.gz: Linux source, 92,000 files

| Tool | Time | Compared with Pleat | Peak memory | Check |
| --- | ---: | ---: | ---: | --- |
| Pleat | 4.07 s (3.37–7.44) |  | 3.4 MB | identical |
| BetterZip | 7.17 s (7.05–10.55) | 1.8× | 4.5 MB | 13 missing or changed, 0 unexpected |
| macOS | 7.46 s (7.13–10.21) | 1.8× | 4.1 MB | 13 missing or changed, 0 unexpected |
| Keka | 7.58 s (7.41–9.77) | 1.9× | 3.8 MB | 13 missing or changed, 0 unexpected |
| MacPacker | 9.44 s (9.14–13.46) | 2.3× | 50.0 MB | 13 missing or changed, 0 unexpected |
| The Unarchiver | 9.50 s (9.27–12.63) | 2.3× | 50.2 MB | 13 missing or changed, 0 unexpected |

## Double-click a .zip, from closed app to finished file: One 1 GB text file

| Tool | Time | Compared with Pleat | Check |
| --- | ---: | ---: | --- |
| Pleat | 0.99 s (0.86–1.06) |  | identical |
| Archive Utility | 1.60 s (1.57–1.98) | 1.6× | identical |
