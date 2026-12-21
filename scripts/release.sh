#!/usr/bin/env bash
# Pure-Gitflow release cycle helper for ziggurats (`release/*`, `hotfix/*`, `vX.Y.Z`, back-merge).
#
#   scripts/release.sh --status
#   scripts/release.sh --verify <x.y.z>
#   scripts/release.sh --prepare <x.y.z> [--hotfix]
#   scripts/release.sh --tag <x.y.z>
#   scripts/release.sh --back-merge <x.y.z>
#   scripts/release.sh --self-test

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

is_version() {
    [[ "$1" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-((0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(\.(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*))?$ ]]
}

zon_version() {
    python3 -c '
import re, sys
m = re.search(r"^\s*\.version\s*=\s*\"([^\"]+)\"", open(sys.argv[1], encoding="utf-8").read(), re.M)
print(m.group(1) if m else "")
' "${1:-build.zig.zon}"
}

verify_version() {
    local ver=$1
    is_version "$ver" || { echo "INVALID SemVer 2.0.0 version: $ver" >&2; return 1; }
    bash "$REPO_ROOT/scripts/gitflow.sh" --check-tag "v$ver" >/dev/null || return 1
    bash "$REPO_ROOT/scripts/gitflow.sh" --check-release-version "release/$ver" >/dev/null || return 1
    printf 'OK release verify (%s)\n' "$ver"
}

cmd_status() {
    local zon_v branch latest_tag
    zon_v=$(zon_version build.zig.zon)
    branch=$(git branch --show-current 2>/dev/null || true)
    branch=${branch:-detached}
    latest_tag=$(git describe --tags --abbrev=0 --match 'v*' 2>/dev/null || echo "none")
    echo "ziggurats release status"
    echo "  branch          : $branch"
    echo "  build.zig.zon   : ${zon_v:-missing}"
    echo "  latest v* tag   : $latest_tag"
    [ "$latest_tag" != "none" ] && echo "  commits > tag   : $(git rev-list --count "${latest_tag}..HEAD" 2>/dev/null || echo '?')"
    if git rev-parse --verify origin/main >/dev/null 2>&1 && git rev-parse --verify origin/develop >/dev/null 2>&1; then
        if git merge-base --is-ancestor origin/main origin/develop; then
            echo "  main -> develop : synced (origin/main is ancestor of origin/develop)"
        else
            echo "  main -> develop : NEEDS BACK-MERGE (origin/main ahead of origin/develop)"
        fi
    fi
    if [ -n "$zon_v" ] && bash "$REPO_ROOT/scripts/gitflow.sh" --check-tag "v$zon_v" >/dev/null 2>&1; then
        echo "  manifest sync   : OK ($zon_v)"
    else
        echo "  manifest sync   : MISMATCH"
    fi
    if command -v gh >/dev/null 2>&1; then
        gh pr list --state open --limit 10 --json number,headRefName,baseRefName,title \
            --template '{{range .}}  PR #{{.number}} [{{.headRefName}} -> {{.baseRefName}}] {{.title}}{{"\n"}}{{end}}' 2>/dev/null || true
    fi
}

cmd_prepare() {
    local ver="" hotfix=0 arg
    for arg in "$@"; do
        case "$arg" in
            --hotfix) hotfix=1 ;;
            -*) echo "unknown option for --prepare: $arg" >&2; exit 2 ;;
            *) [ -z "$ver" ] || { echo "unexpected extra argument: $arg" >&2; exit 2; }; ver=$arg ;;
        esac
    done
    [ -n "$ver" ] || { echo "usage: release.sh --prepare <x.y.z> [--hotfix]" >&2; exit 2; }
    is_version "$ver" || { echo "INVALID SemVer 2.0.0 version: $ver" >&2; exit 1; }
    [ -z "$(git status --porcelain)" ] || { echo "error: working tree must be clean before --prepare" >&2; exit 1; }

    git fetch --no-tags origin develop main
    local branch base
    if [ "$hotfix" -eq 1 ]; then
        branch="hotfix/$ver"; base="origin/main"
    else
        branch="release/$ver"; base="origin/develop"
    fi
    if git show-ref --verify --quiet "refs/heads/$branch"; then
        echo "error: branch $branch already exists" >&2
        exit 1
    fi

    # Compute and validate all edits in memory from $base before creating branch or writing files.
    local staged_json
    staged_json=$(python3 -c '
import datetime, json, re, subprocess, sys

base, ver = sys.argv[1], sys.argv[2]
m = re.match(r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z.-]+))?$", ver)
assert m, f"bad semver: {ver}"
maj, min_, pat, pre = m.groups()
parts = [f".major = {maj}", f".minor = {min_}", f".patch = {pat}"]
if pre:
    parts.append(f".pre = \"{pre}\"")
