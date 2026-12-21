# Branch model (gitflow)

> **Audience**: anyone proposing a change to this repository or cutting a release.

This repository follows pure **gitflow**. Because the GitHub **default branch is `main`**, feature and fix pull requests (`feature/*`) must always pass **`--base develop`** explicitly. The owner (a human) maintains long-lived branches and cuts releases; Arena agents running in parallel branch exactly one `feature/<slug>` from their session's `arena/<session>` ref and open the PR against `develop`.

Branch names, PR bases, issue links, and release version consistency are validated by [`scripts/gitflow.sh`](../../scripts/gitflow.sh), and CI runs its `--self-test`, `--check-pr-base`, `--check-pr-issue`, and `--check-release-version` checks on every push and pull request (rule 19).

## What each branch is for

| Branch | Purpose | Merge into | Tag |
|---|---|---|---|
| `main` | released state and GitHub default branch; always shippable | — | `vX.Y.Z` is cut here |
| `develop` | integration for the next release | `main` via `release/<x.y.z>` | never |
| `feature/<slug>` | one unit of work | PR with **`--base develop`** | never |
| `release/<x.y.z>` | version freeze and final polish | `main` (merge commit only, then back-merge to `develop`) | `v<x.y.z>` on `main` |
| `hotfix/<x.y.z>` | urgent fix to a released version | `main` (merge commit only, then back-merge to `develop`) | `v<x.y.z>` on `main` |
| `arena/<agent>` | an Arena session's working ref | never the PR head (branch `feature/<slug>` from it first) | never |

`<slug>` is lowercase alphanumeric plus `._-`; `<x.y.z>` is SemVer (pre-releases such as
`1.0.0-beta.1` are allowed). A string like `beta-1.0` cannot go into `build.zig.zon`, so it is not
a branch version either.

Today `main` holds the released state (`origin/main`, the GitHub default branch) and `develop` integrates the next release. `develop` stays ahead of `main` and reaches `main` through `release/*` when a version is frozen.

## Repository rulesets

Three active GitHub rulesets enforce this workflow on the remote repository:

| Ruleset | Target | Enforced rules |
|---|---|---|
| `protect-main` | `main` | **merge-only** (merge commits only — no squash/rebase, no direct push, PR and CI checks required) to preserve exact ancestry and release merge commits |
| `protect-develop` | `develop` | merge or squash allowed (no direct push, PR and CI checks required) |
| `protect-release-tags` | `v*` (`vX.Y.Z` tags) | protects published release tags as **immutable** (rejects overwrite or deletion) |

Emergency admin bypass is restricted to **PR-only** workflows; even repository admins cannot push directly to `main` or `develop`.

## Tool configuration

Installing the `git flow` tool gives you `git flow feature start <slug>` and friends. The source of
truth for the names is this repository's [`scripts/gitflow.sh`](../../scripts/gitflow.sh), and CI
runs the same tables (rule 19). To teach `git flow` those names, write the local keys once:

```bash
bash scripts/gitflow.sh --init
```

The keys are `gitflow.branch.master=main`, `gitflow.branch.develop=develop`,
`gitflow.prefix.feature=feature/`, `gitflow.prefix.release=release/`,
`gitflow.prefix.hotfix=hotfix/`, `gitflow.prefix.support=support/` and
`gitflow.prefix.versiontag=v`. `--init` only writes configuration; it never creates a branch.

## Validate names and version consistency

```bash
bash scripts/gitflow.sh --check feature/window-state
bash scripts/gitflow.sh --check release/0.2.0
bash scripts/gitflow.sh --check-release-version release/0.2.0
bash scripts/gitflow.sh --check-tag v0.2.0
bash scripts/gitflow.sh                              # current branch and its recommended base
bash scripts/gitflow.sh --self-test                  # the naming, base, issue and version tables CI runs
```

