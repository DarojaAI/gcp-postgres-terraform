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


def test_routes_fixture_trips_new_rules(capsys):
    rc, out = run(FIX / "secrets_routes_bad", capsys)
    assert rc == 1
    for needle in (
        "R1 ",  # regional secret version with secret_data
        "R6 ",  # data sources reading secret versions (plain and regional _access)
        "R7 ",  # metadata routes
        "R5 ",  # template reached through file()
    ):
        assert needle in out, f"{needle!r} not reported:\n{out}"
    assert "regional_secret_version_access" in out
    # each instance route is caught: metadata map after `//` in a string, local, file(), data source
    for inst in ("'a'", "'b'", "'d'"):
        assert f"instance {inst}" in out, f"instance {inst} not flagged:\n{out}"
    assert "boot.tftpl" in out


def test_strip_comments_keeps_strings_and_heredocs():
    src = 'a = "https://x//y" # c\nb = <<EOT\n# not a comment // here\nEOT\n/* gone */ c = 1 // gone\nd = "${format("//%s", var.x)}"\n'
    got = chk.strip_comments(src)
    assert "https://x//y" in got and "# not a comment // here" in got and 'format("//%s"' in got
    assert "gone" not in got and "# c" not in got
