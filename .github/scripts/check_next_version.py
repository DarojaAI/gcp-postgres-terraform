#!/usr/bin/env python3
"""Abort before a release (or before merging a PR) if the next version would collide with a tag.

Mirrors semantic-release's conventionalcommits rules closely enough for this one decision:
the last release is the newest vX.Y.Z tag that is an ancestor of HEAD; commits since then
decide the bump (breaking: `type!:` header or a `BREAKING CHANGE:` footer -> major, `feat` ->
minor, `fix`/`perf`/`revert` -> patch). If the computed version is in BLOCKED_VERSIONS (default
4.5.0: the orphan tag that makes every such release fail) or its tag already exists, exit 1 with
an explanation. It never creates, moves or deletes a tag.

  check_next_version.py                      # commits since the last tag on HEAD (release.yml)
  PR_TITLE=... PR_BODY=... check_next_version.py   # also count this PR as one squashed commit

Env: BLOCKED_VERSIONS (comma separated, default 4.5.0). The PR text is read from the environment,
never from the command line, so it cannot inject anything.
"""
import os
import re
import subprocess
import sys

HEADER = re.compile(r"^(?P<type>[a-zA-Z]+)(?:\([^)]*\))?(?P<bang>!)?:\s")
BREAKING = re.compile(r"(?m)^BREAKING[ -]CHANGE:\s")
TAG = re.compile(r"^v(\d+)\.(\d+)\.(\d+)$")
LEVELS = {"major": 3, "minor": 2, "patch": 1}


def bump_for(message):
    """major / minor / patch / None for one commit message."""
    message = message.strip()
    header = message.splitlines()[0] if message else ""
    m = HEADER.match(header)
    if BREAKING.search(message) or (m and m.group("bang")):
        return "major"
    if m and m.group("type").lower() == "feat":
        return "minor"
    if m and m.group("type").lower() in ("fix", "perf", "revert"):
        return "patch"
    return None


def next_version(last, bumps):
    levels = [b for b in bumps if b]
    if not levels:
        return None
    top = max(levels, key=LEVELS.get)
    major, minor, patch = last
    if top == "major":
        return (major + 1, 0, 0)
    if top == "minor":
        return (major, minor + 1, 0)
    return (major, minor, patch + 1)


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout


def last_release_tag():
    tags = [t for t in git("tag", "--merged", "HEAD", "--list", "v[0-9]*").split() if TAG.match(t)]
    if not tags:
        return None, (0, 0, 0)
    best = max(tags, key=lambda t: tuple(int(x) for x in TAG.match(t).groups()))
    return best, tuple(int(x) for x in TAG.match(best).groups())


def main():
    tag, last = last_release_tag()
    rng = f"{tag}..HEAD" if tag else "HEAD"
    # After the NUL split every message but the first starts with "\n": strip before use.
    messages = [m.strip() for m in git("log", "--format=%B%x00", rng).split("\x00") if m.strip()]
    title = os.environ.get("PR_TITLE", "")
    if title:
        messages.append(title + "\n\n" + os.environ.get("PR_BODY", ""))
    nxt = next_version(last, [bump_for(m) for m in messages])
    print(f"last release tag: {tag or 'none'}; commits considered: {len(messages)}")
    if nxt is None:
        print("no releasable commit: no release would be cut")
        return 0
    version = ".".join(map(str, nxt))
    blocked = {v.strip() for v in os.environ.get("BLOCKED_VERSIONS", "4.5.0").split(",") if v.strip()}
    exists = f"v{version}" in git("tag", "--list", f"v{version}").split()
    print(f"next version would be {version}")
    if version in blocked or exists:
        print(
            f"ERROR: the next version {version} collides with an existing tag (orphan tag v{version}: "
            "it is not an ancestor of main, so semantic-release ignores it and then fails with "
            "'Orphan tag already exists'). Do NOT delete the tag. Make the change breaking so the "
            "version moves past it: put `!` in the squash title (feat!: ...) and a "
            "`BREAKING CHANGE:` footer in the body. See RELEASE.md.",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
