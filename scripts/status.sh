#!/usr/bin/env bash
set -euo pipefail

# scripts/status.sh — Context Recovery & Multi-Agent Coordination Radar
# Run this FIRST on every new chat, after any context reset, and before claiming a task.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

CUR_BRANCH="$(git branch --show-current 2>/dev/null || echo 'detached')"

# Auto-heal Arena cold-restore drift: after ~3h idle, container re-clones `.git` at initial base commit
# while overlaying latest workspace files. If `HEAD` is strictly behind `origin/$CUR_BRANCH`, sync index & HEAD safely.
git fetch --prune --quiet origin 2>/dev/null || true
if [[ "$CUR_BRANCH" != "detached" ]] && git rev-parse --verify "origin/${CUR_BRANCH}" >/dev/null 2>&1; then
  LOCAL_HEAD="$(git rev-parse HEAD)"
  REMOTE_HEAD="$(git rev-parse "origin/${CUR_BRANCH}")"
  if [[ "$LOCAL_HEAD" != "$REMOTE_HEAD" ]] && git merge-base --is-ancestor "$LOCAL_HEAD" "$REMOTE_HEAD" 2>/dev/null; then
    echo "[auto-sync] Container cold-restore detected (${LOCAL_HEAD:0:7} -> ${REMOTE_HEAD:0:7}); syncing git HEAD to origin/${CUR_BRANCH}..."
    git reset --mixed "origin/${CUR_BRANCH}" >/dev/null
  fi
fi

echo "=================================================================="
echo " ziggurats Agent Status & Parallel Coordination Radar"
echo "=================================================================="
echo "Current branch : ${CUR_BRANCH}"
echo "HEAD commit    : $(git log -1 --oneline 2>/dev/null || echo 'none')"
if [[ -x scripts/gitflow.sh ]]; then
  PR_BASE_HINT="$(bash scripts/gitflow.sh 2>/dev/null | sed -n 's/^PR base: //p' || true)"
  if [[ -n "$PR_BASE_HINT" ]]; then
    echo "PR base (gitflow): ${PR_BASE_HINT}"
  fi
fi
echo ""

echo "--- [1] Working Tree & Recent Branch Commits ---"
git status -s || true
git log -n 5 --oneline 2>/dev/null || true
echo ""

echo "--- [2] Active Task File(s) Modified on This Branch ---"
BASE_REF="origin/develop"
git rev-parse --verify "$BASE_REF" >/dev/null 2>&1 || BASE_REF="origin/main"
git rev-parse --verify "$BASE_REF" >/dev/null 2>&1 || BASE_REF="main"
TOUCHED_TASKS="$( (git diff --name-only "${BASE_REF}...HEAD" -- 'internal/tasks/*.md' 2>/dev/null; git status -s -- 'internal/tasks/*.md' 2>/dev/null | awk '{print $2}') | sort -u | grep -v 'TEMPLATE.md' || true )"
if [[ -n "$TOUCHED_TASKS" ]]; then
  for tf in $TOUCHED_TASKS; do
    if [[ -f "$tf" ]]; then
      echo ">>> ${tf}"
      sed -n '1,35p' "$tf" | sed 's/^/    /'
    fi
  done
else
  echo "  (No task shard modified on this branch yet)"
fi
echo ""

echo "--- [3] All Task Shards in Local Workspace (internal/tasks/) ---"
python3 - << 'EOF'
import glob, os, re

files = sorted(glob.glob("internal/tasks/*.md"))
rows = []
for f in files:
    base = os.path.basename(f)
    if base == "TEMPLATE.md":
        continue
    txt = open(f, encoding="utf-8").read()
    st = re.search(r"^- \*\*Status\*\*:\s*(.+)$", txt, re.M)
    br = re.search(r"^- \*\*Branch\*\*:\s*(.+)$", txt, re.M)
    ow = re.search(r"^- \*\*Scope\*\*:\s*(.+)$", txt, re.M)
    rows.append((
        base[:-3],
        st.group(1).strip() if st else "unknown",
        br.group(1).strip() if br else "-",
        ow.group(1).strip() if ow else "-",
    ))
