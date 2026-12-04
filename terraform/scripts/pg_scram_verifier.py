#!/usr/bin/env python3
"""Compute a PostgreSQL SCRAM-SHA-256 verifier client-side so the plaintext password
never reaches the server (and therefore never reaches statement logs).

Reads the password from stdin (exact bytes, no stripping).
  pg_scram_verifier.py                 -> prints the verifier
  pg_scram_verifier.py --alter-role R  -> prints one ALTER ROLE statement (R quoted as an identifier)

PG_SCRAM_SALT_B64 pins the salt (tests only). Non-ASCII passwords are refused: the
server applies SASLprep, which this helper does not reimplement.
"""
import base64
import hashlib
import hmac
import os
import sys

ITERATIONS = 4096


def verifier(password: str, salt: bytes) -> str:
    salted = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, ITERATIONS, 32)
    client_key = hmac.new(salted, b"Client Key", hashlib.sha256).digest()
    stored_key = hashlib.sha256(client_key).digest()
    server_key = hmac.new(salted, b"Server Key", hashlib.sha256).digest()
    b64 = lambda b: base64.b64encode(b).decode()  # noqa: E731
    return "SCRAM-SHA-256$%d:%s$%s:%s" % (ITERATIONS, b64(salt), b64(stored_key), b64(server_key))


def main(argv):
    pw = sys.stdin.buffer.read().decode("utf-8", "strict")
    if not pw:
        sys.exit("pg_scram_verifier: empty password refused")
    if not pw.isascii():
        sys.exit("pg_scram_verifier: non-ASCII password refused (SASLprep not implemented)")
    salt_b64 = os.environ.get("PG_SCRAM_SALT_B64")
    salt = base64.b64decode(salt_b64) if salt_b64 else os.urandom(16)
    v = verifier(pw, salt)
    if len(argv) == 3 and argv[1] == "--alter-role":
        role = argv[2].replace('"', '""')
        print('ALTER ROLE "%s" PASSWORD \'%s\';' % (role, v))  # verifier has no quote characters
    elif len(argv) == 1:
        print(v)
    else:
        sys.exit("usage: pg_scram_verifier.py [--alter-role ROLE]")


if __name__ == "__main__":
    main(sys.argv)
