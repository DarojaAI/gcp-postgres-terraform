"""pg_scram_verifier.py must produce verifiers PostgreSQL accepts.

Checked against the RFC 7677 SCRAM-SHA-256 example (user "user", password "pencil",
salt W22ZaJ0SNY7soEsUEjb6gQ==, i=4096): the server side only stores StoredKey and
ServerKey, so we verify (a) ServerSignature, (b) that the RFC ClientProof recovers a
ClientKey whose SHA-256 equals our StoredKey.
"""
import base64
import hashlib
import hmac
import importlib.util
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "terraform/scripts/pg_scram_verifier.py"
spec = importlib.util.spec_from_file_location("scram", SCRIPT)
scram = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scram)

SALT = base64.b64decode("W22ZaJ0SNY7soEsUEjb6gQ==")
AUTH_MESSAGE = (
    "n=user,r=rOprNGfwEbeRWgbNEkqO,"
    "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096,"
    "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0"
).encode()
RFC_CLIENT_PROOF = base64.b64decode("dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=")
RFC_SERVER_SIG = base64.b64decode("6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=")


def parse(v):
    head, rest = v.split("$", 1)
    it_salt, keys = rest.split("$")
    it, salt = it_salt.split(":")
    stored, server = keys.split(":")
    return head, int(it), base64.b64decode(salt), base64.b64decode(stored), base64.b64decode(server)


def test_matches_rfc7677_vector():
    head, it, salt, stored, server = parse(scram.verifier("pencil", SALT))
    assert (head, it, salt) == ("SCRAM-SHA-256", 4096, SALT)
    assert hmac.new(server, AUTH_MESSAGE, hashlib.sha256).digest() == RFC_SERVER_SIG
    sig = hmac.new(stored, AUTH_MESSAGE, hashlib.sha256).digest()
    client_key = bytes(a ^ b for a, b in zip(RFC_CLIENT_PROOF, sig))
    assert hashlib.sha256(client_key).digest() == stored


def run(args, stdin, env=None):
    return subprocess.run([sys.executable, "-I", str(SCRIPT), *args], input=stdin, capture_output=True, text=True, env=env)


def test_alter_role_quotes_identifier_and_hides_password():
    r = run(["--alter-role", 'we"ird'], "s3cret-PLAINTEXT")
    assert r.returncode == 0
    assert r.stdout.startswith('ALTER ROLE "we""ird" PASSWORD \'SCRAM-SHA-256$4096:')
    assert "s3cret" not in r.stdout and "'" not in r.stdout.split("PASSWORD ", 1)[1].strip().rstrip(";")[1:-1]


def test_refuses_empty_and_non_ascii():
    assert run([], "").returncode != 0
    assert run([], "pässword").returncode != 0
