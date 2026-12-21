# Task M6-43: Pre-M7 Security (Wasm Runtime/JS & Docsite)

- **Status**: `review` <!-- todo | in_progress | review | done | blocked -->
- **Issue**: #100
- **Branch**: `feature/m6-43-wasm-docsite-security`
- **Author**: `Antigravity Execution Orchestrator + 2 Parallel Implementer Subagents (Wasm, Docsite)`
- **Reviewer**: `Antigravity Independent Security Reviewer Subagent (VERDICT: APPROVE after pre-push review & re-review)`
- **Scope**: `src/wasm/{runtime.zig,js_bootstrap.zig,host.zig,io_stub.zig}`, `src/docsite/{markdown_inline.zig,markdown_syntax.zig,markdown_blocks.zig,apidoc_pages.zig,main_render.zig,main_pages.zig,site.zig,site_search.zig,mod.zig,security_test.zig,assets/site.js}`, `docs/contributing/doc-sync{,.en}.md`, `scripts/doc-sync.json`, `internal/tasks/M6-43-wasm-docsite-security.md`
- **Upstream Reference**: `Tauri v2 ACL origin semantics & Wasm/Docsite security audit (Issue #100 + PR #137 follow-up)`
- **Next Step**: Monitor 3-OS GitHub Actions CI on the opened PR (`--base develop`), then request maintainer approval/merge (Author != Reviewer).

---

## 1. 目的と完了条件（Definition of Done）

- [x] Finding #1: Wasm ABI `ptr`/`len` 境界・wraparound 検証、>64 KiB `getRandomValues` チャンク化、`(0, eval)(code)` 廃止と構造化ディスパッチャ化
- [x] Finding #2: ハードコード `"https://zts-ssg.local"` を廃止し、実ページ `location.origin` を ACL 用に伝播（`raw_headers` 付きで `Policy.authorizeCtx` の空オリジン昇格も防止）
- [x] Finding #3 (+ PR #137 追記): `Instance.invokeRaw` / `exportApp` への再入 (`in_flight`) ガードで `last_response` と共有 `scratch_arena` の UAF を防止、再入時の `deinit` / `responseDispose` / `setOrigin` も保護
- [x] Finding #4: `docsite` Markdown リンク/画像 (`javascript:` / `data:` 等) および `site.js` ナビゲーション先のスキーム・オリジン・`file://` ホスト名/UNC 検証
- [x] Finding #5: `isSafeInlineHtml` / `isRawHtmlBlock` の危険タグ (`<iframe>`, `<video>`)・イベントハンドラ・危険属性サニタイズ、複数行タグの安全なエスケープ
- [x] Finding #6: `@"..."` クォート識別子やタイトル/パスの HTML 属性・本文・XML/JS エスケープ (`apidoc_pages.zig`, `main_render.zig`, `main_pages.zig`, `site.zig`, `site_search.zig`)
- [x] Finding #7: `convertFileSrc` パストラバーサル (`..`) 拒否、`formatPanicScript` / `reportPanic` 制御文字・UTF-8 安全化、`implNow` float->i96 境界チェック
- [x] 全ローカルゲート通過（`std.testing.allocator` リーク 0、`check-docs.py --sync && check-docs.py`、`./zigw build docs`、`./zigw build test`、`check-file-sizes.py`、`check-os-boundary.py --strict`、`bash scripts/gate.sh`、Node 動作検証）および独立プレプッシュ再レビュー `VERDICT: APPROVE`
- [ ] 3-OS GitHub Actions CI グリーン確認（PR 作成後に監視）

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - `origin/develop` から `feature/m6-43-wasm-docsite-security` を作成し、`gitflow.sh` 検証を通過。
  - 2 並列サブエージェント（Wasm / Docsite）で Issue #100 の全 7 項目および PR #137 申し送りを実装。
  - 初期検証で Zig 0.17.1 テスト構文（`"a" ** 2048` → `@splat('a')`）と `site.js` の `file://` オリジン境界を修正。
  - 初回独立レビュー（`VERDICT: REQUEST_CHANGES`）の指摘 2 件（ブロッキング）＋スコープ内ハードニング 2 件を修正:
    1. `src/wasm/runtime.zig`: `invokeRawWithOrigin` で非空 `Origin` `rpc.HeaderView` を `.withRawRequest` 経由で設定し、`tauri.acl.Policy.authorizeCtx`（`src/tauri/acl.zig:529`）の空オリジン→`"tauri://localhost"` 昇格を防止。テストも `Policy.authorizeCtx` を直接検証。
    2. `src/docsite/main_pages.zig`: `renderNotFoundBody` の `s.not_found_body` を `syntax.writeSanitizedHtmlLine` で出力し、信頼済み `<kbd>/</kbd>` の表示崩れを解消。
    3. `src/docsite/markdown_syntax.zig`: `isSafeUrl` のトリム対象を `" \t"` のみに限定し、先頭 `\x00` / `\n` を拒否。
    4. `src/docsite/assets/site.js`: `safeNavHref` で `/\` / `\/` および `file://` 下の非空 `resolved.hostname` を拒否。
  - 検証結果:
    - `bash scripts/gate.sh`: `ALL GATES PASSED`（`[1/8]`〜`[8/8]` 全通過、全変更ファイル <= 800 行、`runtime.zig` 781 行）
    - `python3 scripts/checks/check-os-boundary.py --strict`: `OK os-boundary findings=0 known=0`
    - `./zigw build docs`: `OK docsite pages=270 links=1493 ... errors=198`（`zig-out/docs/404.html` の `<kbd>/</kbd>` 出力確認済み）
    - `./zigw build test`: 通過（`wasm32-freestanding` ビルド、`zts_wasm_*` エクスポート確認、Node.js Tauri v2 Wasm E2E `OK wasm checks=72 streamed=8 once=1 listen=2`）
    - Node.js 動作検証: `site.js`（`safeNavHref`, `file://` UNC/ホスト拒否, `escapeHtml`）および `js_bootstrap.zig`（`convertFileSrc`, `checkedWasmSlice`, 150 KiB `getRandomValues`, 構造化 `dispatchHostScript`, 実 `origin` 伝播）通過
  - 独立セキュリティ再レビュー（`c3153ea4204c4c7e15ebd63a8a957038`）でゲート再実行込み `VERDICT: APPROVE`。
- **作業中・直前の状態**:
  - コミット・プッシュ・PR 作成（`--base develop`, `Closes #100`）および CI 監視フェーズ。

---

## 3. 設計判断・技術メモ・ハマりどころ

- PR #137 (`#97`) により `Instance.scratch_arena` がインスタンス共有になったため、`invokeRawWithOrigin` の先頭（`last_response` 解放および `defer scratch_arena.reset(...)` より前）で `in_flight` チェックを行う。
- `tauri.acl.Policy.authorizeCtx` は `ctx.origin.len == 0 and ctx.raw_headers.len == 0` のときに in-process 呼び出しとして `"tauri://localhost"` を仮定するため、Wasm 経路では必ず非空 `raw_headers` を付与して fail-closed に保つ。
- `src/docsite/main_landing.zig` の未エスケープ補間（レビュー時 non-blocking 指摘）は Issue #100 の排他スコープ外のため本 PR では変更せず、後続タスクとして PR 本文に申し送る。
- `src/wasm/host.zig` の `formatPanicScript` および `src/docsite/site_search.zig` / `markdown.zig` の既存テスト互換性を維持した。
