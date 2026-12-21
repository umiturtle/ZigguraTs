# Task M6-31: Pre-M7 Guardrails (Part 1): Static hygiene gate, steady-state memory growth & idle-wakeup checks, and repository LICENSE

- **Status**: `review`
- **Issue**: #88
- **Branch**: `feature/m6-31-static-hygiene-perf-guardrails`
- **Author**: Builder #7 (Antigravity Execution Agent)
- **Reviewer**: M6-31 Cross-Reviewer
- **Scope**: `LICENSE`, `README.md`, `README.en.md`, `scripts/checks/check-static-hygiene.py`, `scripts/baselines/static-hygiene.json`, `scripts/gate.sh`, `tests/perf/`, `.github/workflows/ci.yml`, `scripts/doc-sync.json`, `internal/tasks/M6-31-pre-m7-static-and-perf-guardrails.md`
- **Upstream Reference**: `Agora/scripts/gate.sh`, `Agora/src/core/test_harness.zig` (`ZeroAllocGuard`), `ZigguraTs/scripts/checks/check-file-sizes.py`, `ZigguraTs/scripts/checks/check-os-boundary.py`
- **Next Step**: Independent Cross-Review (`Author != Reviewer`), commit/push, open PR targeting `develop` with `Closes #88`.

---

## 1. 目的と完了条件（Definition of Done）

- [x] ルート直下に MIT [`LICENSE`](../../LICENSE) を追加し、[`README.md`](../../README.md) / [`README.en.md`](../../README.en.md) からリンクする
- [x] [`scripts/checks/check-static-hygiene.py`](../../scripts/checks/check-static-hygiene.py)（`--self-test` / `--ratchet` / `--strict` / `--check-artifacts` 対応、`<= 800` 行）と [`scripts/baselines/static-hygiene.json`](../../scripts/baselines/static-hygiene.json) を実装し、新規違反を禁止しつつ `#90`〜`#98` の進捗に合わせて 0 へラチェット可能にする
- [x] [`tests/perf/`](../../tests/perf/run.py) に定常メモリ増加・境界サイズ・アイドル起床検査を追加する（`develop` 上の未修正箇所は [`scripts/baselines/perf.json`](../../scripts/baselines/perf.json) ベースライン報告＋`--ratchet` / `--strict` / `ZTS_PERF_STRICT=1` ゲート付きで CI グリーンを維持）
- [x] [`scripts/gate.sh`](../../scripts/gate.sh)（`<= 120` 行）と [`.github/workflows/ci.yml`](../../.github/workflows/ci.yml) に新ゲートを接続する
- [x] `python3 scripts/checks/check-docs.py --sync`、`python3 scripts/checks/check-docs.py`、`python3 scripts/checks/check-file-sizes.py`、`python3 scripts/checks/check-os-boundary.py --strict`、`bash scripts/gate.sh`、`./zigw fmt --check` の全パスを確認

---

## 2. 現在の進捗チェックポイント（Context Reset 復元用）

- **完了したこと**:
  - ルート [`LICENSE`](../../LICENSE)（MIT）を追加し、[`README.md`](../../README.md) / [`README.en.md`](../../README.en.md) にリンク、[`scripts/doc-sync.json`](../../scripts/doc-sync.json) を `--sync` で同期
  - [`scripts/checks/check-static-hygiene.py`](../../scripts/checks/check-static-hygiene.py)（675 行）と [`scripts/baselines/static-hygiene.json`](../../scripts/baselines/static-hygiene.json)（73 エントリ / 80 件の既知違反）を実装・自己テスト通過
  - [`tests/perf/`](../../tests/perf/run.py)（`root.zig`, `perf_alloc.zig`, `steady_state.zig`, `boundary_and_idle.zig`, `fake_zig_server.zig`, `check_server_probe.zig`, `run.py`, `perf-baseline.json`）を実装し、`agora_core.ZeroAllocGuard`＋`TrackingAllocator` による定常メモリ増加 7 検査・境界サイズ 4 検査・3-OS＋Mock アイドル起床 4 検査（計 15 検査: 4 PASS / 11 既知負債ベースライン）を確立
  - [`scripts/gate.sh`](../../scripts/gate.sh) と [`.github/workflows/ci.yml`](../../.github/workflows/ci.yml)（`ci-static`）へ接続し全ローカルゲートを通過
- **作業中・直前の状態**:
  - 独立クロスレビュー待ち（`Status: review`）

---

## 3. 設計判断・技術メモ・ハマりどころ

- `build.zig` は `#97`（M6-40）と競合しないよう一切変更しない。[`tests/perf/run.py`](../../tests/perf/run.py) が `./zigw` と同じ `agora_core` 解決ロジックを用いて直接 `zig test -OReleaseSafe` を実行する。
- `boundary-check-server-128k` は未修正の `src/cli/check_server.zig`（64 KiB 固定 `in_buf`）で `std.Io.Reader.rebase` のアサーションパニック（`SIGABRT`）を起こすため、[`tests/perf/check_server_probe.zig`](../../tests/perf/check_server_probe.zig) を子プロセスとして起動し、他テストを巻き込まずに確実に検出・報告する。
- `boundary-file-sql-1000-row-update` は未修正の $O(N^3)$ 主キー一意性検査により `-OReleaseSafe` でも ~220 ms かかるため、予算を `25 ms`（修正後 $O(N)$ 実測 ~1–2 ms に対し 10 倍以上の余裕）に設定し、ランナー性能差によるフレークを防ぎつつ `#94` の進捗を確実に検知する。
- `scripts/checks/check-docs.py` の規約 10（`README*.md` で `zigw` 禁止）・規約 13（`--sync` 同期台帳）・規約 14（小文字 `ziggurats`）・規約 18（`.github/workflows/ci.yml` の Check Run publisher 数 = 5）をすべて遵守している。
