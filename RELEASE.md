# Release Process

Releases are automated by **semantic-release** on every push to `main`
(`.github/workflows/release.yml`, reusable workflow `DarojaAI/public-workflows` v2.2.0).
Do not tag by hand and never delete tags.

## How the version is chosen

- Config: `.releaserc.json` (`conventionalcommits` preset, branch `main`, GitHub release plugin).
- The last release is the newest `vX.Y.Z` tag that is an **ancestor of `main`** (today `v5.2.1`).
- Commits since then decide the bump: `fix:` patch, `feat:` minor, `feat!:`/`fix!:` or a
  `BREAKING CHANGE:` footer major. Squash merges keep the PR title as the subject: put the `!`
  in the title and the footer in the PR body.
- Tags are the only version source. The reusable workflow's `VERSION`/`VERSIONS.md` steps are off: their branch push is rejected by the repo ruleset (GH013).

## The orphan tag v4.5.0

`v4.5.0` (1bd99b0) is not an ancestor of `main`, so semantic-release ignores it when finding
the last release, but it still exists on the remote. Any release that computes 4.5.0 fails with
"Orphan tag v4.5.0 already exists" (every run since 2026-08-30). Wrapper v2.2.1 pins that tag:
**do not delete or move it**. The breaking change in v5 computes 5.0.0 and never touches 4.5.0.
Verified with the pinned semantic-release 24.2.9 / commit-analyzer 13.0.1 /
conventional-changelog-conventionalcommits 9.3.1 on a clone of `main` with all tags:
no breaking commit -> 4.5.0 (collision); `feat!:` header alone -> 5.0.0; `BREAKING CHANGE:`
footer -> 5.0.0.

## Merging #104 (the v5 change): keep `feat!:` and the footer

The squash commit on `main` is built from the PR title and body. When #104 is squashed, the title
must stay `feat!: ...` and the body must keep this footer (add it in the squash dialog if the
repository default drops the PR body):

```
BREAKING CHANGE: Postgres VM is replaced once (planned), postgres_db_password is optional and ephemeral, Terraform >= 1.11, data disk has prevent_destroy.
```

Without either, the computed version is 4.5.0 and the release fails on the orphan tag.

## Guards (nothing here creates, moves or deletes a tag)

- `.github/workflows/pr-title.yml`, on pull requests into `main`: fails unless the title is a
  conventional commit, and fails if squashing the PR (title as header, body as body) would compute
  a version that collides with an existing tag, 4.5.0 today. Re-runs when the title or body is edited.
- `.github/workflows/release.yml`: the `guard-next-version` job runs before semantic-release and
  aborts with an explanation if the computed next version is 4.5.0 or an existing tag.
- Both use `.github/scripts/check_next_version.py` (tested in `tests/test_next_version.py`). It
  mirrors the commit analyzer rules for this one decision; semantic-release stays the source of truth
  for the actual version. Once a release at or above 5.0.0 exists, the check no longer matters but
  is harmless. Edit `BLOCKED_VERSIONS` only if another orphan tag appears.

## Troubleshooting

- "Orphan tag vX.Y.Z already exists": the computed version collides with an existing tag. Do not
  delete it; land a commit that moves the computed version past it (for example a `BREAKING CHANGE:`
  footer for a major) or ask the owner.
- Release did not run: check the Actions tab for the Release workflow on `main`.
