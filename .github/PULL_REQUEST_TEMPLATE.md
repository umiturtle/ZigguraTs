## What / Why

<!-- One sentence each. Link the task sheet under internal/tasks/ if there is one. -->

Closes #<issue>

## Author / Reviewer

<!-- Issue-Driven Development: the author and the independent reviewer must be different agents/people.
     The author never merges their own PR. -->

- Author:
- Reviewer:

## Branch model

Because GitHub's default branch is `main`, feature PRs must explicitly pass `--base develop`.
Branch names, bases, issue links, and release/hotfix versions are validated by `bash scripts/gitflow.sh --check <name>`, `--check-pr-base`, `--check-pr-issue`, `--check-release-version`, and `--self-test`. Pick the base that matches the source branch:

| Source | PR base |
|---|---|
| `feature/<slug>` (including the one an agent branches from its `arena/<session>` ref) | `develop` (always `--base develop`) |
| `release/<x.y.z>` | `main` (merge commit only; then `main -> develop` back-merge PR) |
| `hotfix/<x.y.z>` | `main` (merge commit only; then `main -> develop` back-merge PR) |
| `arena/<agent>` | not a PR head — branch `feature/<slug>` from it first |

- [ ] Source branch name is valid (`bash scripts/gitflow.sh --check <name>`)
- [ ] PR base matches the table above (`--base develop` for features; `bash scripts/gitflow.sh --check-pr-base <base> <head>`)
- [ ] PR links a tracked issue via `Closes #<issue>` / `Fixes #<issue>` / `Resolves #<issue>` / `Refs #<issue>` (`--check-pr-issue`)
- [ ] Release/hotfix version matches `build.zig.zon`, `src/root.zig`, `src/cli/args.zig`, and `CHANGELOG.md` (`bash scripts/gitflow.sh --check-release-version <head>`)
- [ ] No `AGENTS.md` / `internal/roadmap/milestones.md` checkbox was edited

## Checks

- [ ] `./zigw quick-test`
- [ ] `python3 scripts/checks/check-docs.py`
- [ ] `python3 scripts/checks/check-file-sizes.py`
- [ ] `python3 scripts/checks/check-os-boundary.py --strict`
- [ ] `./zigw fmt --check src/ build/ tests/ examples/ build.zig build.zig.zon examples/counter/build.zig.zon`
- [ ] `bash scripts/gitflow.sh --self-test && bash scripts/release.sh --self-test`
- [ ] 3 OS CI green
