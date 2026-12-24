# Results

2026-12-24, Apple M5 Max, 18 cores, 48 GB, macOS 27.3. Median of 5 runs, slowest and fastest in brackets.

Written by `bench.py`. Every run is in `results.json`.

## App size

| App | Version | On disk |
| --- | --- | ---: |
| Pleat | 1.0.0 | 0.5 MB |
| MacPacker | 1.4.0 | 34.7 MB |
| Keka | 1.6.8 | 38.3 MB |
| The Unarchiver | 4.3.9 | 50.4 MB |
| BetterZip | 6.2.1 | 55.7 MB |

## Zip: One 1 GB text file

| Tool | Time | Compared with Pleat | Peak memory | Archive | Check |
| --- | ---: | ---: | ---: | ---: | --- |
| Pleat | 3.45 s (3.36–4.08) |  | 140 MB | 311.3 MB | identical |
| macOS | 18.06 s (18.00–33.58) | 5.2× | 2 MB | 323.9 MB | identical |
| Keka | 56.89 s (56.15–62.47) | 16.5× | 8 MB | 312.7 MB | identical |
| BetterZip | 58.13 s (55.76–79.78) | 16.9× | 9 MB | 312.7 MB | identical |

## Unzip: One 1 GB text file

| Tool | Time | Compared with Pleat | Peak memory | Check |
| --- | ---: | ---: | ---: | --- |
| Pleat | 0.32 s (0.32–0.83) |  | 185 MB | identical |
| macOS | 0.92 s (0.90–1.00) | 2.9× | 2 MB | identical |
| MacPacker | 1.16 s (1.13–2.78) | 3.6× | 4 MB | identical |
| The Unarchiver | 1.21 s (1.15–1.32) | 3.8× | 4 MB | identical |
| BetterZip | 2.67 s (2.65–3.09) | 8.4× | 4 MB | identical |
| Keka | 2.71 s (2.70–3.04) | 8.5× | 3 MB | identical |

## Zip: Electron.app

| Tool | Time | Compared with Pleat | Peak memory | Archive | Check |
| --- | ---: | ---: | ---: | ---: | --- |
| Pleat | 0.81 s (0.80–1.85) |  | 160 MB | 106.8 MB | identical |
| macOS | 5.62 s (5.58–6.46) | 6.9× | 3 MB | 110.8 MB | identical |
| BetterZip | 7.11 s (7.08–8.11) | 8.7× | 362 MB | 107.5 MB | identical |
| Keka | 7.12 s (7.09–9.68) | 8.7× | 361 MB | 107.5 MB | identical |

## Unzip: Electron.app

| Tool | Time | Compared with Pleat | Peak memory | Check |
| --- | ---: | ---: | ---: | --- |
| Pleat | 0.15 s (0.15–0.18) |  | 126 MB | identical |
| macOS | 0.43 s (0.42–0.48) | 2.8× | 2 MB | identical |
| The Unarchiver | 0.44 s (0.43–0.49) | 2.9× | 6 MB | identical |
| MacPacker | 0.45 s (0.43–0.49) | 2.9× | 6 MB | identical |
| BetterZip | 0.81 s (0.80–0.89) | 5.3× | 5 MB | identical |
| Keka | 0.83 s (0.82–0.92) | 5.4× | 4 MB | identical |

## Zip: 5,000 photos

| Tool | Time | Compared with Pleat | Peak memory | Archive | Check |
| --- | ---: | ---: | ---: | ---: | --- |
| Pleat | 0.58 s (0.58–0.91) |  | 124 MB | 809.5 MB | identical |
| Keka | 0.81 s (0.79–0.93) | 1.4× | 353 MB | 810.1 MB | identical |
| BetterZip | 0.88 s (0.86–1.06) | 1.5× | 353 MB | 810.1 MB | identical |
| macOS | 10.78 s (10.77–13.13) | 18.5× | 5 MB | 811.5 MB | identical |

## Unzip: 5,000 photos

| Tool | Time | Compared with Pleat | Peak memory | Check |
| --- | ---: | ---: | ---: | --- |
| Pleat | 0.21 s (0.20–0.27) |  | 5 MB | identical |
| BetterZip | 0.50 s (0.48–0.62) | 2.3× | 5 MB | identical |
| Keka | 0.51 s (0.50–0.54) | 2.4× | 4 MB | identical |
| The Unarchiver | 0.67 s (0.64–0.71) | 3.1× | 13 MB | identical |
| MacPacker | 0.67 s (0.66–0.68) | 3.2× | 13 MB | identical |
| macOS | 1.14 s (1.12–1.33) | 5.3× | 2 MB | identical |

## Zip: Linux source, 92,000 files

| Tool | Time | Compared with Pleat | Peak memory | Archive | Check |
| --- | ---: | ---: | ---: | ---: | --- |
| Pleat | 2.27 s (2.24–2.44) |  | 201 MB | 290.6 MB | identical |
| Keka | 5.38 s (5.37–6.27) | 2.4× | 445 MB | 291.2 MB | identical |
| BetterZip | 6.61 s (6.49–7.52) | 2.9× | 451 MB | 291.2 MB | identical |
| macOS | 38.46 s (37.72–43.00) | 17.0× | 54 MB | 328.8 MB | identical |

## Unzip: Linux source, 92,000 files

| Tool | Time | Compared with Pleat | Peak memory | Check |
| --- | ---: | ---: | ---: | --- |
| Pleat | 3.17 s (2.94–3.93) |  | 147 MB | identical |
| BetterZip | 8.93 s (8.68–9.98) | 2.8× | 38 MB | identical |
| MacPacker | 9.26 s (9.21–11.25) | 2.9× | 202 MB | identical |
| Keka | 9.35 s (9.24–9.95) | 3.0× | 37 MB | identical |
| The Unarchiver | 9.63 s (9.19–10.89) | 3.0× | 203 MB | identical |
| macOS | 21.31 s (20.74–23.89) | 6.7× | 4 MB | identical |

## Unpack .tar.gz: Linux source, 92,000 files

| Tool | Time | Compared with Pleat | Peak memory | Check |
| --- | ---: | ---: | ---: | --- |
| Pleat | 2.90 s (2.74–5.35) |  | 239 MB | identical |
| BetterZip | 7.17 s (7.05–10.55) | 2.5× | 5 MB | 13 missing or changed, 0 unexpected |
| macOS | 7.46 s (7.13–10.21) | 2.6× | 4 MB | 13 missing or changed, 0 unexpected |
| Keka | 7.58 s (7.41–9.77) | 2.6× | 4 MB | 13 missing or changed, 0 unexpected |
| MacPacker | 9.44 s (9.14–13.46) | 3.3× | 50 MB | 13 missing or changed, 0 unexpected |
| The Unarchiver | 9.50 s (9.27–12.63) | 3.3× | 50 MB | 13 missing or changed, 0 unexpected |

## Double-click a .zip, from closed app to finished file: One 1 GB text file

| Tool | Time | Compared with Pleat | Check |
| --- | ---: | ---: | --- |
| Pleat | 0.52 s (0.49–0.56) |  | identical |
| Archive Utility | 1.54 s (1.50–1.73) | 3.0× | identical |
