# Task M6-13: Binary size and per-OS dead-code elimination

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Branch**: `feature/binary-size-and-os-dce`
- **PR Head**: `feature/binary-size-and-os-dce`
- **Issue**: [#41](https://github.com/umiturtle/ZigguraTs/issues/41)
- **Author**: Claude Code (ArenaAPI)
- **Reviewer**: AGY
- **Scope**: Root and Counter build graphs, generated CLI template, and WebView backend selection.
- **Next Step**: Review the size measurements and confirm native runtime behavior on the three CI platforms.

## Changes

- ReleaseSmall strips debug symbols and disables unwind tables in the relevant build modules; the root and CLI template also strip ReleaseFast builds without disabling their unwind tables.
- The target OS selects the native WebView backend at compile time. Native ReleaseSmall/ReleaseFast Zig builds omit `HeadlessMock` and its PNG encoder by default; `-Dheadless-mock=true` restores them. Builds without a native backend keep the mock by default. The C ABI and test artifacts retain the mock independently.
- Native screenshots use the shared, non-allocating PNG header reader without depending on the mock encoder. The C entry points are forced into the C ABI library, not the ordinary Zig module.
- Counter builds the frontend scanner for the host, but compiles the generated manifest for the consumer's target and optimization mode. Its test step uses a private mock-enabled executable; to use `--selftest` on a native release build of the installed `counter`, build it with `-Dheadless-mock=true`.

## ReleaseSmall binary sizes

Baseline: clean checkout contents at `7555c49` (exported with `git archive` so the worktree stayed intact). Both revisions used Zig 0.17.0 and `-Doptimize=small` with the default backend options. Sizes are installed file sizes in bytes, excluding system WebView libraries.

| Target | Artifact | Before (bytes) | After (bytes) | Change |
|---|---|---:|---:|---:|
| native Linux | `zig-out/bin/zts` | 422,920 | 390,744 | -32,176 (-7.6%) |
| native Linux | `zig-out/bin/zts_c_embed` | 194,368 | 174,704 | -19,664 (-10.1%) |
| native Linux | Counter `counter` | 653,632 | 581,648 | -71,984 (-11.0%) |
| native Linux | Counter `counter-live` | 569,328 | 534,944 | -34,384 (-6.0%) |
| x86_64-windows-gnu | `zig-out/bin/zts.exe` | 726,528 | 727,040 | +512 (+0.1%) |

Linux measurements use `./zigw build -Doptimize=small` and Counter `../../zigw build desktop live -Doptimize=small` from `examples/counter/`. The Windows CLI and smoke executable were built with `./zigw build -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSmall --summary all`: `zts.exe` is 727,040 bytes and `zts_webview2_smoke.exe` is 504,832 bytes. There is no installed `zts.dll`. Windows retains unwind tables in ReleaseSmall because MinGW CRT compilation requires active SEH frames. The Windows executables were cross-built, not run. Only Counter desktop and live steps are measured: its full install also runs the SSG exporter.

The generated frontend differs by 57 raw bytes (14 gzip bytes) from longer esbuild source-path comments between the archived baseline and worktree builds; the table reports the installed sizes as built.

## Local verification

- `./zigw quick-test`, `python3 scripts/check-docs.py` (including `--sync`), `python3 scripts/check-os-boundary.py`, `bash scripts/gitflow.sh --self-test`, and `./zigw fmt --check src/ tests/ examples/ build.zig build.zig.zon` passed.
- `./zigw build docs --summary all`: 3/3 steps passed, `api_undoc=0`.
- `./zigw build -Dtarget=x86_64-windows-gnu --summary all`: 12/12 steps passed. The Windows executables were cross-built, not run.
- Counter ReleaseSmall `build test`: 16/16 steps and 13/13 tests passed, including the mock desktop self-test and the Live Preview and WASM probes.
- Counter `build test -Doptimize=ReleaseFast` was attempted twice (including `-j1`) but Zig 0.17.0's compiler subprocesses terminated with SIGSEGV while compiling test artifacts. The SSG export/probes succeeded; this optimization-mode test verification remains blocked by the compiler crash.
