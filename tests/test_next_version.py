import importlib.util
import os
import pathlib
import subprocess

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / ".github/scripts/check_next_version.py"
spec = importlib.util.spec_from_file_location("nv", SCRIPT)
nv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(nv)


def test_bump_rules():
    assert nv.bump_for("feat!: x") == "major"
    assert nv.bump_for("fix(api)!: x") == "major"
    assert nv.bump_for("chore: x\n\nBREAKING CHANGE: y") == "major"
    assert nv.bump_for("feat: x") == "minor"
    assert nv.bump_for("fix: x") == "patch"
    assert nv.bump_for("docs: x") is None and nv.bump_for("ci: x") is None and nv.bump_for("whatever") is None
    assert nv.bump_for("feat: mentions BREAKING CHANGE: inline") == "minor"


def test_next_version():
    assert nv.next_version((4, 4, 1), ["minor"]) == (4, 5, 0)
    assert nv.next_version((4, 4, 1), ["patch", "major"]) == (5, 0, 0)
    assert nv.next_version((4, 4, 1), [None]) is None


def _git(cwd, *a):
    env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@t")
    subprocess.run(["git", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false", *a], cwd=cwd, check=True, capture_output=True, env=env)


def _repo(tmp_path):
    _git(tmp_path, "init", "-q", "-b", "main")
    _git(tmp_path, "commit", "-q", "--allow-empty", "-m", "chore: init")
    _git(tmp_path, "tag", "v4.4.1")
    # orphan v4.5.0 on a side branch, not an ancestor of main
    _git(tmp_path, "checkout", "-q", "-b", "side")
    _git(tmp_path, "commit", "-q", "--allow-empty", "-m", "feat: side")
    _git(tmp_path, "tag", "v4.5.0")
    _git(tmp_path, "checkout", "-q", "main")
    return tmp_path


def _run(cwd, **env):
    e = {k: v for k, v in os.environ.items() if k not in ("PR_TITLE", "PR_BODY")}
    e.update(env)
    return subprocess.run(["python3", str(SCRIPT)], cwd=cwd, capture_output=True, text=True, env=e)


def test_feat_collides_with_orphan_tag(tmp_path):
    repo = _repo(tmp_path)
    _git(repo, "commit", "-q", "--allow-empty", "-m", "feat: new thing")
    r = _run(repo)
    assert r.returncode == 1 and "4.5.0" in r.stderr and "Do NOT delete" in r.stderr


def test_breaking_commit_moves_past_the_orphan(tmp_path):
    repo = _repo(tmp_path)
    _git(repo, "commit", "-q", "--allow-empty", "-m", "feat!: new thing")
    r = _run(repo)
    assert r.returncode == 0 and "5.0.0" in r.stdout


def test_pr_text_counts_as_a_squashed_commit(tmp_path):
    repo = _repo(tmp_path)
    assert _run(repo, PR_TITLE="feat: x", PR_BODY="").returncode == 1
    assert _run(repo, PR_TITLE="feat: x", PR_BODY="BREAKING CHANGE: y").returncode == 0
    assert _run(repo, PR_TITLE="feat!: x", PR_BODY="").returncode == 0
    assert _run(repo, PR_TITLE="docs: x", PR_BODY="").returncode == 0


def test_patch_release_is_fine(tmp_path):
    repo = _repo(tmp_path)
    _git(repo, "commit", "-q", "--allow-empty", "-m", "fix: bug")
    assert _run(repo).returncode == 0


def test_every_commit_counts_not_only_the_newest(tmp_path):
    # tags v4.4.1 + v5.0.0 (on main), then feat then fix: semantic-release says 5.1.0
    _git(tmp_path, "init", "-q", "-b", "main")
    _git(tmp_path, "commit", "-q", "--allow-empty", "-m", "chore: init")
    _git(tmp_path, "tag", "v4.4.1")
    _git(tmp_path, "commit", "-q", "--allow-empty", "-m", "feat!: big")
    _git(tmp_path, "tag", "v5.0.0")
    _git(tmp_path, "commit", "-q", "--allow-empty", "-m", "feat: more")
    _git(tmp_path, "commit", "-q", "--allow-empty", "-m", "fix: y")
    r = _run(tmp_path)
    assert r.returncode == 0 and "next version would be 5.1.0" in r.stdout
    assert "commits considered: 2" in r.stdout


def test_older_feat_is_not_hidden_by_a_newer_docs_commit(tmp_path):
    repo = _repo(tmp_path)
    _git(repo, "commit", "-q", "--allow-empty", "-m", "feat: x")
    _git(repo, "commit", "-q", "--allow-empty", "-m", "docs: y")
    r = _run(repo)  # 4.5.0 collides with the orphan tag
    assert r.returncode == 1 and "4.5.0" in r.stderr