if not rows:
    print("  (No active task shards)")
else:
    for tid, st, br, sc in rows:
        print(f"  [{st:<12}] {tid:<28} branch={br}  scope={sc}")
# `done` shards are archived so they never clutter the live table; one line keeps them discoverable.
archived = len(glob.glob("internal/tasks/archive/*.md"))
print(f"  (+ {archived} done shard(s) archived in internal/tasks/archive/)")
EOF
echo ""

echo "--- [4] Parallel Agents Radar (Remote Branches & Open PRs) ---"
git fetch --prune --quiet origin 2>/dev/null || echo "  (offline: showing cached remote refs)"
for ref in $(git for-each-ref --format='%(refname:short)' refs/remotes/origin/ | grep -vE '^origin$|origin/(HEAD|main|develop|ci-cache)' || true); do
  bname="${ref#origin/}"
  last_msg="$(git log -1 --format='%h %cr: %s' "$ref" 2>/dev/null || true)"
  b_tasks="$(git diff --name-only "${BASE_REF}...${ref}" -- 'internal/tasks/*.md' 'src/' 2>/dev/null | tr '\n' ' ' || true)"
  marker=" "
  [[ "$bname" == "$CUR_BRANCH" ]] && marker="*"
  echo " ${marker} branch: ${bname} (${last_msg})"
  [[ -n "$b_tasks" ]] && echo "     touched: ${b_tasks}"
done

if command -v gh >/dev/null 2>&1; then
  echo "  Open PRs:"
  gh pr list --state open --limit 15 --json number,title,headRefName,baseRefName,updatedAt \
    --template '{{range .}}    #{{.number}} [{{.headRefName}} → {{.baseRefName}}] {{.title}} ({{timeago .updatedAt}}){{"\n"}}{{end}}' 2>/dev/null || echo "    (none or unavailable)"
fi
echo ""

echo "--- [5] Local Container Toolchains & Cache Health ---"
ZIG_ST="$(zig version 2>/dev/null || echo 'MISSING (auto-installed on ./zigw)')"
CACHE_ST="COLD"
if [[ -d "${HOME}/.cache/zig/o" ]]; then
  CACHE_ST="WARM ($(du -sh "${HOME}/.cache/zig" 2>/dev/null | awk '{print $1}'))"
fi
RUST_ST="$(rustc --version 2>/dev/null || echo 'MISSING (run: bash scripts/setup-toolchains.sh --rust)')"
GTK_ST="MISSING (run: bash scripts/setup-toolchains.sh --sysroot)"
if pkg-config --exists gtk+-3.0 webkit2gtk-4.1 2>/dev/null; then
  GTK_ST="READY (gtk $(pkg-config --modversion gtk+-3.0), webkit2gtk $(pkg-config --modversion webkit2gtk-4.1))"
fi
SUBMOD_ST="MISSING (run: bash scripts/setup-toolchains.sh --submodules)"
if [[ -f "vendor/tauri/Cargo.toml" && -f "vendor/wry/Cargo.toml" && -f "vendor/tao/Cargo.toml" ]]; then
  SUBMOD_ST="READY (tauri, wry, tao)"
fi
JJ_ST="MISSING (optional; see docs/contributing/jujutsu.md)"
if command -v jj >/dev/null 2>&1; then
  JJ_ST="READY ($(jj --version 2>/dev/null | awk '{print $2}'))"
  if [[ -d .jj ]]; then
    JJ_ST="${JJ_ST}, colocated"
  fi
fi

echo "  zig          : ${ZIG_ST}"
echo "  ~/.cache/zig : ${CACHE_ST}"
echo "  rust         : ${RUST_ST}"
echo "  linux-sysroot: ${GTK_ST}"
echo "  vendor/      : ${SUBMOD_ST}"
echo "  jujutsu      : ${JJ_ST}"
echo "=================================================================="
