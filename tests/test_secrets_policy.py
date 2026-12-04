"""Unit tests for .github/scripts/check_secrets_out_of_state.py (run: python -m pytest tests/)."""
import importlib.util
import pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("chk", ROOT / ".github/scripts/check_secrets_out_of_state.py")
chk = importlib.util.module_from_spec(spec)
spec.loader.exec_module(chk)
FIX = ROOT / "tests" / "fixtures"


def run(path, capsys):
    # fixtures dir is skipped by the repo scan, so scan the fixture as its own root
    rc = chk.main(str(path))
    return rc, capsys.readouterr().out


def test_bad_fixture_trips_every_rule(capsys):
    rc, out = run(FIX / "secrets_bad", capsys)
    assert rc == 1
    for rule in ("R1", "R2", "R3", "R4", "R5"):
        assert rule in out, f"{rule} not reported:\n{out}"


def test_good_fixture_passes(capsys):
    rc, out = run(FIX / "secrets_good", capsys)
    assert rc == 0, out


def test_repo_passes(capsys):
    rc, out = run(ROOT, capsys)
    assert rc == 0, out
