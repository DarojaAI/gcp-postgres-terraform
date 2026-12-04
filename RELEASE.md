# Release Process

Releases are automated by **semantic-release** on every push to `main`
(`.github/workflows/release.yml`, reusable workflow `DarojaAI/public-workflows` v2.2.0).
Do not tag by hand and never delete tags.

## How the version is chosen

- Config: `.releaserc.json` (`conventionalcommits` preset, branch `main`, GitHub release plugin).
- The last release is the newest `vX.Y.Z` tag that is an **ancestor of `main`** (today `v4.4.1`).
- Commits since then decide the bump: `fix:` patch, `feat:` minor, `feat!:`/`fix!:` or a
  `BREAKING CHANGE:` footer major. Squash merges keep the PR title as the subject: put the `!`
  in the title and the footer in the PR body.
- The reusable workflow then bumps `VERSION` through its own PR and updates `VERSIONS.md`.

## The orphan tag v4.5.0

`v4.5.0` (1bd99b0) is not an ancestor of `main`, so semantic-release ignores it when finding
the last release, but it still exists on the remote. Any release that computes 4.5.0 fails with
"Orphan tag v4.5.0 already exists" (every run since 2026-08-30). Wrapper v2.2.1 pins that tag:
**do not delete or move it**. The breaking change in v5 computes 5.0.0 and never touches 4.5.0.
Verified with the pinned semantic-release 24.2.9 / commit-analyzer 13.0.1 /
conventional-changelog-conventionalcommits 9.3.1 on a clone of `main` with all tags:
no breaking commit -> 4.5.0 (collision); `feat!:` header alone -> 5.0.0; `BREAKING CHANGE:`
footer -> 5.0.0.

## Troubleshooting

- "Orphan tag vX.Y.Z already exists": the computed version collides with an existing tag. Do not
  delete it; land a commit that moves the computed version past it (for example a `BREAKING CHANGE:`
  footer for a major) or ask the owner.
- Release did not run: check the Actions tab for the Release workflow on `main`.
