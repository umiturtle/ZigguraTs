# Changelog

All notable changes to ziggurats will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- Real PureZig `StdHttpTransport` (`std.http.Client` + TLS with `.redirect_behavior = .unhandled` so `HttpState` validates every hop), `StdUpdaterTransport` (streaming `max_bytes` cap and non-2xx rejection), and `AtomicFileInstaller` (atomic staging, sync, POSIX mode, backup, and rollback) (M6-25, #67).
- Persistent PureZig relational SQL driver (`FileSqlDriver`) and SQL parser supporting `CREATE TABLE`, `DROP TABLE`, `INSERT`, `SELECT`, `WHERE`, `ORDER BY`, `LIMIT`/`OFFSET`, `UPDATE`, `DELETE`, `?`/`$1` bind parameters, `:memory:` isolation, and atomic disk persistence (M6-26, #68).
- Real `OsOpener` (`src/tauri/opener_os.zig`) with argv injection/metacharacter rejection, portable OS deep-link registration builders with Linux install/uninstall helpers (`src/tauri/deep_link_os.zig`), and live OS/process metadata (`src/tauri/os_info.zig`) (M6-27, #69).
- Pure-Gitflow release-cycle automation (`scripts/release.sh`), release version/tag validators in `scripts/gitflow.sh` (`--check-release-version`, `--check-tag`), `.github/release.yml` release-note categories, and automated `main -> develop` back-merge PR creation in the release workflow (M6-28, #74).

## [0.2.0] - 2026-12-04

### Added

- Adopted `Agora` `v0.2.0` shared primitives (`agora_core`) and upgraded the ziggurats toolchain to Zig `0.17.1`.
- Implemented real Tauri v2 isolation iframe sealing, `freezePrototype`, and runtime ACL capability policy enforcement.
- Added `__TAURI_CHANNEL__|fetch` binary channel queueing and raw IPC request header/body exposure.
- Added `plugin:image` resource handling and native window `set_icon` support.
- Added opt-in `plugin:http`, `plugin:updater`, `plugin:deep-link`, and `plugin:sql` plugin modules alongside Mobile Thin-Shell ADR 0021.
- Implemented native `WindowExtras` across Linux GTK3, macOS AppKit/CoreGraphics, and Windows Win32/DWM/`ITaskbarList3`, backed by `scripts/check-os-boundary.py`.
- Added Gitflow branch/PR/issue enforcement (`scripts/gitflow.sh`), optional colocated Jujutsu (`jj`) support, separated `ci-static` checks, and the 800-line file-size ratchet (`scripts/check-file-sizes.py`).

### Changed

- Reduced binary sizes via per-OS dead-code elimination and build optimizations.
- Split oversized core, docsite, webview, and menu files into focused sibling modules under 800 lines.

### Fixed

- Resolved P0 runtime safety bugs (double-free, panic, and window-targeting defects), P1 CLI/runtime UX issues, and adversarial ACL/fuzz edge cases.

## [0.1.1] - 2026-11-11

### Added

- Standalone library-consumer E2E verification (`tests/library-consumer/`) and bilingual library usage guides.
- Cross-OS native window-state synchronization (`WindowRegistry`) across GTK3, Cocoa, Win32, and `HeadlessMock`.
- Initial release archive + `zig fetch` hash distribution workflow and `scripts/gitflow.sh` branch/PR-base checks.

### Fixed

- Rename-safe Check Run summary publishing so CI diagnostics survive repository renames without failing builds.

[Unreleased]: https://github.com/umiturtle/ZigguraTs/compare/v0.2.0...develop
[0.2.0]: https://github.com/umiturtle/ZigguraTs/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/umiturtle/ZigguraTs/releases/tag/v0.1.1
