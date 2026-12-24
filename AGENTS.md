# Pleat

Mac archiver: AppKit app in `App/`, engine in `Core/`, public benchmark in `bench/`, page in `site/`.

- Test: `cd Core && swift test`. For changes to C code or threading also run it with `--sanitize=address` and `--sanitize=thread`, each with its own `--scratch-path`.
- Build: `scripts/build.sh`. Release: `scripts/package.sh`, then attach `dist/Pleat.zip` to a GitHub release `v<version>` and update `version` and `sha256` in `homebrew-tap/Casks/pleat.rb`.
- Every number in `README.md` and on the page comes from `bench/results.json`. After changing the engine, run `bench/bench.py`, then `scripts/make-site.py`, then `cf deploy site`.
- `Core/Sources/CPleat/libdeflate` is libdeflate 1.24. Only the decoder and the Huffman code (`huffman.h`) are left of it, trimmed to use little memory. The compressor is ours, in `pdeflate.c`.
- `Core` must not link Foundation or allocate per file: Pleat has to use the least memory in every benchmark row. macOS's `ditto` needs 2.2 MB for a 1 GB file, and an empty Swift program 1.4.
- No settings, no third-party packages.
