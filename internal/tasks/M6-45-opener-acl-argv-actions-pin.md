# Task M6-45: Security — Enforce ACL scopes and safe OS argv in plugin:opener, pin GitHub Actions to commit SHAs

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #105
- **Branch**: `feature/m6-45-opener-acl-argv-actions-pin`
- **Author**: Antigravity (Opener ACL/Argv Worker + Actions SHA Pinning Worker)
- **Reviewer**: Antigravity Independent Reviewer Subagent (`zts-reviewer`)
- **Scope**: `src/tauri/opener_os.zig`, `src/tauri/plugins.zig`, `.github/workflows/ci.yml`, `.github/workflows/pages.yml`, `.github/workflows/release.yml`, `internal/tasks/M6-45-opener-acl-argv-actions-pin.md`
- **Upstream Reference**: `vendor/tauri-plugins-workspace/plugins/opener/`
- **Next Step**: Complete independent `zts-reviewer` cross-review (`VERDICT: PASS`), record sign-off, push branch, open PR `--base develop` (`Closes #105`), and confirm 3-OS GitHub Actions CI green.

---

## 1. 目的と完了条件（Definition of Done）

- [x] **`plugin:opener` ACL 強制と入力検証 (`src/tauri/plugins.zig`)**: `open_url` で制御文字・空本体拒否 + `acl.scopeAllowsUrl(ctx, args.url)` 強制（拒否時は `error.OutOfScope`）、`open_path` で制御文字・`-` 始まり・UNC パス・URI スキーム・Windows `/` 始まり・正規化後 `..` クライム拒否 + `path.normalizeWithStyle` 正規化後 `acl.scopeAllowsPath(ctx, normalized)` 強制を実装（`plugins.zig`: `903 <= 906` 行）。
- [x] **`OsOpener` OS コマンド引数・UNC/リパース対策 (`src/tauri/opener_os.zig`)**: `isUncPath` / `hasUriScheme` / `hasControlChar` を公開し、`buildCommand` で Windows の `/` 先頭無条件拒否（`/D:C:\Windows` 等を完全遮断）、POSIX の `-` 先頭無条件拒否、Linux `xdg-open` の `--` 削除（常に 2 引数）を実装し、`buildCommand` および RPC エンドツーエンドのセキュリティテストを追加（`490 <= 800` 行）。
- [x] **GitHub Actions コミット SHA ピン留め (`.github/workflows/{ci,pages,release}.yml`)**: すべての外部 `uses:`（計 45 箇所: `ci.yml` 29、`pages.yml` 6、`release.yml` 10）を 40 桁コミット SHA + `# vN` コメントへ固定。
- [x] `AGORA_ROOT=/home/antigravity/umiturtle/Agora bash scripts/gate.sh` (`ALL GATES PASSED`), `python3 scripts/check-os-boundary.py --strict`, および Windows/macOS cross-target `--test-no-exec` 通過確認済み。
- [ ] 独立クロスレビュー (`zts-reviewer`, `Author != Reviewer`) で `VERDICT: PASS` を取得し、3-OS GitHub Actions CI が通過すること。

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - `src/tauri/opener_os.zig` (490行): `isUncPath`・`hasUriScheme`・`hasControlChar` 追加、`buildCommand` で制御文字・UNC（`\\host\share`, `//host/share`, `\/host\share`, `/\host\share`, `\\?\...`, `\\.\...`）・Windows `/` 始まりスイッチ（`/D:C:\Windows` 等）＆コマンドメタ文字・POSIX `-` 始まりを無条件拒否し、`xdg-open` の `--` 分岐を廃止して常に 2 引数化。`buildCommand` と `OpenerCommands`（`open_url` / `open_path` ACL 拒否・正規化越境拒否・スキーム密輸・制御文字）のエンドツーエンド単体テスト追加。
  - `src/tauri/plugins.zig` (903行、ベースライン 906 行以下): `PluginError` に `OutOfScope` 追加、`OpenerCommands.open_url` に空本体・制御文字拒否 + `acl.scopeAllowsUrl` 強制、`OpenerCommands.open_path` に空/制御文字/先頭 `-`/UNC/URI スキーム/Windows 先頭 `/` 拒否 + `path.normalizeWithStyle` 正規化 + 正規化後 `..` / 先頭 `-` 拒否 + `acl.scopeAllowsPath` 強制を実装。
  - `.github/workflows/ci.yml` (29件), `.github/workflows/pages.yml` (6件), `.github/workflows/release.yml` (10件) の全 45 `uses:` を 40 桁 SHA + `# vN` へピン留め（`YAML.safe_load_file` および全行正規表現検証パス）。
  - `AGORA_ROOT=/home/antigravity/umiturtle/Agora bash scripts/gate.sh` (`ALL GATES PASSED`, `zts_tauri` 198/198 pass, 0 leaks)、`python3 scripts/check-os-boundary.py --strict` (`OK os-boundary findings=0 known=0`)、Windows/macOS `--test-no-exec` 通過。
- **作業中・直前の状態**:
  - 6 ファイルをコミットし、独立クロスレビュー (`zts-reviewer`) へ提出する直前。
