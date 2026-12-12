#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Optional compiled acceptance, using the same exact stock fixtures as CUE."""
from pathlib import Path
import hashlib
import os
import re
import stat
import subprocess
import sys

binary, data, templates = map(Path, sys.argv[1:4])
out = data / "host-effects"
out.mkdir(mode=0o700)
target = "cue-local-rust-attribute-namespace"


def inventory():
    nodes = {}
    for p in sorted(out.rglob("*")):
        st = p.lstat()
        payload = (os.readlink(p) if stat.S_ISLNK(st.st_mode) else
                   p.read_bytes() if stat.S_ISREG(st.st_mode) else None)
        nodes[str(p.relative_to(out))] = st.st_ino, st.st_mode, payload
    return nodes


def call(src, dst, *opts, prefix=(), selected=target, cwd=data):
    return subprocess.run([binary, "--quiet", *prefix, "registry", "generate", "--v2",
                           "--skip-policies", "--cue-file", src, selected, dst, *opts],
                          cwd=cwd, capture_output=True, timeout=30, check=False)


def deny(label, source, output, *options, reason, **kw):
    before = inventory()
    result = call(source, output, *options, **kw)
    # The reason is a semantic substring; ANSI presentation can wrap it
    # across terminal continuations. Leave exit/output/effect checks exact.
    message = re.sub(rb"\n[ \t]*\xe2\x94\x82[ \t]*", b" ", result.stderr)
    assert result.returncode != 0 and not result.stdout and reason in message, (label, result)
    assert before == inventory(), label
    print(f"compiled refusal with unchanged output tree: {label}")


if sys.platform != "linux":
    deny("unsupported host", data / "client.cue", out / "unused", "-D", "namespace=client",
         reason=b"Linux atomic no-replace")
    raise SystemExit(0)

for ns in ("client", "server"):
    source = data / f"{ns}.cue"
    dest = out / ns
    before = inventory()
    actual = call(source, dest, "-D", f"namespace={ns}")
    assert actual.returncode == 0 and not (actual.stdout or actual.stderr), actual
    after = inventory()
    artifact_rel = f"{ns}/attributes/{ns}.rs"
    assert set(after) - set(before) == {ns, f"{ns}/attributes", artifact_rel}
    assert all(after[p] == info for p, info in before.items())
    assert stat.S_IMODE((dest / "attributes").stat().st_mode) == 0o700
    assert stat.S_IMODE(dest.stat().st_mode) == 0o700
    artifact = out / artifact_rel
    want = data / f"stock-{ns}/attributes/{ns}.rs"
    assert artifact.read_bytes() == want.read_bytes()
    print(f"compiled exact {artifact_rel}: {hashlib.sha256(artifact.read_bytes()).hexdigest()}")
    deny(f"{ns} repeat", source, dest, "-D", f"namespace={ns}", reason=b"output already exists")

source = data / "client.cue"
unused = out / "unused"
for bad in ("exception", "true", "../server"):
    deny(f"bad enum {bad}", source, unused, "-D", f"namespace={bad}",
         reason=b"namespace must be client, server, or error")
for label, flags in [
    ("missing selection", []),
    ("duplicate selection", ["-D", "namespace=client", "-D", "namespace=client"]),
    ("extra key", ["-D", "namespace=client", "-D", "legacy=true"]),
]:
    deny(label, source, unused, *flags, reason=b"requires exactly one --param namespace")
for label, model, ns in [
    ("selected namespace mismatch", source, "server"),
    ("unsupported stock-positive enum", data / "error.cue", "client"),
    ("missing retained witness", data / "current-only.cue", "client"),
    ("forged retained example", data / "split-witness.cue", "client"),
]:
    deny(label, model, unused, "-D", f"namespace={ns}", reason=b"Diagnostic report")

# The opt-in namespace target must reject the same effective jq override
# that changes stock generation; never silently consume or clear it.
marker_dir = data / "effective-config"
marker_dir.mkdir()
(module := marker_dir / "override.jq").write_text(
    'def semconv_grouped_attributes($options): [{root_namespace:"modulemarker",attributes:[]}];\n'
)
(config := marker_dir / ".weaver.toml").write_text(f'[template]\njq_modules = ["{module.name}"]\n')
guard = b"does not accept project config"
deny("effective absolute project config", source, unused, "-D", "namespace=client",
     prefix=("--config", config), reason=guard)
deny("effective discovered project config, preserve existing child", source, out / "client",
     "-D", "namespace=client", cwd=marker_dir, reason=guard)
deny("custom templates", source, unused, "-D", "namespace=client", "--templates", templates,
     reason=guard)
deny("ordinary Rust target does not reroute", source, unused, "-D", "namespace=client",
     selected="rust", reason=b"CUE inputs require")
assert not unused.exists() and not list(out.rglob(".weaver-flat-*"))
