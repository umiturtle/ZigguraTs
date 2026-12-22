# Task M6-18: Mechanical anti-bloat gate, task archive, and split of the RPC codec and window core

- **Status**: `done`
- **Issue**: `#47`
- **Branch**: `feature/anti-bloat-ratchet-and-split-core`
- **PR Head**: `feature/anti-bloat-ratchet-and-split-core`
- **Author**: Claude Code (ArenaAPI)
- **Reviewer**: AGY Gemini4Hydrogen
- **Scope**: `src/rpc/codec*.zig`, `src/tauri/window*.zig`, `scripts/checks/check-file-sizes.py`, `scripts/baselines/file-size.json`, `scripts/status.sh`, `scripts/checks/check-docs.py`, `.github/workflows/ci.yml`, `AGENTS.md`, `docs/tasks/archive/`
- **Upstream Reference**: none (repository hygiene)
- **Next Step**: Review the PR; after merge, every PR that shrinks a legacy file should run `python3 scripts/checks/check-file-sizes.py --ratchet`.

## 1. Definition of Done

- [x] Every `done` task shard moved to `docs/tasks/archive/` (37 shards); relative links inside and pointing at them fixed.
- [x] `scripts/status.sh` `[3]` lists only active shards and prints one `(+ N done shard(s) archived …)` line.
- [x] `scripts/checks/check-docs.py` still link-checks `docs/tasks/archive/*.md` (recursive `docs/**/*.md`) and now requires archived shards to be `done` and active shards to not be `done`.
- [x] `src/rpc/codec.zig` (2,037 lines) split into a 99-line facade + `codec_{options,check,encode,decode,decode_object,free}.zig` + `codec_{boundary,regression}_test.zig`.
- [x] `src/tauri/window.zig` (1,917 lines) split into a 249-line facade + `window_{types,options,registry,support}.zig` + `window_commands_{query,lifecycle,extras,test}.zig`.
- [x] Public API identical (23 / 30 `pub` decls re-exported with `///` docs); test counts identical (16 / 7); all wired via `test { _ = …; }`.
- [x] `scripts/checks/check-file-sizes.py` (+ `--ratchet`, `--self-test`) and `scripts/baselines/file-size.json` (23 legacy files), wired into `ci-static`; rule documented in `AGENTS.md` §2.3-5.

## 2. Checkpoint

- **Done**: everything above; all mandatory verifications pass locally.
- **In progress**: nothing.

## 3. Decisions & Notes

- The gate scans `.zig` / `.m` / `.py` / `.sh` under `src/` and `scripts/` plus root `build.zig` and counts lines like `wc -l`.
- A legacy file that shrinks only prints a notice (it does not fail), so parallel PRs that shrink the same file do not race on the baseline JSON. `--ratchet` only lowers counts and removes entries (gone or <= 800 lines); it never raises a count or adds a file.
- `src/rpc/codec.zig` and `src/tauri/window.zig` are hard-coded as `SPLIT_CORE`: they fail the gate if they are ever put back in the baseline.
- CI runs `--self-test` and the real check as two lines rather than `a && b`: inside the `{ …; } | tee` group, `bash -e` ignores a failing left side of `&&`.
- Rule 17 in `check-docs.py` now reads `NativeStateKind` from `window_types.zig` and the setter plumbing from `window_support.zig` / `window_registry.zig`.