`--check-release-version <head>` verifies that when `<head>` is `release/<v>` or `hotfix/<v>`,
`.version` in `build.zig.zon`, `version` (`major.minor.patch` and `.pre`) in both `src/root.zig` and
`src/cli/args.zig`, and the `## [v?<v>]` heading in `CHANGELOG.md` all match `<v>` under strict
SemVer 2.0.0 (other branches are exempt). `--check-tag <tag>` validates the `vX.Y.Z...` tag format
and verifies consistency across all manifests and `CHANGELOG.md`.

The script is strictly **read-only and never creates a branch** — that is the owner's job (or
[`scripts/release.sh`](../../scripts/release.sh)). Agents target `develop` explicitly with
`--base develop`.

## Validate a PR base and ancestry

The `gitflow-pr-base` CI job checks every pull request. You can reproduce the verdict locally:

```bash
bash scripts/gitflow.sh --check-pr-base develop feature/window-state
bash scripts/gitflow.sh --check-release-version release/0.2.0
```

| PR base | Allowed head | Additional guards |
|---|---|---|
| `main` | `release/<x.y.z>` / `hotfix/<x.y.z>` only | version consistency (`--check-release-version`) + `origin/main` ancestry (`git merge-base --is-ancestor origin/main "$PR_HEAD_SHA"`) + merge-only via `protect-main` |
| `develop` | `feature/<slug>` / `arena/<agent>` / `release/<x.y.z>` / `hotfix/<x.y.z>` / `main` (back-merge after a release) | PR and CI required via `protect-develop` (merge or squash) |
| `feature/*` `release/*` `hotfix/*` `arena/*` | stacked work from the same family (including `arena/*`) | — |

Because `main` is the default branch, omitting `--base` in `gh pr create` targets `main` and fails
`gitflow-pr-base`. Always pass **`--base develop`** for feature and bugfix PRs.

## Issue-driven development and cross-review

- Every feature or fix PR (excluding `release/*`, `main`, and `develop` back-merges) starts from a tracked GitHub issue and includes `Closes #<issue>`, `Fixes #<issue>`, `Resolves #<issue>`, or `Refs #<issue>` in the PR body (`.github/PULL_REQUEST_TEMPLATE.md`).
- `gitflow-pr-base` re-runs on `opened` / `synchronize` / `reopened` / `edited` events and checks `PR_BODY`:

```bash
PR_BODY="Closes #74" bash scripts/gitflow.sh --check-pr-issue feature/window-state
```

- Fill in `- **Issue**:`, `- **Author**:`, and `- **Reviewer**:` in [`internal/tasks/TEMPLATE.md`](../../internal/tasks/TEMPLATE.md) so a **different agent or human** reviews the diff and confirms CI before merge. The author never approves or merges their own PR.

## Cutting a release (`scripts/release.sh` and automated cycle)

`build.zig.zon`'s `.version` is the single source of truth. `scripts/gitflow.sh` and
`scripts/checks/check-docs.py` verify that `src/root.zig`, `src/cli/args.zig`, `CHANGELOG.md`,
release URLs, archive names, and the sync ledger all agree. [`scripts/release.sh`](../../scripts/release.sh)
automates the release steps:

```bash
bash scripts/release.sh --status                # inspect version, latest tag, and back-merge state
bash scripts/release.sh --verify 0.2.0          # verify manifest and CHANGELOG version consistency
bash scripts/release.sh --self-test             # non-destructive self-test run by CI (ci-static)
```

1. **Prepare the release branch**: branch `release/<x.y.z>` from `origin/develop` (or pass `--hotfix` to branch `hotfix/<x.y.z>` from `origin/main`):

   ```bash
   bash scripts/release.sh --prepare <x.y.z>            # or --prepare <x.y.z> --hotfix
   ```

   `--prepare` requires a clean working tree, computes and validates all edits in memory before branching or writing files, updates `.version` in `build.zig.zon`, `src/root.zig` (plus its test), `src/cli/args.zig` (plus its test), inserts `## [<x.y.z>] - YYYY-MM-DD` in `CHANGELOG.md`, and runs `python3 scripts/checks/check-docs.py --sync`.
