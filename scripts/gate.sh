#!/usr/bin/env bash
# ziggurats local quality gate (`M6-31`, Issue #88) — must print "ALL GATES PASSED".
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

STRICT_FLAGS=()
if [[ "${1:-}" == "--strict" || "${ZTS_GATE_STRICT:-0}" == "1" ]]; then
  STRICT_FLAGS=(--strict)
fi

echo "[1/8] Documentation structure & sync ledger..."
python3 scripts/check-docs.py

echo "[2/8] File-size anti-bloat gate (<= 800 lines)..."
python3 scripts/check-file-sizes.py --self-test
python3 scripts/check-file-sizes.py

echo "[3/8] OS-boundary audit..."
python3 scripts/check-os-boundary.py --self-test
python3 scripts/check-os-boundary.py

echo "[4/8] Static hygiene & build-bloat gate..."
python3 scripts/check-static-hygiene.py --self-test
python3 scripts/check-static-hygiene.py ${STRICT_FLAGS[@]+"${STRICT_FLAGS[@]}"}

echo "[5/8] Gitflow & release script self-tests..."
bash scripts/gitflow.sh --self-test
bash scripts/release.sh --self-test

echo "[6/8] zig fmt --check..."
./zigw fmt --check src/ tests/ examples/ build.zig build.zig.zon examples/counter/build.zig.zon

echo "[7/8] Pure-Zig unit tests (./zigw quick-test)..."
./zigw quick-test

echo "[8/8] Steady-state memory, boundary-size & idle-wakeup guardrails..."
python3 tests/perf/run.py --self-test
python3 tests/perf/run.py ${STRICT_FLAGS[@]+"${STRICT_FLAGS[@]}"}

echo "ALL GATES PASSED"
