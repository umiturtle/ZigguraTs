#!/usr/bin/env bash
# Validate gitflow branch names and PR bases, and configure the `git flow` tool.
#
# The repository owner owns the long-lived branches (`main`, `develop`, `feature/*`,
# `release/*`, `hotfix/*`). Arena agents work on a single `arena/*` ref per session; this script
# never creates, switches or pushes a branch, so CI can enforce the model without any agent
# needing write access to another ref.
#
#   scripts/gitflow.sh                              # classify the current branch
#   scripts/gitflow.sh --check NAME                 # validate one branch name (exit 1 when invalid)
#   scripts/gitflow.sh --check-pr-base BASE HEAD    # validate a PR's base (CI runs this)
#   scripts/gitflow.sh --check-pr-issue HEAD [BODY] # validate PR body links a tracked issue (CI runs this)
#   scripts/gitflow.sh --check-release-version HEAD # validate release/*/hotfix/* version consistency
#   scripts/gitflow.sh --check-tag TAG              # validate vX.Y.Z tag & manifest/CHANGELOG consistency
#   scripts/gitflow.sh --self-test                  # run naming, base, issue, and version tables (CI runs this)
#   scripts/gitflow.sh --init                       # write gitflow.* keys for the `git flow` tool

set -euo pipefail

REPO_ROOT="${GITFLOW_REPO_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