sv_lit = "std.SemanticVersion{ " + ", ".join(parts) + " }"

def git_blob(path, optional=False):
    r = subprocess.run(["git", "show", f"{base}:{path}"], capture_output=True, text=True)
    if r.returncode != 0:
        if optional:
            return None
        raise SystemExit(f"error: missing {base}:{path}: {r.stderr.strip()}")
    return r.stdout

def sub_once(txt, pat, repl, label):
    new, count = re.subn(pat, repl, txt, count=1, flags=re.M)
    if count != 1:
        raise SystemExit(f"error: failed to update {label} (matches={count})")
    return new

zon = sub_once(git_blob("build.zig.zon"), r"^(\s*\.version\s*=\s*\")[^\"]+(\",)", rf"\g<1>{ver}\g<2>", "build.zig.zon .version")
root = sub_once(git_blob("src/root.zig"), r"pub const version = std\.SemanticVersion\{[^}]*\};", f"pub const version = {sv_lit};", "src/root.zig version")
root = sub_once(root, r"(try std\.testing\.expectEqual\(@as\(usize, )\d+(\), version\.major\);)", rf"\g<1>{maj}\g<2>", "src/root.zig major test")
root = sub_once(root, r"(try std\.testing\.expectEqual\(@as\(usize, )\d+(\), version\.minor\);)", rf"\g<1>{min_}\g<2>", "src/root.zig minor test")
root = sub_once(root, r"(try std\.testing\.expectEqual\(@as\(usize, )\d+(\), version\.patch\);)", rf"\g<1>{pat}\g<2>", "src/root.zig patch test")

args = sub_once(git_blob("src/cli/args.zig"), r"pub const version = std\.SemanticVersion\{[^}]*\};", f"pub const version = {sv_lit};", "src/cli/args.zig version")
args = re.sub(r"z_ts-\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?-AAAA", f"z_ts-{ver}-AAAA", args)

today = datetime.date.today().isoformat()
cl = git_blob("CHANGELOG.md", optional=True)
if cl is None:
    cl = f"# Changelog\n\n## [Unreleased]\n\n## [{ver}] - {today}\n\n"
elif not re.search(rf"^## \[v?{re.escape(ver)}\]", cl, re.M):
    if re.search(r"^## \[Unreleased\][^\n]*$", cl, re.M):
        cl = re.sub(r"^(## \[Unreleased\][^\n]*)\n*", rf"\g<1>\n\n## [{ver}] - {today}\n\n", cl, count=1, flags=re.M)
    else:
        cl = f"## [{ver}] - {today}\n\n" + cl

print(json.dumps({"build.zig.zon": zon, "src/root.zig": root, "src/cli/args.zig": args, "CHANGELOG.md": cl}))
' "$base" "$ver")

    git switch -c "$branch" "$base"
    python3 -c '
import json, sys
for path, content in json.loads(sys.stdin.read()).items():
    open(path, "w", encoding="utf-8").write(content)
' <<<"$staged_json"

    python3 scripts/checks/check-docs.py --sync
    verify_version "$ver"
    echo "OK prepared $branch (run ./zigw quick-test, review diff, commit, and open PR to main)"
}

