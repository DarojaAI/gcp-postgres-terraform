#!/usr/bin/env python3
"""Fail if Terraform in this repo could put a secret value into state, plan or VM metadata.

Rules (see docs/SECRETS-OUT-OF-STATE.md):
  R1  google_secret_manager_secret_version / google_secret_manager_regional_secret_version
      must not set `secret_data`; they must set `secret_data_wo` and `secret_data_wo_version`.
  R2  No `resource "random_password"` (use `ephemeral "random_password"`).
  R3  A variable whose name contains `password`/`secret`/`token`/`key` must be
      `ephemeral = true` (names ending in _version, _secret_id, _id, _name are exempt).
  R4  A templatefile() call must not receive a password value: no password variable,
      random_password, ephemeral reference, `.result`, secret data source, or a tainted local.
  R5  A template/script (.sh .tpl .tftpl .tmpl .yaml .yml .json .cfg .conf) must not
      interpolate a password value: `${something_password}` is rejected
      (`${db_password_secret_id}` is a reference, allowed). Applies to every such file under a
      `terraform` directory and to every file reached through file()/templatefile()/filebase64().
  R6  No data source that reads a secret VERSION (google_secret_manager_secret_version,
      ..._access, regional variants): the plaintext would be stored in state.
  R7  The `metadata` / `metadata_startup_script` attributes of instances and instance templates
      must not reference a password value by any route: direct reference, file(), format(),
      replace(), join(), locals (taint is followed through `locals`), or a secret data source.

Comments are stripped with a string/heredoc-aware scanner, so `//` or `#` inside a string
(URLs, colours, ...) can no longer hide the rest of a line from the checks.

Usage: check_secrets_out_of_state.py [root]   (exit 1 on any violation)
"""
import pathlib
import re
import sys

EXEMPT_SUFFIX = ("_version", "_secret_id", "_id", "_name", "_enabled", "_sa", "_email")
SECRETISH = re.compile(r"(password|secret|token|api_key|private_key)", re.I)
SECRET_VERSION_TYPES = r"google_secret_manager(?:_regional)?_secret_version(?:_access)?"
TEMPLATE_SUFFIXES = (".sh", ".tpl", ".tftpl", ".tmpl", ".yaml", ".yml", ".json", ".cfg", ".conf")
INSTANCE_TYPES = r"google_compute_(?:region_)?instance(?:_template)?"
INSTANCE_ATTRS = ("metadata", "metadata_startup_script")


# --------------------------------------------------------------------------- scanning helpers
def blocks(text, header_re):
    """Yield (header_match, body) for each brace-balanced block starting at header_re."""
    for m in re.finditer(header_re, text):
        i = text.index("{", m.start())
        j = _match(text, i)
        if j is not None:
            yield m, text[i + 1 : j]


def _skip_string(text, i):
    """text[i] == '"'; return index just after the closing quote (handles escapes and ${...})."""
    j = i + 1
    while j < len(text):
        c = text[j]
        if c == "\\":
            j += 2
        elif text.startswith("$${", j) or text.startswith("%%{", j):
            j += 3
        elif text.startswith("${", j) or text.startswith("%{", j):
            j += 2
            depth = 1
            while j < len(text) and depth:
                if text[j] == '"':
                    j = _skip_string(text, j)
                    continue
                depth += text[j] == "{"
                depth -= text[j] == "}"
                j += 1
        elif c == '"':
            return j + 1
        else:
            j += 1
    return len(text)


HEREDOC = re.compile(r"<<-?([A-Za-z_]\w*)[ \t]*\n")


def _skip_heredoc(text, m):
    tag = m.group(1)
    pos = m.end()
    while pos < len(text):
        eol = text.find("\n", pos)
        eol = len(text) if eol == -1 else eol
        if text[pos:eol].strip() == tag:
            return eol
        pos = eol + 1
    return len(text)


