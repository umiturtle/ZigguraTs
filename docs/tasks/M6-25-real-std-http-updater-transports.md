# Task M6-25: Real PureZig `StdHttpTransport`, `StdUpdaterTransport`, and `AtomicFileInstaller`

- **Status**: `review`
- **Issue**: #67
- **Branch**: `feature/real-std-http-updater-transports`
- **PR Head**: `feature/real-std-http-updater-transports`
- **Author**: Claude Code (ArenaAPI) + AGY Gemini4Hydrogen
- **Reviewer**: AGY Gemini4Hydrogen / Claude Code (ArenaAPI)
- **Scope**: `src/tauri/http/{std_transport.zig,std_transport_test.zig,mod.zig}`, `src/tauri/updater/{std_transport.zig,fs_installer.zig,std_live_test.zig,mod.zig}`, `src/tauri/mod.zig`
- **Upstream Reference**: `@tauri-apps/plugin-http` & `@tauri-apps/plugin-updater` v2
- **Next Step**: Rebase onto `develop` (post-`v0.2.0`), confirm 3-OS CI passes green, and merge.

---

## 1. 目的と完了条件（Definition of Done）

- [x] `StdHttpTransport` (`std.http.Client` + PureZig TLS、`.redirect_behavior = .unhandled` で `HttpState` に全リダイレクト検証を委譲)
- [x] `StdUpdaterTransport` (`std.http.Client`、ストリーミング `max_bytes` 上限・非 2xx 拒否)
- [x] `AtomicFileInstaller` (一時ファイル書込・`sync`・POSIX 実行権限・バックアップ・原子リネーム・ロールバック)
- [x] ループバック `std.Io.net` 実ソケット HTTP サーバによる E2E テストと全ゲート (`quick-test`, `check-docs`, `check-file-sizes`, `check-os-boundary --strict`, `fmt`, `build docs` `api_undoc=0`, Windows/macOS クロスビルド) 通過

---

## 2. 現在の進捗チェックポイント

- **完了したこと**:
  - `StdHttpTransport` / `StdUpdaterTransport` / `AtomicFileInstaller` と実ループバック HTTP E2E テストを実装・re-export。
- **作業中・直前の状態**:
  - ローカル検証・PR・3 OS CI 検証へ移行。

---

## 3. 設計判断・技術メモ

- `std.http.Client` の `.redirect_behavior = .unhandled` を使うことで、クライアント自身によるリダイレクト追跡を禁じつつ `3xx` + `Location` を `HttpState.send()` へ返し、毎ホップで `HttpScope` / SSRF 検証を通す。