cmd_tag() {
    local ver=${1:?usage: release.sh --tag <x.y.z>}
    is_version "$ver" || { echo "INVALID SemVer 2.0.0 version: $ver" >&2; exit 1; }
    local tag="v$ver"

    git fetch origin main --tags
    if git rev-parse --verify "refs/tags/$tag" >/dev/null 2>&1; then
        echo "error: tag $tag already exists" >&2
        exit 1
    fi
    python3 -c '
import os, subprocess, sys, tempfile
ver = sys.argv[1]
with tempfile.TemporaryDirectory() as tmp:
    for rel in ("build.zig.zon", "src/root.zig", "src/cli/args.zig", "CHANGELOG.md"):
        r = subprocess.run(["git", "show", f"origin/main:{rel}"], capture_output=True)
        if r.returncode != 0:
            raise SystemExit(f"error: missing origin/main:{rel}")
        dst = os.path.join(tmp, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        open(dst, "wb").write(r.stdout)
    rc = subprocess.call(["bash", "scripts/gitflow.sh", "--check-tag", f"v{ver}"], env=dict(os.environ, GITFLOW_REPO_ROOT=tmp))
    sys.exit(rc)
' "$ver"
    git tag -a "$tag" origin/main -m "ziggurats $ver"
    git push origin "$tag"
    echo "OK pushed annotated tag $tag at $(git rev-parse --short origin/main)"
}

cmd_back_merge() {
    local ver=${1:?usage: release.sh --back-merge <x.y.z>}
    is_version "$ver" || { echo "INVALID SemVer 2.0.0 version: $ver" >&2; exit 1; }
    git fetch --no-tags origin main develop
    if git merge-base --is-ancestor origin/main origin/develop; then
        echo "OK origin/main is already an ancestor of origin/develop"
        return 0
    fi
    command -v gh >/dev/null 2>&1 || { echo "error: gh CLI is required for --back-merge" >&2; exit 1; }
    local existing
    existing=$(gh pr list --state open --base develop --head main --json url --jq '.[0].url' 2>/dev/null || true)
    if [ -n "$existing" ]; then
        echo "OK back-merge PR already open: $existing"
        return 0
    fi
    gh pr create --base develop --head main \
        --title "chore(release): back-merge v${ver} (main -> develop)" \
        --body "Automated back-merge from \`main\` to \`develop\` after release \`v${ver}\`."
}

cmd_self_test() {
    local cur
    cur=$(zon_version build.zig.zon)
    [ -n "$cur" ] || { echo "FAIL: missing .version in build.zig.zon" >&2; return 1; }
    verify_version "$cur" >/dev/null || { echo "FAIL: current version $cur failed verification" >&2; return 1; }

    local bad=("" "0.2" "v$cur" "beta-1.0" "0.2.0.1" "01.0.0" "1.0.0-01" "1.0.0-" "1.0.0+meta")
    local b rejected=0
    for b in "${bad[@]}"; do
        if is_version "$b"; then
            echo "FAIL: invalid version accepted: '$b'" >&2
            return 1
        fi
        rejected=$((rejected + 1))
    done
    local pre_mismatch="${cur%%-*}-rc.1"
    [[ "$cur" == *-* ]] && pre_mismatch="${cur%%-*}"
    local m
    for m in "99.99.99" "$pre_mismatch"; do
        if verify_version "$m" >/dev/null 2>&1; then
            echo "FAIL: mismatched version $m should be rejected" >&2
            return 1
        fi
        rejected=$((rejected + 1))
    done
    echo "OK release self-test version=$cur rejected=$rejected"
}

case "${1:-}" in
    --status) cmd_status ;;
    --verify) shift; verify_version "${1:?usage: release.sh --verify <x.y.z>}" ;;
    --prepare) shift; cmd_prepare "$@" ;;
    --tag) shift; cmd_tag "${1:?usage: release.sh --tag <x.y.z>}" ;;
    --back-merge) shift; cmd_back_merge "${1:?usage: release.sh --back-merge <x.y.z>}" ;;
    --self-test) cmd_self_test ;;
    *) echo "usage: release.sh [--status | --verify <x.y.z> | --prepare <x.y.z> [--hotfix] | --tag <x.y.z> | --back-merge <x.y.z> | --self-test]" >&2; exit 2 ;;
esac
