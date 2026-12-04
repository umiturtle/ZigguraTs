## What / Why

<!-- One sentence each. Link the task sheet under docs/tasks/ if there is one. -->

Closes #<issue>

## Author / Reviewer

<!-- Issue-Driven Development: the author and the independent reviewer must be different agents/people.
     The author never merges their own PR. -->

- Author:
- Reviewer:

## Branch model

The branch names are validated by `bash scripts/gitflow.sh --check <name>` and CI runs its
`--self-test`, `--check-pr-base`, and `--check-pr-issue` tables on every push and PR. Pick the base that matches the
source branch:

| Source | PR base |
|---|---|
| `feature/<slug>` (including the one an agent branches from its `arena/<session>` ref) | `develop` |
| `release/<x.y.z>` | `main` (then back-merge to `develop`) |
| `hotfix/<x.y.z>` | `main` (then back-merge to `develop`) |
| `arena/<agent>` | not a PR head — branch `feature/<slug>` from it first |

- [ ] Source branch name is valid (`bash scripts/gitflow.sh --check <name>`)
- [ ] PR base matches the table above (`bash scripts/gitflow.sh --check-pr-base <base> <head>`)
- [ ] PR links a tracked issue via `Closes #<issue>` / `Fixes #<issue>` / `Resolves #<issue>` / `Refs #<issue>` (`--check-pr-issue`)
- [ ] No `AGENTS.md` / `docs/roadmap/milestones.md` checkbox was edited

## Checks

- [ ] `./zigw quick-test`
- [ ] `python3 scripts/check-docs.py`
- [ ] `python3 scripts/check-os-boundary.py`
- [ ] `./zigw fmt --check src/ build.zig build.zig.zon`
- [ ] `bash scripts/gitflow.sh --self-test`
- [ ] 3 OS CI green
