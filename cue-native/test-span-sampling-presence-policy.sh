#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")"
exec python3 - <<'PYTHON'
import json
import os
import runpy
import subprocess as sp
from tempfile import TemporaryDirectory
from pathlib import Path
HERE=Path.cwd()
g = runpy.run_path('staged-dependency-payload-oracle.py')
import shutil
case = g['AUTHORED']
with TemporaryDirectory(prefix='weaver-span-sampling-policy-') as temp:
    work = Path(temp)
    (work/'data').mkdir(parents=True)
    (work/'weaver.toml').touch()
    fixture=work/'data'/case
    shutil.copytree(g['SOURCE']/case, fixture)
    def append(rel,data):
        with (fixture/rel/'semconv.yaml').open('a') as out: out.write(data+'\n')
    append("registry_a", "  spans:\n    - c.moving.span")
    append("registry_c_v1_1", """\nspans:
  - type: c.moving.span
    kind: client
    brief: Old offered span
    stability: stable
    name: {note: "old"}
    attributes:
      - {ref: c.attr1, requirement_level: required}""")
    append("registry_c_v1_2", """  - type: c.moving.span
    kind: client
    brief: Winner after compatible update
    stability: stable
    name: {note: "selected"}
    requirement_level: opt_in
    attributes:
      - {ref: c.attr2, sampling_relevant: true}
      - {ref: c.attr1, requirement_level: required}
      - {ref: c.attr3, sampling_relevant: false}""")
    # c.attr3 isn't in stock fixture; add it to provider's existing attributes.
    f=fixture/'registry_c_v1_2/semconv.yaml'
    s=f.read_text()
    s=s.replace('attributes:\n','attributes:\n  - {key: c.attr3, type: string, stability: stable, brief: Sampling false.}\n',1)
    f.write_text(s)
    auth=fixture/'main/registry'
    manifest,model=auth/'registry_manifest.yaml',auth/'semconv.yaml'
    model.write_text("file_format: definition/2\nimports:\n  spans:\n    - c.moving.span\n")
    stock = g["executable"](os.environ.get("WEAVER", "weaver"))
    cue = g["executable"](os.environ.get("CUE", "cue"))
    assert g["file_sha"](stock) == g["LOCK"]["STOCK"], "not pinned stock"
    assert sp.check_output([cue, "version"], text=True).splitlines()[0] == "cue version v0.17.1"
    paths=[work/p for p in g['PROVIDERS'][case]]
    for source,dest in zip(g['PROVIDERS'][case],paths):g['independently_package'](stock,cue,work,case,source,dest)
    g['independently_package'](stock,cue,work,case,'main/registry',work/'stock-root')

    # Capture the concrete CUE host handoff used by the unchanged publisher.
    # Ordinary subprocesses execute the pinned CUE binary unchanged.
    wrapper = work / "cue-wrapper"
    wrapper.write_text("""#!/bin/sh
set -eu
for arg in "$@"; do
    if [ "$arg" = "stagedPublicationSeed" ]; then
        "$REAL_CUE" "$@" >"$CAPTURED_SEED"
        cat "$CAPTURED_SEED"
        exit
    fi
done
exec "$REAL_CUE" "$@"
""")
    wrapper.chmod(0o700)
    seed = work / "seed.json"
    env = dict(os.environ, CUE=str(wrapper), REAL_CUE=str(cue), CAPTURED_SEED=str(seed))
    sp.run([HERE / "package-staged-span.sh", work / "native-root", manifest, model, *paths],
           cwd=work, env=env, check=True, timeout=45)
    canonical = work / "canonical.cue"
    canonical.write_text(
        "package registry\n_stagedPublication: " + seed.read_text()
        + "\npublication: _stagedPublication.publication"
        + "\n_verifiedStagedSpanImport: _stagedPublication.verified\n"
    )
    def decode(path):
        return g["decode"](cue, path)
    for file in ("manifest.yaml", "resolved.yaml"):
        assert decode(work / "native-root" / file) == decode(work / "stock-root" / file)
    wire = decode(work / "native-root" / "resolved.yaml")
    span = next(row for row in wire["registry"]["spans"] if row["type"] == "c.moving.span")
    owner = "https://example.com/c/1.2.0"
    assert wire["dependencies"][span["provenance"]["source"]] == owner
    bindings = {wire["attribute_catalog"][row["base"]]["key"]: row for row in span["attributes"]}
    assert "sampling_relevant" not in bindings["c.attr1"]
    assert bindings["c.attr2"]["sampling_relevant"] is True
    assert bindings["c.attr3"]["sampling_relevant"] is False

    def rule(attr, state, *, provider=owner, span_type="c.moving.span"):
        return {
            "select": {"kind": "span_sampling", "span_type": span_type, "attribute": attr,
                       "owner": provider, "state": state},
            "diagnostic": {"level": "violation", "message": "Sampling contract."},
        }
    states = ("absent", "explicit_true", "explicit_false")
    rules = {f"attr{i}_{state}": rule(f"c.attr{i}", state)
             for i in (1, 2, 3) for state in states}
    rules.update({
        "unbound": rule("c.not_bound", "absent"),
        "wrong_span": rule("c.attr1", "absent", span_type="c.not_offered"),
        "older_owner": rule("c.attr1", "absent", provider="https://example.com/c/1.1.0"),
    })
    policy_file = work / "policy.cue"
    def put_rules(path, rules):
        path.write_text("package registry\npackagePolicy: rules: " + json.dumps(rules))
    put_rules(policy_file, rules)
    # Same process boundary as the opt-in Rust path: normalize independently
    # with no canonical files or module registry, then attach concrete policy data.
    def normalize(source, target):
        normalized = sp.check_output(
            [cue, "export", "--out", "json", source], cwd=work, timeout=20,
            env=dict(os.environ, CUE_REGISTRY="none", CUE_CACHE_DIR=str(work / "standalone-cache")),
        )
        decoded = json.loads(normalized)
        if (not isinstance(decoded, dict) or set(decoded) != {"packagePolicy"}
                or not isinstance(decoded["packagePolicy"], dict)):
            raise ValueError("expected only the packagePolicy object")
        target.write_bytes(b"package registry\n" + normalized)
    normalized = work / "normalized.cue"
    normalize(policy_file, normalized)
    inputs = [HERE / (module + ".cue") for module in ("registry", "materialized", "package-policy")]
    inputs += [canonical, normalized]
    sp.run([cue, "vet", "-c", *inputs], check=True, timeout=20)
    findings = json.loads(sp.check_output([cue, "export", *inputs, "-e", "packageFindings"], timeout=20))
    assert findings == [
        {"id": f"attr{i}_{state}", "level": "violation", "message": "Sampling contract.",
         "signal_type": "span", "signal_name": "c.moving.span",
         "context": {"attr": f"c.attr{i}", "owner": owner, "sampling_state": state}}
        for i, state in enumerate(states, 1)
    ], findings
    for bad_state in ("false", None):
        bad = work / "bad.cue"
        put_rules(bad, {"bad": rule("c.attr1", bad_state)})
        assert sp.run([cue, "vet", "-c", *inputs, bad], capture_output=True, timeout=20).returncode != 0
    conflict = work / "conflict.cue"
    put_rules(conflict, {"attr1_absent": rule("c.attr1", "explicit_false")})
    assert sp.run([cue, "vet", "-c", *inputs, conflict], capture_output=True, timeout=20).returncode != 0
    foreign = work / "foreign.cue"
    foreign.write_text(policy_file.read_text() + '\npublication: schema_url: "https://example.com/wrong/1.0.0"\n')
    try:
        normalize(foreign, work / "bad-normalized.cue")
        raise AssertionError("foreign root unexpectedly crossed the standalone-data boundary")
    except ValueError:
        pass
    # Even unexported expressions must not be attached as source to the
    # canonical graph. This would contradict the verified host seed.
    hidden = work / "hidden.cue"
    hidden.write_text(policy_file.read_text() + '\n_stagedPublication: 0\n')
    safe = work / "safe.cue"
    normalize(hidden, safe)
    assert safe.read_bytes() == normalized.read_bytes()

    if binary := os.environ.get("WEAVER_CLI"):
        candidate = g["executable"](binary)
        request = work / "span-request.json"
        request.write_text(json.dumps({
            "root_manifest": str(manifest.relative_to(work)),
            "root_definition": str(model.relative_to(work)),
            "providers": [
                {"manifest": str((pair / "manifest.yaml").relative_to(work)),
                 "wire": str((pair / "resolved.yaml").relative_to(work))}
                for pair in paths
            ],
        }))
        env = dict(os.environ, PATH=str(cue.parent) + os.pathsep + os.environ["PATH"])
        def publish(target, *flags, expected=0):
            result = sp.run([
                candidate, "--quiet", "--config", "weaver.toml", "registry", "package",
                "--v2", "--staged-span-request", request, "--resolved-registry-uri", "resolved.yaml",
                "--diagnostic-format", "json", "--diagnostic-stdout", "-o", target, *flags,
            ], cwd=work, env=env, timeout=45, capture_output=True)
            assert result.returncode == expected, result
            return result.stdout + result.stderr

        allowed = work / "allowed.cue"
        put_rules(allowed, {"old_owner": rules["older_owner"]})
        published = work / "published"
        publish(published, "--cue-policy-file", allowed)
        publish(work / "skipped", "--skip-policies")
        for file in ("manifest.yaml", "resolved.yaml"):
            assert decode(published / file) == decode(work / "stock-root" / file)
            assert (published / file).read_bytes() == (work / "skipped" / file).read_bytes()

        target = work / "do-not-create" / "package"
        info = publish(target, "--cue-policy-file", policy_file, expected=1)
        assert all(row["id"].encode() in info for row in findings)
        assert b"attr2_absent" not in info
        assert b"requires --skip-policies" in publish(target, expected=1)
        assert b"not both" in publish(target, "--skip-policies", "--cue-policy-file", allowed, expected=1)
        assert b"expected only the packagePolicy object" in publish(
            target, "--cue-policy-file", foreign, expected=1)
        assert not target.parent.exists()
        before = {file.name: file.read_bytes() for file in published.iterdir()}
        publish(published, "--cue-policy-file", policy_file, expected=1)
        assert before == {file.name: file.read_bytes() for file in published.iterdir()}

PYTHON
