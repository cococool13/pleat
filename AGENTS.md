# Pleat

Mac archiver: AppKit app in `App/`, engine in `Core/`, public benchmark in `bench/`, page in `site/`.

- Test: `cd Core && swift test`. For changes to C code or threading also run it with `--sanitize=address` and `--sanitize=thread`, each with its own `--scratch-path`.
- Build: `scripts/build.sh`. Release: `scripts/package.sh`, then attach `dist/Pleat.zip` to a GitHub release `v<version>` and update `version` and `sha256` in `homebrew-tap/Casks/pleat.rb`.
- Every number in `README.md` and on the page comes from `bench/results.json`. After changing the engine, run `bench/bench.py`, then `scripts/make-site.py`, then `cf deploy site`.
- `Core/Sources/CPleat/libdeflate` is libdeflate 1.24. Search `pl_` in `deflate_compress.c` for the two local changes.
- No settings, no third-party packages.
