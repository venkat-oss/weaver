#!/bin/sh
# SPDX-License-Identifier: Apache-2.0
set -eu
cd "$(dirname "$0")/.."
exec python3 - "$@" <<'PY'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

assert sys.argv[1:] in ([], ["--oracle-only"])
oracle_only = len(sys.argv) == 2
stock = Path(shutil.which(os.environ.get("WEAVER", "weaver"))).resolve(strict=True)
candidate = None if oracle_only else Path(os.environ["WEAVER_CLI"]).resolve(strict=True)
cue = Path(shutil.which(os.environ.get("CUE", "cue"))).resolve(strict=True)
repo = Path.cwd()
fixture = repo / "cue-native/testdata/live-advice-namespace"
assert subprocess.check_output([stock, "--version"], text=True).strip() == "weaver 0.29.0"
env = {**os.environ, "CUE_REGISTRY": "none", "NO_COLOR": "1"}
identifier = "org_restricted_attribute"
message = "Attribute 'lab.active' is restricted by the lab policy."
rule = 'package organization\nliveAdvicePolicy: forbidden: "lab.active": ' + json.dumps(message) + "\n"

with TemporaryDirectory(prefix="weaver-live-organization-") as path:
    root = Path(path)
    settings = root / "config.toml"
    settings.write_text((fixture / "matcher.toml").read_text() + """
[[live-check.finding_filters]]
exclude = ["extends_namespace", "missing_attribute", "illegal_namespace", "invalid_format"]
""")
    filtered_config = root / "filtered.toml"
    filtered_config.write_text(settings.read_text() + f"""
[[live-check.finding_filters]]
exclude = ["{identifier}"]
""")
    sample_file = root / "samples.json"
    sample_file.write_text("""[
 {"span":{"name":"advise-first","kind":"internal","attributes":[{"name":"lab.active","value":"first"},{"name":"lab.active","value":"second"},{"name":"other.novel","value":"allowed"}]}},
 {"span":{"name":"advise-second","kind":"internal","attributes":[{"name":"lab.active","value":"third"}]}}
]
""")
    rego = root / "policy.rego"
    rego.write_text(f"""package live_check_advice
import rego.v1
deny contains {{
  "id": "{identifier}",
  "level": "violation",
  "message": {json.dumps(message)},
  "context": {{"attribute_key": "lab.active"}},
}} if {{
  input.sample.attribute.name == "lab.active"
}}
""")
    policy = root / "policy.cue"
    policy.write_text(rule)
    contract = repo / "cue-native/live-organization-policy-config.cue"
    staged = subprocess.check_output([cue, "export", contract, policy], cwd=root, env=env, timeout=15)
    assert json.loads(staged) == {"liveAdvicePolicy": {"forbidden": {"lab.active": message}}}
    bad_key = root / "bad-key.cue"
    bad_key.write_text(rule.replace("lab.active", "Bad-Key"))
    malformed = subprocess.run([cue, "export", contract, bad_key], cwd=root, env=env,
                               capture_output=True, timeout=15)
    assert malformed.returncode == 1 and not malformed.stdout and b"field not allowed" in malformed.stderr
    remote_import = root / "remote-import.cue"
    remote_import.write_text('package organization\nimport "example.invalid/org/advice"\nliveAdvicePolicy: advice.policy\n')
    refused_import = subprocess.run([cue, "export", contract, remote_import], cwd=root, env=env,
                                   capture_output=True, timeout=15)
    assert refused_import.returncode == 1 and not refused_import.stdout and b"import failed" in refused_import.stderr

    projection_input = root / "projection-input.cue"
    projection_input.write_text("package registry\n_orgAdviceDefinition: " + staged.decode()
                                + '\n_liveAdviceAttributeKeys: {"lab.active": true, "other.novel": true}\n')
    by_key = json.loads(subprocess.check_output(
        [cue, "export", repo / "cue-native/registry.cue", repo / "cue-native/live-advice.cue",
         repo / "cue-native/live-organization-policy.cue", projection_input,
         "-e", "organizationAdviceByAttribute"], cwd=root, env=env, timeout=15))
    assert set(by_key) == {"lab.active", "other.novel"}

    def run(binary, *args, config=settings, input_source=sample_file, child_env=env):
        return subprocess.run(
            [binary, "--quiet", "--config", config, "registry", "live-check", "--v2",
             "--skip-policies", "--input-source", input_source, "--input-format", "json",
             "--format", "json", "--diagnostic-format", "json", *args],
            cwd=root, env=child_env, capture_output=True, timeout=30,
        )

    def observations(result):
        text = result.stdout.decode().lstrip()
        records = []
        while text:
            row, offset = json.JSONDecoder().raw_decode(text)
            records.append(row)
            text = text[offset:].lstrip()
        rows = []
        for record in records[:-1]:
            span = record["span"]
            for attribute in span["attributes"]:
                findings = attribute["live_check_result"]["all_advice"]
                rows.append((span["name"], attribute["name"], attribute["value"],
                             sorted(findings, key=lambda f: (f["id"], f["message"]))))
        return rows, records[-1]["advice_type_counts"]

    stock_input = ("-r", fixture / "registry", "--advice-policies", rego)
    expected = run(stock, *stock_input)
    assert expected.returncode == 1, expected
    rows, counts = observations(expected)
    assert [(s, k, v) for s, k, v, _ in rows] == [
        ("advise-first", "lab.active", "first"),
        ("advise-first", "lab.active", "second"),
        ("advise-first", "other.novel", "allowed"),
        ("advise-second", "lab.active", "third"),
    ]
    assert counts == {identifier: 3, "unexpected_attribute": 4}
    for signal, key, _, findings in rows:
        assert [f for f in findings if f["id"] == identifier] == [
            {**f, "type": "PolicyFinding", "signal_type": "span", "signal_name": signal}
            for f in by_key[key]
        ]
    stock_filtered = run(stock, *stock_input, config=filtered_config)
    assert stock_filtered.returncode == 0, stock_filtered

    # The documented order is observable end-to-end: first applicable
    # severity override, then filtering, then the failure threshold.
    before_filter = '''
[[live-check.finding_filters]]
signal_type = "span"
sample_names = ["lab.*"]
min_level = "violation"
'''
    scoped_demote = f'''
[[live-check.finding_level_overrides]]
ids = ["{identifier}"]
signal_type = "span"
sample_names = ["lab.*"]
level = "improvement"
'''
    preserve = f'''
[[live-check.finding_level_overrides]]
ids = ["{identifier}"]
level = "violation"
'''
    stock_unused_policy = root / "unused.rego"
    stock_unused_policy.write_text(rego.read_text().replace('== "lab.active"', '== "lab.unobserved"'))
    stock_unused = run(stock, "-r", fixture / "registry", "--advice-policies", stock_unused_policy)
    assert stock_unused.returncode == 0 and observations(stock_unused) == observations(stock_filtered), stock_unused
    order_cases = []
    for i, override_order in enumerate((scoped_demote + preserve, preserve + scoped_demote)):
        ordered = root / f"ordered-{i}.toml"
        ordered.write_text(settings.read_text() + before_filter + override_order)
        stock_ordered = run(stock, *stock_input, config=ordered)
        assert stock_ordered.returncode == i, stock_ordered
        ordered_rows, _ = observations(stock_ordered)
        assert bool(any(f["id"] == identifier for *_, findings in ordered_rows for f in findings)) == bool(i)
        order_cases.append((ordered, stock_ordered))

    if not oracle_only:
        model = root / "model.cue"
        imported = subprocess.check_output(
            [cue, "export", repo / "cue-native/registry.cue", repo / "cue-native/import-v2.cue",
             fixture / "registry/model.yaml", "-l", "source:", "-e", "registry"], cwd=root, env=env)
        model.write_text('package registry\npublication: schema_url: "https://test.example/advice/1.0.0"\n'
                         + "registry: " + imported.decode())
        cli = ("--cue-file", model, "--cue-live-policy-file", policy)
        actual = run(candidate, *cli)
        assert actual.returncode == 1 and not actual.stderr, actual
        assert observations(actual) == observations(expected)
        filtered = run(candidate, *cli, config=filtered_config)
        assert filtered.returncode == 0 and observations(filtered) == observations(stock_filtered), filtered
        unused = root / "unused.cue"
        unused.write_text(rule.replace('"lab.active"', '"lab.unobserved"'))
        unused_rule = run(candidate, "--cue-file", model, "--cue-live-policy-file", unused)
        assert unused_rule.returncode == 0 and observations(unused_rule) == observations(stock_unused), unused_rule

        for order_config, stock_ordered in order_cases:
            actual_ordered = run(candidate, *cli, config=order_config)
            assert actual_ordered.returncode == stock_ordered.returncode and not actual_ordered.stderr, actual_ordered
            assert observations(actual_ordered) == observations(stock_ordered)

        # Exercise every transport selector without contacting an endpoint.
        for transport in (("--emit-otlp-logs=true", "--otlp-logs-stdout=true"),
                          ("--otlp-logs-stdout=true",),
                          ("--otlp-logs-endpoint", "http://127.0.0.1:1")):
            blocked = run(candidate, *cli, *transport)
            assert blocked.returncode != 0 and not blocked.stdout, blocked
            assert b"CUE replay does not emit OTLP logs" in blocked.stderr, blocked

        injection = root / "injection.cue"
        injection.write_text(rule + "registry: {spans: {fake: true}}\n")
        empty = root / "empty.cue"
        empty.write_text("package organization\nliveAdvicePolicy: forbidden: {}\n")
        symlink = root / "link.cue"
        symlink.symlink_to(policy)
        invalid_late = root / "late.json"
        invalid_late.write_text('[{"span":{"name":"advise-first","kind":"internal"}},'
                                '{"attribute":{"name":"lab.active","value":"late"}}]')
        bad_json = root / "invalid.json"
        bad_json.write_text('[{"span":{"name":"advise-first","kind":"internal"}},')
        occupied = root / "existing"
        occupied.mkdir()
        sentinel = occupied / "live_check.json"
        sentinel.write_bytes(b"keep existing report\n")
        over_limit = root / "too-many.json"
        over_limit.write_text(json.dumps([{"span": {"name": "advise-one", "kind": "internal"}}] * 129))
        attr_limit = root / "too-many-attrs.json"
        attr_limit.write_text(json.dumps([{"span": {
            "name": "advise-one", "kind": "internal",
            "attributes": [{"name": "lab.active", "value": "x"}] * 33,
        }}]))
        input_link = root / "samples-link.json"
        input_link.symlink_to(sample_file)
        for src in (injection, empty, bad_key, symlink, remote_import):
            result = run(candidate, "--cue-file", model, "--cue-live-policy-file", src)
            assert result.returncode == 1 and not result.stdout, result
        for args, kwargs in (
            ((*cli, "--cue-skip-live-advice"), {}),
            ((*cli, "--cue-otlp-spans"), {}),
            ((*cli, "--advice-policies", rego), {}),
            ((*cli, "--output", occupied), {}),
            (cli, {"input_source": "otlp"}),
            (cli, {"input_source": invalid_late}),
            (cli, {"input_source": bad_json}),
            (cli, {"input_source": over_limit}),
            (cli, {"input_source": attr_limit}),
            (cli, {"input_source": input_link}),
            (cli, {"child_env": {**env, "PATH": str(root / "no-cue")}}),
        ):
            result = run(candidate, *args, **kwargs)
            assert result.returncode != 0 and not result.stdout, result
        assert list(occupied.iterdir()) == [sentinel] and sentinel.read_bytes() == b"keep existing report\n"

print("Pinned stock custom advice and isolated CUE decision rows verified." if oracle_only else
      "Explicit external CUE span replay matches stock custom findings, exact occurrences, filters and refusals.")
PY