is_slug() { [[ "$1" =~ ^[a-z0-9][a-z0-9._-]*$ ]]; }
is_version() { [[ "$1" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-((0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)(\.(0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*))?$ ]]; }

# Prints "<kind>|<pr-base>|<description>". The base is a recommendation, not an action.
classify() {
    local name=$1
    case "$name" in
        main)
            echo "trunk|main|the released branch; tags vX.Y.Z are cut here" ;;
        develop)
            echo "trunk|develop|integration branch for the next release" ;;
        feature/*)
            local slug=${name#feature/}
            is_slug "$slug" || return 1
            echo "feature|develop|one unit of work; merge into develop" ;;
        release/*)
            local v=${name#release/}
            is_version "$v" || return 1
            echo "release|main|version freeze; tag v$v on main, then back-merge to develop" ;;
        hotfix/*)
            local v=${name#hotfix/}
            is_version "$v" || return 1
            echo "hotfix|main|urgent fix; tag v$v on main, then back-merge to develop" ;;
        arena/*)
            local slug=${name#arena/}
            is_slug "$slug" || return 1
            echo "agent|develop|Arena session ref; branch feature/<slug>, push it, and open the PR against develop" ;;
        *)
            return 1 ;;
    esac
}

# The intake table: which head branches may open a PR against a given base. This is the rule the
# `gitflow-pr-base` CI job applies to every pull request.
pr_base_ok() {
    local base=$1 head=$2
    classify "$base" >/dev/null 2>&1 || return 1
    classify "$head" >/dev/null 2>&1 || return 1
    case "$base" in
        main)
            [[ "$head" == release/* || "$head" == hotfix/* ]] ;;
        develop)
            # `main` is the back-merge after a release; the rest is next-release work.
            [[ "$head" == main || "$head" == feature/* || "$head" == arena/* || "$head" == release/* || "$head" == hotfix/* ]] ;;
        *)
            # Stacked work: an owner branch or an agent ref may receive another non-trunk branch.
            [[ "$head" != main && "$head" != develop ]] ;;
    esac
}

print_pr_base() {
    local base=$1 head=$2
    if pr_base_ok "$base" "$head"; then
        printf 'OK PR base %s <- %s\n' "$base" "$head"
    else
        echo "INVALID PR base: $base <- $head" >&2
        echo "expected: main <- release/*|hotfix/*; develop <- main|feature/*|arena/*|release/*|hotfix/*;" >&2
        echo "          any other gitflow base <- a non-trunk branch (stacked work)" >&2
        return 1
    fi
}

pr_issue_ok() {
    local head=$1
    local body=${2:-${PR_BODY:-}}
    case "$head" in
        release/*|main|develop)
            return 0 ;;
    esac
    local lower
    local re='(^|[^a-z0-9_])(closes|fixes|resolves|refs)[[:space:]]+#[1-9][0-9]*'
    lower=$(printf '%s' "$body" | tr '[:upper:]' '[:lower:]')
    [[ "$lower" =~ $re ]]
}

print_pr_issue() {
    local head=$1
    local body=${2:-${PR_BODY:-}}
    case "$head" in
        release/*|main|develop)
            printf 'OK PR issue link (exempt: %s)\n' "$head"
            return 0 ;;
    esac
    if pr_issue_ok "$head" "$body"; then
        printf 'OK PR issue link (%s)\n' "$head"
    else
        echo "MISSING PR issue link for $head: body must include 'Closes #<issue>', 'Fixes #<issue>', 'Resolves #<issue>', or 'Refs #<issue>'" >&2
        return 1
    fi
}

check_version_files() {
    local expected_ver=$1
    local require_changelog=${2:-0}
    python3 -c '
import os, re, sys

root, expected, req_cl = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
semver_re = re.compile(
    r"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
    r"(?:-((?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
    r"(?:\.(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*))*))?$"
)
m_sv = semver_re.match(expected)
if not m_sv:
    print(f"INVALID SemVer 2.0.0 version: {expected}", file=sys.stderr)
    sys.exit(1)
exp_core = tuple(int(m_sv.group(i)) for i in (1, 2, 3))
exp_pre = m_sv.group(4)
errors = []

zon_path = os.path.join(root, "build.zig.zon")
zon_text = open(zon_path, encoding="utf-8").read()
m_zon = re.search(r"^\s*\.version\s*=\s*\"([^\"]+)\"", zon_text, re.M)
if not m_zon:
    errors.append("build.zig.zon: missing .version")
elif m_zon.group(1) != expected:
    errors.append(f"build.zig.zon .version={m_zon.group(1)!r} != {expected!r}")

sv_decl_re = re.compile(r"pub\s+const\s+version\s*=\s*std\.SemanticVersion\s*\{([^}]*)\}")
for rel in ("src/root.zig", "src/cli/args.zig"):
    text = open(os.path.join(root, rel), encoding="utf-8").read()
    m_decl = sv_decl_re.search(text)
    if not m_decl:
        errors.append(f"{rel}: missing pub const version = std.SemanticVersion{{ ... }}")
        continue
    body = m_decl.group(1)
    m_maj = re.search(r"\.major\s*=\s*(\d+)", body)
    m_min = re.search(r"\.minor\s*=\s*(\d+)", body)
    m_pat = re.search(r"\.patch\s*=\s*(\d+)", body)
    if not (m_maj and m_min and m_pat):
        errors.append(f"{rel}: missing .major/.minor/.patch in version")
        continue
    got_core = (int(m_maj.group(1)), int(m_min.group(1)), int(m_pat.group(1)))
    m_pre_str = re.search(r"\.pre\s*=\s*\"([^\"]*)\"", body)
    m_pre_null = re.search(r"\.pre\s*=\s*null\b", body)
    m_pre_any = re.search(r"\.pre\s*=", body)
    if m_pre_str:
        got_pre = m_pre_str.group(1)
    elif m_pre_null or not m_pre_any:
        got_pre = None
    else:
        errors.append(f"{rel}: unsupported non-literal .pre in version")
        continue
    if got_core != exp_core or got_pre != exp_pre:
        got_str = f"{got_core[0]}.{got_core[1]}.{got_core[2]}" + (f"-{got_pre}" if got_pre else "")
        errors.append(f"{rel} version={got_str!r} != {expected!r}")

cl_path = os.path.join(root, "CHANGELOG.md")
if os.path.isfile(cl_path):
    cl_text = open(cl_path, encoding="utf-8").read()
    if not re.search(rf"^## \[v?{re.escape(expected)}\]", cl_text, re.M):
        errors.append(f"CHANGELOG.md: missing heading \"## [{expected}]\"")
elif req_cl:
    errors.append("CHANGELOG.md: missing")

if errors:
    for err in errors:
        print(f"VERSION MISMATCH: {err}", file=sys.stderr)
    sys.exit(1)
' "$REPO_ROOT" "$expected_ver" "$require_changelog"
}

check_release_version() {
    local head=$1
    case "$head" in
        release/*|hotfix/*)
            local v=${head#*/}
            if ! is_version "$v"; then
                echo "INVALID release/hotfix branch version: $head" >&2
                return 1
            fi
            check_version_files "$v" 0 || return 1
            printf 'OK release version check (%s == %s)\n' "$head" "$v" ;;
        *)
            printf 'OK release version check (exempt: %s)\n' "$head" ;;
    esac
}