def _match(text, i):
    """text[i] is an opening ( [ {; return the index of its matching closer, string-aware."""
    pairs = {"(": ")", "[": "]", "{": "}"}
    stack = [pairs[text[i]]]
    j = i + 1
    while j < len(text) and stack:
        c = text[j]
        if c == '"':
            j = _skip_string(text, j)
            continue
        m = HEREDOC.match(text, j) if text.startswith("<<", j) else None
        if m:
            j = _skip_heredoc(text, m)
            continue
        if c in pairs:
            stack.append(pairs[c])
        elif c == stack[-1]:
            stack.pop()
        j += 1
    return j - 1 if not stack else None


def strip_comments(text):
    """Remove #, // and /* */ comments but never touch strings or heredoc bodies."""
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if c == '"':
            j = _skip_string(text, i)
            out.append(text[i:j])
            i = j
        elif text.startswith("<<", i) and HEREDOC.match(text, i):
            m = HEREDOC.match(text, i)
            j = _skip_heredoc(text, m)
            out.append(text[i:j])
            i = j
        elif c == "#" or text.startswith("//", i):
            while i < n and text[i] != "\n":
                i += 1
        elif text.startswith("/*", i):
            k = text.find("*/", i + 2)
            i = n if k == -1 else k + 2
        else:
            out.append(c)
            i += 1
    return "".join(out)


def call_args(text, name):
    """Yield the argument text of each balanced `name(...)` call."""
    for m in re.finditer(r"(?<![\w.])" + re.escape(name) + r"\(", text):
        j = _match(text, m.end() - 1)
        if j is not None:
            yield text[m.end() : j]


def attributes(body):
    """Yield (name, expression_text) for top-level `name = expr` attributes in a block body."""
    pos, n = 0, len(body)
    depth = 0
    while pos < n:
        m = re.compile(r"(?m)^[ \t]*([A-Za-z_][\w-]*)[ \t]*=(?!=)").search(body, pos)
        if not m:
            return
        # skip matches nested deeper than top level
        prefix = body[:m.start()]
        depth = _depth_at(prefix)
        if depth:
            pos = m.end()
            continue
        j = m.end()
        while j < n and body[j] in " \t":
            j += 1
        expr_start = j
        while j < n:
            c = body[j]
            if c == '"':
                j = _skip_string(body, j)
                continue
            hm = HEREDOC.match(body, j) if body.startswith("<<", j) else None
            if hm:
                j = _skip_heredoc(body, hm)
                continue
            if c in "([{":
                k = _match(body, j)
                j = n if k is None else k + 1
                continue
            if c == "\n":
                break
            j += 1
        yield m.group(1), body[expr_start:j]
        pos = j


def _depth_at(prefix):
    depth, j = 0, 0
    while j < len(prefix):
        c = prefix[j]
        if c == '"':
            j = _skip_string(prefix, j)
            continue
        hm = HEREDOC.match(prefix, j) if prefix.startswith("<<", j) else None
        if hm:
            j = _skip_heredoc(prefix, hm)
            continue
        depth += c in "{(["
        depth -= c in "})]"
        j += 1
    return depth


# --------------------------------------------------------------------------- taint
def tainted_patterns(expr, tainted_locals=()):
    """Return the first secret-looking reference found in an expression, else None."""
    for m in re.finditer(r"\bvar\.(\w+)", expr):
        name = m.group(1)
        if SECRETISH.search(name) and not name.endswith(EXEMPT_SUFFIX):
            return m.group(0)
    for pat in (
        r"random_password",
        r"\bephemeral\.",
        r"\.result\b",
        r"\bsecret_data\w*",
        r"\bdata\." + SECRET_VERSION_TYPES,
        r"\b" + SECRET_VERSION_TYPES + r"\.\w+\.(?:secret_data\w*|payload)",
    ):
        m = re.search(pat, expr)
        if m:
            return m.group(0)
    for name in tainted_locals:
        m = re.search(r"\blocal\." + re.escape(name) + r"\b", expr)
        if m:
            return m.group(0)
    return None


