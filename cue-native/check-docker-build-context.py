#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Offline check of checked-in literal Rust includes in the Docker build stage."""
import argparse
import os
from pathlib import Path, PurePosixPath
import posixpath
import re
import shlex
import subprocess
import sys

INCLUDE = re.compile(r'\binclude_(?:str|bytes)!\s*\(\s*"([^"\\]+)"')
MACRO = re.compile(r"\binclude_(?:str|bytes)!\s*\(")


def require(condition, detail):
    if not condition:
        raise ValueError(detail)


def staged_copies(dockerfile):
    copies = []
    builder = built = False
    for raw in dockerfile.read_text().splitlines():
        line = raw.strip()
        operation = line.split(None, 1)[0].upper() if line else ""
        if operation == "FROM":
            if builder:
                break
            tokens = shlex.split(line, comments=True)
            builder = [token.lower() for token in tokens[-2:]] == ["as", "weaver-build"]
        if not builder:
            continue
        if line == "RUN ./cross-arch-build.sh":
            built = True
            break
        if operation != "COPY":
            continue
        require(not any(c in raw for c in "[]\\"), f"unsupported builder COPY form: {raw}")
        tokens = shlex.split(line, comments=True)
        require(len(tokens) >= 3,
                f"unsupported builder COPY form: {raw}")
        destination = PurePosixPath(tokens[-1])
        require(destination.is_absolute() and ".." not in destination.parts,
                f"unsupported builder COPY destination: {raw}")
        if len(tokens) > 3:
            require(tokens[-1].endswith("/"), f"multiple sources need a directory: {raw}")
        for name in tokens[1:-1]:
            require(not name.startswith("-") and
                    not any(c in name for c in "*?$") and not PurePosixPath(name).is_absolute(),
                    f"unsupported builder COPY source: {raw}")
            source = PurePosixPath(name)
            require(".." not in source.parts, f"builder COPY source escapes context: {raw}")
            copies.append((source, destination, tokens[-1].endswith("/")))
    require(built and copies, "expected weaver-build COPY instructions before cross-arch-build.sh")
    return copies


def ignore_regex(path):
    # Deliberately scope the checker to the repository's positive literal and
    # glob ignores. A changed syntax requires an explicit audit, not a guessed pass.
    rules = []
    if not path.exists():
        return rules
    for raw in path.read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        require(not line.startswith("!") and not any(c in line for c in "[]\\"),
                f"unsupported dockerignore rule: {raw}")
        line = line.strip("/")
        require(line and ".." not in PurePosixPath(line).parts,
                f"unsupported dockerignore path: {raw}")
        tokens = re.split(r"(\*\*/|\*\*|\*|\?)", line)
        expansion = {"**/": "(?:.*/)?", "**": ".*", "*": "[^/]*", "?": "[^/]"}
        rules.append(re.compile("".join(expansion.get(t, re.escape(t)) for t in tokens)))
    return rules


def included(path, ignores):
    for ancestor in (path, *path.parents):
        if any(rule.fullmatch(ancestor.as_posix()) for rule in ignores):
            return False
    return True


def copy_inputs_at(root, target, copies, ignores):
    # Later instructions win only when they supply that particular file.
    for source, destination, trailing_slash in reversed(copies):
        src = root / source
        if src.is_dir():
            if not target.is_relative_to(destination):
                continue
            incoming = source / target.relative_to(destination)
        else:
            effective = destination / source.name if trailing_slash else destination
            if target != effective:
                continue
            incoming = source
        file = root / incoming
        if file.is_file() and included(incoming, ignores):
            return incoming
    return None


def verify(root, dockerfile, ignore):
    tracked = {
        PurePosixPath(os.fsdecode(name))
        for name in subprocess.check_output(["git", "-C", root, "ls-files", "-z"]).split(b"\0")
        if name
    }
    copies = staged_copies(dockerfile)
    ignores = ignore_regex(ignore)
    missing = []
    embeds = set()
    uses = 0
    for source in sorted(tracked):
        if source.suffix != ".rs" or (source != PurePosixPath("build.rs")
                and source.parts[0] not in {"src", "crates", "tests"}):
            continue
        text = (root / source).read_text()
        matches = list(INCLUDE.finditer(text))
        require(len(matches) == len(MACRO.findall(text)),
                f"{source}: unsupported nonliteral include; audit the Docker context")
        if not matches:
            continue
        build_source = PurePosixPath("/build") / source
        if copy_inputs_at(root, build_source, copies, ignores) != source:
            missing.append(f"{source}: Rust source not staged at {build_source}")
        for match in matches:
            uses += 1
            literal = PurePosixPath(match.group(1))
            line = text.count("\n", 0, match.start()) + 1
            require(not literal.is_absolute(), f"{source}:{line}: absolute include unsupported")
            dependency = PurePosixPath(posixpath.normpath(str(source.parent / literal)))
            file = root / dependency
            if dependency not in tracked or not file.is_file() or file.is_symlink():
                missing.append(f"{source}:{line}: {dependency} is not a checked-in regular input")
                continue
            embeds.add(dependency)
            required = PurePosixPath("/build") / dependency
            supplied = copy_inputs_at(root, required, copies, ignores)
            if supplied != dependency:
                missing.append(f"{source}:{line}: {dependency} not staged at {required} (actual: {supplied})")
    require(uses > 0, "no known Rust include dependencies found")
    require(not missing, "Docker build-context contract failed:\n" + "\n".join(missing))
    print(f"Docker weaver-build context contains {len(embeds)} checked-in literal files ({uses} Rust includes).")


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    cli.add_argument("--dockerfile", type=Path)
    cli.add_argument("--ignore-file", type=Path)
    args = cli.parse_args()
    root = args.root.resolve(strict=True)
    dockerfile = args.dockerfile or root / "Dockerfile"
    specific_ignore = Path(str(dockerfile) + ".dockerignore")
    ignore = args.ignore_file or (specific_ignore if specific_ignore.exists() else root / ".dockerignore")
    try:
        verify(root, dockerfile, ignore)
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        print(exc, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
