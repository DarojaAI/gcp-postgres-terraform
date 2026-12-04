#!/usr/bin/env python3
"""Fail if Terraform in this repo could put a secret value into state, plan or VM metadata.

Rules (see docs/SECRETS-OUT-OF-STATE.md):
  R1  google_secret_manager_secret_version must not set `secret_data`; it must set
      `secret_data_wo` and `secret_data_wo_version`.
  R2  No `resource "random_password"` (use `ephemeral "random_password"`).
  R3  A variable whose name contains `password`/`secret`/`token`/`key` must be
      `ephemeral = true` (names ending in _version, _secret_id, _id, _name are exempt).
  R4  A templatefile() call (the VM startup script) must not receive a password value:
      no password variable, random_password, ephemeral reference or `.result`.
  R5  A templated script must not interpolate a password value:
      `${something_password}` is rejected (`${db_password_secret_id}` is a reference, allowed).

Usage: check_secrets_out_of_state.py [root]   (exit 1 on any violation)
"""
import pathlib
import re
import sys

EXEMPT_SUFFIX = ("_version", "_secret_id", "_id", "_name", "_enabled", "_sa", "_email")
SECRETISH = re.compile(r"(password|secret|token|api_key|private_key)", re.I)


def blocks(text, header_re):
    """Yield (header_match, body) for each brace-balanced block starting at header_re."""
    for m in re.finditer(header_re, text):
        i, depth = text.index("{", m.start()), 0
        for j in range(i, len(text)):
            depth += text[j] == "{"
            depth -= text[j] == "}"
            if depth == 0:
                yield m, text[i + 1 : j]
                break


def call_args(text, name):
    """Yield the argument text of each balanced `name(...)` call."""
    for m in re.finditer(re.escape(name) + r"\(", text):
        i, depth = m.end() - 1, 0
        for j in range(i, len(text)):
            depth += text[j] == "("
            depth -= text[j] == ")"
            if depth == 0:
                yield text[i + 1 : j]
                break


def strip_comments(text):
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    return re.sub(r"(?m)(#|//).*$", "", text)


def check_tf(path, text):
    out = []
    code = strip_comments(text)
    for m, body in blocks(code, r'resource\s+"google_secret_manager_secret_version"\s+"[^"]+"\s*\{'):
        name = m.group(0).split('"')[3]
        if re.search(r"(?m)^\s*secret_data\s*=", body):
            out.append(f"R1 {path}: secret version '{name}' uses secret_data (lands in state); use secret_data_wo + secret_data_wo_version")
        if not re.search(r"(?m)^\s*secret_data_wo\s*=", body) or not re.search(r"(?m)^\s*secret_data_wo_version\s*=", body):
            out.append(f"R1 {path}: secret version '{name}' must set secret_data_wo and secret_data_wo_version")
    for m in re.finditer(r'resource\s+"random_password"\s+"([^"]+)"', code):
        out.append(f"R2 {path}: resource random_password.{m.group(1)} stores the value in state; use ephemeral \"random_password\"")
    for m, body in blocks(code, r'variable\s+"([^"]+)"\s*\{'):
        vname = re.search(r'"([^"]+)"', m.group(0)).group(1)
        if SECRETISH.search(vname) and not vname.endswith(EXEMPT_SUFFIX):
            if not re.search(r"(?m)^\s*ephemeral\s*=\s*true", body):
                out.append(f"R3 {path}: variable '{vname}' looks secret but is not ephemeral = true")
    for args in call_args(code, "templatefile"):
        bad = re.search(r"var\.\w*password\w*(?<!_version)|random_password|ephemeral\.|\.result\b|secret_data", args)
        for line in args.splitlines():
            km = re.match(r"\s*(\w*password\w*)\s*=", line)
            if km and not km.group(1).endswith(EXEMPT_SUFFIX):
                bad = km
        if bad:
            out.append(f"R4 {path}: templatefile() receives a password value ({bad.group(0).strip()!r}); the VM must fetch it from Secret Manager at boot")
    return out


def check_script(path, text):
    out = []
    for m in re.finditer(r"(?<!\$)\$\{(\w*password\w*)\}", text, re.I):
        if not m.group(1).lower().endswith(EXEMPT_SUFFIX):
            out.append(f"R5 {path}: template interpolates password value ${{{m.group(1)}}}")
    return out


def main(root):
    root = pathlib.Path(root)
    problems = []
    for p in sorted(root.rglob("*")):
        if not p.is_file() or any(x in p.relative_to(root).parts for x in (".git", ".terraform", "fixtures")):
            continue
        if p.suffix == ".tf":
            problems += check_tf(p, p.read_text(errors="replace"))
        elif p.suffix in (".sh", ".tpl", ".tftpl") and "terraform" in p.parts:
            problems += check_script(p, p.read_text(errors="replace"))
    for line in problems:
        print(line)
    print(f"{len(problems)} secrets-out-of-state violation(s)")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else "."))
