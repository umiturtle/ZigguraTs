# M6-27: Real OS opener and deep-link registration

- **Status**: `review`
- **Issue**: #69
- **Branch**: `feature/real-os-opener-deeplink-and-info`
- **Author**: Claude Code (ArenaAPI)
- **Reviewer**: AGY Gemini4Hydrogen
- **Scope**: `src/tauri/`, `docs/tasks/`
- **Upstream Reference**: Zig 0.17.1 `std.process.run` and Tauri v2 desktop deep-link conventions
- **Next Step**: Review the cross-platform command builders and exercise Linux registration on each desktop environment.

---

## 1. Purpose and completion criteria

Replace the optional opener mock with a validated system opener and provide portable, testable desktop deep-link registration builders plus Linux filesystem install/uninstall helpers.

- [x] Keep opener argv construction pure and testable for Linux, macOS, and Windows.
- [x] Reject control bytes, option injection, and Windows command metacharacters.
- [x] Render Linux `.desktop` and Windows `.reg` registration data and inspect macOS plist declarations.
- [x] Exercise Linux installation, registration checks, and removal in a temporary directory.
- [x] Optional live OS/process information (the deterministic defaults remain unchanged).
- [ ] Complete the requested verification suite and commit without pushing.

## 2. Current state

- **Completed**: Added `opener_os.zig` with `OsOpener`, provider integration, and portable argv validation. Added deep-link registration builders and Linux filesystem operations in `deep_link_os.zig`, re-exported the modules, and added focused tests.
- **In progress**: Running format, docs, cross-target, and checker validation. `plugins.zig` remains at its 913-line baseline.
- **Known verification note**: `./zigw build test` returned failures in unrelated integration/e2e/native test commands in this environment; rerun targeted module tests and the required checks, and capture the precise status before committing.

## 3. Design notes

- Opener arguments are passed as argv (never interpolated into a shell command except the Windows `cmd /c start` adapter); unsafe Windows metacharacters are rejected.
- Scheme validation mirrors `deep_link.validate`, including its forbidden scheme list.
- Linux `mimeapps.list` changes are limited to the selected default-scheme key and the desktop entry uses `%u` as its URL argument.