2. **Merge into `main` (merge-only)**: open a PR from `release/<x.y.z>` (or `hotfix/<x.y.z>`) to `main`, confirm 3-OS CI and `gitflow-pr-base` (`--check-release-version` + `origin/main` ancestry) are green, and merge with a **merge commit** (`protect-main`).
3. **Create and push the annotated tag**:

   ```bash
   bash scripts/release.sh --tag <x.y.z>
   ```

   `--tag` verifies all four blobs on `origin/main` (`build.zig.zon`, `src/root.zig`, `src/cli/args.zig`, and `CHANGELOG.md`) match `<x.y.z>` before creating and pushing the annotated tag `v<x.y.z>` (`protect-release-tags` keeps `v*` tags immutable).
4. **Automated release pipeline ([`Release`](../../.github/workflows/release.yml))**:
   Triggers strictly on pushing tags matching `"v[0-9]+.[0-9]+.[0-9]+*"` (`workflow_dispatch` is removed to prevent branch-ref footguns).
   - `verify` job: runs `gitflow.sh --check-tag "$GITHUB_REF_NAME"` and verifies `origin/main` ancestry (`git merge-base --is-ancestor HEAD origin/main`).
   - `archive` / `binary` jobs: build the source archive → `zig fetch` hash → 3-OS `zts` binaries and checkout-free smoke tests.
   - `publish` job: prepends the matching `$VERSION` section from `CHANGELOG.md` plus install instructions and the `.z_ts` snippet via `--notes-file`, combines `--generate-notes` to append categorized PR notes from [`.github/release.yml`](../../.github/release.yml) (excluding `ignore-for-release`), passes `--prerelease` for pre-release versions, attaches `SHA256SUMS`, and publishes the GitHub Release.
5. **Automated `main -> develop` back-merge PR**:
   After `publish`, the `back-merge` job checks whether `origin/main` is an ancestor of `origin/develop` and automatically opens a `main -> develop` PR if needed (emitting a warning if blocked by repository policy; manual fallback below):

   ```bash
   bash scripts/release.sh --back-merge <x.y.z>
   ```

   Delete `release/<x.y.z>` / `hotfix/<x.y.z>` once back-merged.

## Branches CI reacts to

[`ci.yml`](../../.github/workflows/ci.yml) sets `push.branches` to `main` / `develop` /
`feature/**` / `release/**` / `hotfix/**` / `arena/**`. A push to any of them runs the same 3-OS
matrix, and `ci-static` runs both `gitflow.sh --self-test` and `release.sh --self-test`. Pages and Release are restricted to `main` and `v*` tags.

## Coexisting with Arena agents

- Each session works on the `arena/<session>` branch the harness creates and leaves that ref as
  the session's work log.
- To open a PR, the agent branches **exactly one `feature/<slug>`** from its `arena/<session>` ref,
  pushes it, and passes **`--base develop`** explicitly (never omit `--base` since `main` is the default branch; check with `bash scripts/gitflow.sh --check-pr-base develop feature/<slug>`).
- That keeps the shared `arena/*` refs untouched while making the review and merge unit follow the
  gitflow names.
- [`AGENTS.md`](../../AGENTS.md) and `internal/roadmap/milestones.md` checkboxes are shared by every
  branch and are never edited. Progress lives in one file per task under `internal/tasks/<ID>-*.md`.

## Related

- [Working with Jujutsu (jj, optional)](jujutsu.en.md) — map git branches to bookmarks
- [Repository map](repository-map.en.md)
- [Documentation sync ledger](doc-sync.en.md)
- [GitHub Actions operations](../../internal/environment/github-actions.md)
- Changelog: `CHANGELOG.md`
- For app authors adding the dependency → [`../learn/en/guides/package.md`](../learn/en/guides/package.md)