check_tag() {
    local tag=$1
    if [[ "$tag" != v* ]]; then
        echo "INVALID release tag (expected vX.Y.Z...): $tag" >&2
        return 1
    fi
    local v=${tag#v}
    if ! is_version "$v"; then
        echo "INVALID release tag SemVer (expected vX.Y.Z...): $tag" >&2
        return 1
    fi
    check_version_files "$v" 1 || return 1
    printf 'OK tag version check (%s == %s)\n' "$tag" "$v"
}

self_test() {
    local ok=(
        "main" "develop"
        "feature/window-state" "feature/rpc.retry"
        "release/0.1.1" "release/1.0.0-beta.1"
        "hotfix/0.1.2"
        "arena/c1ae6863-z-ts"
    )
    local bad=(
        "feature/Uppercase" "feature/" "release/beta-1.0"
        "release/01.0.0" "release/1.0.0-01" "release/1.0.0-"
        "hotfix/v1.0" "hotfix/1.0.0+meta" "topic/thing" "main/extra"
    )
    local name
    for name in "${ok[@]}"; do
        classify "$name" >/dev/null || { echo "FAIL: expected valid: $name" >&2; return 1; }
    done
    for name in "${bad[@]}"; do
        if classify "$name" >/dev/null 2>&1; then
            echo "FAIL: expected invalid: $name" >&2
            return 1
        fi
    done

    local ok_pairs=(
        "develop|feature/window-state" "develop|arena/c1ae6863-z-ts"
        "develop|release/0.1.1" "develop|hotfix/0.1.2" "develop|main"
        "main|release/0.1.1" "main|hotfix/0.1.2"
        "arena/a|arena/b" "feature/a|arena/b"
    )
    local bad_pairs=(
        "main|arena/c1ae6863-z-ts" "main|feature/window-state" "main|develop"
        "feature/a|main" "topic/thing|arena/a" "develop|release/beta-1.0"
    )
    local pair
    for pair in "${ok_pairs[@]}"; do
        IFS='|' read -r base head <<<"$pair"
        pr_base_ok "$base" "$head" || { echo "FAIL: expected valid PR base: $base <- $head" >&2; return 1; }
    done
    for pair in "${bad_pairs[@]}"; do
        IFS='|' read -r base head <<<"$pair"
        if pr_base_ok "$base" "$head" 2>/dev/null; then
            echo "FAIL: expected invalid PR base: $base <- $head" >&2
            return 1
        fi
    done

    local saved_body=${PR_BODY:-}
    PR_BODY=""
    local ok_issues=(
        "feature/x|Closes #12"
        "feature/x|summary\n\nfixes #42"
        "arena/session|Refs #9"
        "hotfix/0.1.2|Fixes #101"
        "feature/x|Resolves #7"
        "release/0.1.2|"
        "main|"
        "develop|"
    )
    local bad_issues=(
        "feature/x|"
        "feature/x|Closes #<issue>"
        "feature/x|Closes #0"
        "arena/session|no issue link here"
        "arena/session|xcloses #1"
    )
    local item body
    for item in "${ok_issues[@]}"; do
        IFS='|' read -r head body <<<"$item"
        body=$(printf '%b' "$body")
        pr_issue_ok "$head" "$body" || { PR_BODY=$saved_body; echo "FAIL: expected valid PR issue link: $item" >&2; return 1; }
    done
    for item in "${bad_issues[@]}"; do
        IFS='|' read -r head body <<<"$item"
        if pr_issue_ok "$head" "$body" 2>/dev/null; then
            PR_BODY=$saved_body
            echo "FAIL: expected invalid PR issue link: $item" >&2
            return 1
        fi
    done
    PR_BODY=$saved_body

    local cur_ver
    cur_ver=$(python3 -c 'import os, re, sys; t = open(os.path.join(sys.argv[1], "build.zig.zon"), encoding="utf-8").read(); m = re.search(r"^\s*\.version\s*=\s*\"([^\"]+)\"", t, re.M); print(m.group(1) if m else "")' "$REPO_ROOT")
    [ -n "$cur_ver" ] || { echo "FAIL: could not read build.zig.zon version" >&2; return 1; }

    local ok_rel_heads=("feature/window-state" "arena/c1ae6863-z-ts" "main" "release/$cur_ver" "hotfix/$cur_ver")
    local bad_rel_heads=("release/99.99.99" "hotfix/99.99.99" "release/${cur_ver%%-*}-rc.1" "release/01.0.0" "release/1.0.0-01" "release/beta-1.0" "hotfix/v$cur_ver")
    if [[ "$cur_ver" == *-* ]]; then
        bad_rel_heads=("release/99.99.99" "hotfix/99.99.99" "release/${cur_ver%%-*}" "release/01.0.0" "release/1.0.0-01" "release/beta-1.0" "hotfix/v$cur_ver")
    fi
    local rh
    for rh in "${ok_rel_heads[@]}"; do
        check_release_version "$rh" >/dev/null || { echo "FAIL: expected valid release version head: $rh" >&2; return 1; }
    done
    for rh in "${bad_rel_heads[@]}"; do
        if check_release_version "$rh" 2>/dev/null; then
            echo "FAIL: expected invalid release version head: $rh" >&2
            return 1
        fi
    done

    local ok_tags=("v$cur_ver")
    local bad_tags=("$cur_ver" "v99.99.99" "v${cur_ver%%-*}-rc.1" "v01.0.0" "v1.0.0-01" "v0.1" "vbeta-1.0")
    if [[ "$cur_ver" == *-* ]]; then
        bad_tags=("$cur_ver" "v99.99.99" "v${cur_ver%%-*}" "v01.0.0" "v1.0.0-01" "v0.1" "vbeta-1.0")
    fi
    local tg
    for tg in "${ok_tags[@]}"; do
        check_tag "$tg" >/dev/null || { echo "FAIL: expected valid release tag: $tg" >&2; return 1; }
    done
    for tg in "${bad_tags[@]}"; do
        if check_tag "$tg" 2>/dev/null; then
            echo "FAIL: expected invalid release tag: $tg" >&2
            return 1
        fi
    done

    echo "OK gitflow names=${#ok[@]} rejected=${#bad[@]} bases=${#ok_pairs[@]} base-rejected=${#bad_pairs[@]} issues=${#ok_issues[@]} issue-rejected=${#bad_issues[@]} rel-heads=${#ok_rel_heads[@]} rel-rejected=${#bad_rel_heads[@]} tags=${#ok_tags[@]} tag-rejected=${#bad_tags[@]}"
}

# Teach the optional `git flow` tool the same branch model this script validates. Only config
# keys are written: the owner still creates every branch by hand.
init_config() {
    git config gitflow.branch.master main
    git config gitflow.branch.develop develop
    git config gitflow.prefix.feature feature/
    git config gitflow.prefix.release release/
    git config gitflow.prefix.hotfix hotfix/
    git config gitflow.prefix.support support/
    git config gitflow.prefix.versiontag v
    echo "OK gitflow config written to .git/config (compatible with the git flow tool)"
    echo "   master=main develop=develop feature/=feature/ release/=release/ hotfix/=hotfix/"
}

case "${1:-}" in
    --self-test)
        self_test ;;
    --init)
        init_config ;;
    --check)
        name=${2:?usage: gitflow.sh --check <branch-name>}
        if info=$(classify "$name"); then
            IFS='|' read -r kind base description <<<"$info"
            printf 'OK %s (%s) -> base %s — %s\n' "$name" "$kind" "$base" "$description"
        else
            echo "INVALID branch name: $name" >&2
            echo "expected: main | develop | feature/<slug> | release/<x.y.z> | hotfix/<x.y.z> | arena/<slug>" >&2
            exit 1
        fi ;;
    --check-pr-base)
        base=${2:?usage: gitflow.sh --check-pr-base <base> <head>}
        head=${3:?usage: gitflow.sh --check-pr-base <base> <head>}
        print_pr_base "$base" "$head" ;;
    --check-pr-issue)
        head=${2:?usage: gitflow.sh --check-pr-issue <head> [pr_body]}
        print_pr_issue "$head" "${3:-}" ;;
    --check-release-version)
        head=${2:?usage: gitflow.sh --check-release-version <head>}
        check_release_version "$head" ;;
    --check-tag)
        tag=${2:?usage: gitflow.sh --check-tag <tag>}
        check_tag "$tag" ;;
    "")
        current=$(git branch --show-current)
        [ -n "$current" ] || { echo "error: detached HEAD" >&2; exit 1; }
        if info=$(classify "$current"); then
            IFS='|' read -r kind base description <<<"$info"
            printf 'branch: %s (%s)\nPR base: %s\n%s\n' "$current" "$kind" "$base" "$description"
        else
            echo "INVALID branch name: $current" >&2
            exit 1
        fi ;;
    *)
        echo "usage: gitflow.sh [--check NAME] [--check-pr-base BASE HEAD] [--check-pr-issue HEAD [BODY]] [--check-release-version HEAD] [--check-tag TAG] [--self-test] [--init]" >&2
        exit 2 ;;
esac
