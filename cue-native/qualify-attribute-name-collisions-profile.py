#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Compare the complete normative finding objects for a bounded CUE profile."""
from collections import Counter
from hashlib import file_digest, sha256
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
PROF = HERE / "profiles/attribute-name-collisions.cue"
FIXTURE = HERE / "testdata/fixed-attribute-name-collisions/model.yaml"
PACKAGE_PIN = "40f160908195fe8042daeaddfdc6e7e2036aa986"
RULE_PIN = "7aab4dd3757d347fc39e96e5abd16da02b1f43f23952edc079abbf0de9d7b1ce"
PINS = (
    "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba",
    "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297",
)
NS = "naming_convention_attribute_namespace_collision"
CONST = "naming_convention_attribute_constant_collision"


def main(stock, cue, packages, *native):
    for executable, expected in zip((stock, cue), PINS, strict=True):
        with executable.open("rb") as f:
            assert file_digest(f, "sha256").hexdigest() == expected
    assert len({b.stat().st_ino for b in (stock, *native)}) == len(native) + 1
    rule = subprocess.check_output([
        "git", "-C", packages, "show",
        PACKAGE_PIN + ":policies/check/naming_conventions/attribute_name_collisions.rego",
    ])
    assert sha256(rule).hexdigest() == RULE_PIN
    source = FIXTURE.read_text()
    with tempfile.TemporaryDirectory(prefix="weaver-attribute-policy-") as temp:
        root = Path(temp)
        env = {k: v for k, v in os.environ.items() if not k.startswith("WEAVER_")}
        env.update(HOME=temp, NO_COLOR="1", CUE_REGISTRY="none",
                   PATH=f"{cue.parent}:{env['PATH']}", GOMAXPROCS="2", GOMEMLIMIT="400MiB")
        cfg = root / "empty.toml"
        cfg.touch()
        rules = root / "policies"
        rules.mkdir()
        (rules / "attribute_name_collisions.rego").write_bytes(rule)
        authored = root / "authored"
        authored.mkdir()
        stock_input = authored / "model.yaml"
        local = root / "current.cue"
        bound = root / "source_bound.cue"
        bound.write_text("package registry\n_verifiedStagedPublicGroupImports: []\n")
        core = [HERE / f"{f}.cue" for f in ("registry", "materialized", "package-policy")]
        report = {}

        def run(*args):
            return subprocess.run(args, cwd=root, env=env, timeout=30, capture_output=True)

        def check(binary, *args):
            return run(binary, "--quiet", "--config", cfg, "registry", "check",
                       "--v2", "--diagnostic-format", "json", *args)

        def model(text):
            stock_input.write_text(text)
            result = run(cue, "export", HERE/"registry.cue", HERE/"import-v2.cue",
                         stock_input, "-l", "source:", "-e", "registry")
            assert result.returncode == 0, result
            local.write_bytes(b"package registry\nregistry: " + result.stdout)

        def sort(rows):
            return sorted(rows, key=lambda row: json.dumps(row, sort_keys=True))

        def findings(result, status):
            assert result.returncode == status and not result.stdout, result
            return sort([
                {k: v for k, v in report["error"]["violation"].items()
                 if k != "type" and v is not None}
                for report in json.loads(result.stderr or b"[]")
                if "violation" in report["error"]
            ])

        for label, text, expected in (
            ("both", source, {NS: 3, CONST: 2}),
            ("constant-excluded", source.replace("brief: Child.", "brief: Child.\n"
                 "    annotations: {code_generation: {exclude: true}}"), {NS: 3}),
            ("constant-explicit-false", source.replace("brief: Child.", "brief: Child.\n"
                 "    annotations: {code_generation: {exclude: false}}"), {NS: 3, CONST: 2}),
            ("deprecated-constant-peer", source.replace("brief: Constant peer.", "brief: Constant peer.\n"
                 "    deprecated: {reason: obsoleted, note: Obsolete.}"), {NS: 3, CONST: 2}),
            ("constant-only", source.replace("key: demo.parent\n", "key: demo.other\n")
                 .replace("key: demo.parent.child.deep", "key: demo.independent"), {CONST: 2}),
            ("allowed", source.replace("key: demo.parent\n", "key: demo.other\n")
                 .replace("key: demo.parent.child.deep", "key: demo.independent")
                 .replace("key: demo.parent_child", "key: demo.separate"), {}),
        ):
            model(text)
            oracle = findings(check(stock, "-r", authored, "-p", rules), int(bool(expected)))
            assert Counter(row["id"] for row in oracle) == expected, (label, oracle)
            assert findings(check(stock, "-r", authored), 0) == []
            if expected.get(NS, 0):
                assert all("retired" not in row["message"] and "parentish" not in row["message"]
                           for row in oracle if row["id"] == NS)
            vetted = run(cue, "vet", "-c", *core, bound, local, PROF)
            assert vetted.returncode == 0 and not vetted.stdout, vetted
            exported = run(cue, "export", *core, bound, local, PROF, "-e", "packageFindings")
            assert exported.returncode == 0 and sort(json.loads(exported.stdout)) == oracle, exported
            for binary in native:
                assert findings(check(binary, "--cue-file", local, "--cue-policy-file", PROF),
                                int(bool(expected))) == oracle
                assert findings(check(binary, "--cue-file", local, "--skip-policies"), 0) == []
            report[label] = oracle

        model(source)
        original = local.read_text()
        for label, extra in (
            ("third-rule", "packagePolicy: name_format: true"),
            ("disabled-rule", "packagePolicy: attribute_constant_collisions: false"),
            ("rule-object", 'packagePolicy: rules: extra: {select: {kind: "schema_publication"},'
                ' diagnostic: {level: "violation", message: "additional policy"}}'),
            ("additional-exclusion", 'packagePolicy: exclude: [{id: "forbidden_required_metric_attribute",'
                 ' signal_type: "metric", signal_name: "demo.metric"}]'),
            ("extra-attribute-filter", "packagePolicy: forbidden_required_metric_attributes: demo: true"),
            ("dependency", '''
registry: attribute_dependency: "https://example.test/profile-provider/1.0.0"
dependencyInputs: attributeProvider: {
    schema_url: "https://example.test/profile-provider/1.0.0"
    attributes: "demo.ext": {type: "string", brief: "External.", stability: "stable"}
}
'''),
        ):
            local.write_text(original + "\n" + extra + "\n")
            vet = run(cue, "vet", "-c", *core, bound, local, PROF)
            assert vet.returncode != 0 and not vet.stdout, (label, vet)
            for binary in native:
                assert findings(check(binary, "--cue-file", local, "--cue-policy-file", PROF), 1) == []
            report[label] = "refused without findings"
        local.write_text(original)
        for binary in native:
            assert findings(check(binary, "--cue-file", local, "--cue-policy-file", PROF,
                                  "--cue-baseline-file", local), 1) == []
            assert findings(check(binary, "--cue-file", local, "--cue-policy-file", PROF,
                                  "-p", rules), 1) == []
        assert {p.name for p in root.iterdir()} == {
            "empty.toml", "policies", "authored", "source_bound.cue", "current.cue"
        }
        print(json.dumps({"oracle": report, "native_binaries": len(native)}, sort_keys=True, indent=2))


if __name__ == "__main__":
    main(*(Path(x).resolve() for x in sys.argv[1:]))