def tainted_locals_of(code):
    exprs = {}
    for _, body in blocks(code, r"(?m)^locals\s*\{"):
        for name, expr in attributes(body):
            exprs[name] = expr
    tainted = set()
    changed = True
    while changed:
        changed = False
        for name, expr in exprs.items():
            if name not in tainted and tainted_patterns(expr, tainted):
                tainted.add(name)
                changed = True
    return tainted


PATH_LITERAL = re.compile(r'"((?:\$\{path\.(?:module|root|cwd)\}/)?[^"${}]+\.[A-Za-z0-9]+)"')


def referenced_files(tf_path, expr):
    """Best-effort: files named by file()/templatefile()/filebase64() in an expression."""
    found = []
    for fn in ("file", "templatefile", "filebase64"):
        for args in call_args(expr, fn):
            m = PATH_LITERAL.search(args)
            if m:
                rel = re.sub(r"^\$\{path\.\w+\}/", "", m.group(1))
                for base in (tf_path.parent, tf_path.parent.parent):
                    cand = (base / rel)
                    if cand.is_file():
                        found.append(cand)
                        break
    return found


# --------------------------------------------------------------------------- checks
def check_tf(path, text):
    out = []
    code = strip_comments(text)
    tl = tainted_locals_of(code)
    for m, body in blocks(code, r'resource\s+"google_secret_manager(?:_regional)?_secret_version"\s+"[^"]+"\s*\{'):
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
        bad = tainted_patterns(args, tl)
        for line in args.splitlines():
            km = re.match(r"\s*(\w*password\w*)\s*=", line)
            if km and not km.group(1).endswith(EXEMPT_SUFFIX):
                bad = km.group(1)
        if bad:
            out.append(f"R4 {path}: templatefile() receives a password value ({str(bad).strip()!r}); the VM must fetch it from Secret Manager at boot")
    for m in re.finditer(r'\bdata\s+"(' + SECRET_VERSION_TYPES + r')"\s+"([^"]+)"', code):
        out.append(f"R6 {path}: data.{m.group(1)}.{m.group(2)} reads a secret value into state; fetch it at runtime instead")
    for m, body in blocks(code, r'resource\s+"' + INSTANCE_TYPES + r'"\s+"([^"]+)"\s*\{'):
        rname = m.group(0).split('"')[3]
        for attr, expr in attributes(body):
            if attr in INSTANCE_ATTRS:
                bad = tainted_patterns(expr, tl)
                if bad:
                    out.append(f"R7 {path}: {attr} of instance '{rname}' references a password value ({bad!r}); it would be readable in VM metadata and state")
    # files reached through file()/templatefile()/filebase64() anywhere in this file
    for fpath in referenced_files(path, code):
        out += check_script(fpath, fpath.read_text(errors="replace"))
    return out


def check_script(path, text):
    out = []
    for m in re.finditer(r"(?<!\$)\$\{(\w*password\w*)\}", text, re.I):
        if not m.group(1).lower().endswith(EXEMPT_SUFFIX):
            out.append(f"R5 {path}: template interpolates password value ${{{m.group(1)}}}")
    return out


def main(root):
    root = pathlib.Path(root)
    problems, seen = [], set()
    for p in sorted(root.rglob("*")):
        if not p.is_file() or any(x in p.relative_to(root).parts for x in (".git", ".terraform", "fixtures")):
            continue
        if p.suffix == ".tf":
            problems += check_tf(p, p.read_text(errors="replace"))
        elif p.suffix in TEMPLATE_SUFFIXES and "terraform" in p.parts:
            problems += check_script(p, p.read_text(errors="replace"))
    for line in problems:
        if line not in seen:
            seen.add(line)
            print(line)
    print(f"{len(seen)} secrets-out-of-state violation(s)")
    return 1 if seen else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else "."))
