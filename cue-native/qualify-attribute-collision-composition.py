#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""A code-generation exclusion is not deletion from the canonical registry."""
from hashlib import file_digest, sha256
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
STOCK_CUE = (
    "480b27879ee98cce75a1b53e68f3f7218aa6d036c506821ffdf785f2e3f35dba",
    "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297",
)
PACKAGES = "40f160908195fe8042daeaddfdc6e7e2036aa986"
RULE = "policies/check/naming_conventions/attribute_name_collisions.rego"
RULE_SHA = "7aab4dd3757d347fc39e96e5abd16da02b1f43f23952edc079abbf0de9d7b1ce"
KEPT, HIDDEN = "demo.a.b", "demo.a_b"
URI = "https://example.test/attribute-collision/1.0.0"
POLICY = HERE / "profiles/attribute-name-collisions.cue"


def main(stock, cue, packages, *native):
    for tool, pin in zip((stock, cue), STOCK_CUE, strict=True):
        with tool.open("rb") as f:
            assert file_digest(f, "sha256").hexdigest() == pin
    rego = subprocess.check_output(["git", "-C", packages, "show", f"{PACKAGES}:{RULE}"])
    assert sha256(rego).hexdigest() == RULE_SHA
    assert not any(n.samefile(stock) for n in native)
    with tempfile.TemporaryDirectory(prefix="weaver-collision-composition-") as tmp:
        root = Path(tmp)
        env = {k: v for k, v in os.environ.items() if not k.startswith("WEAVER_")}
        env.update(HOME=tmp, PATH=f"{cue.parent}:{env['PATH']}", CUE_REGISTRY="none",
                   CUE_CACHE_DIR=f"{tmp}/cache", GOMAXPROCS="2", GOMEMLIMIT="300MiB",
                   NO_COLOR="1")
        cfg = root / "empty.toml"
        cfg.touch()
        rules = root / "rules"
        rules.mkdir()
        (rules / Path(RULE).name).write_bytes(rego)
        templates = root / "templates" / "visibility"
        templates.mkdir(parents=True)
        (templates / "weaver.yaml").write_text(json.dumps({"templates": [{
            "template": "grouped-attributes.json",
            "filter": 'semconv_grouped_attributes({"v2": true})',
            "application_mode": "single",
        }]}))
        (templates / "grouped-attributes.json").write_text("{{ ctx | tojson(indent=true) }}\n")
        bound = root / "source_bound.cue"
        bound.write_text("package registry\n_verifiedStagedPublicGroupImports: []\n")
        publication = root / "publication.cue"
        publication.write_text(f'package registry\npublication: {{schema_url: "{URI}", '
                               'stability: "stable"}\n')
        core = HERE / "registry.cue"
        policy_files = (core, HERE/"materialized.cue", HERE/"package-policy.cue", bound)
        evidence = {}

        def run(*args, status=0):
            r = subprocess.run(args, cwd=root, env=env, timeout=35, capture_output=True)
            assert r.returncode == status, (args, r)
            return r

        def registry(bin, command, *args, status=0):
            return run(bin, "--quiet", "--config", cfg, "registry", command,
                       "--v2", "--diagnostic-format", "json", *args, status=status)

        def findings(result):
            assert not result.stdout
            return sorted(
                json.dumps({k: v for k, v in row["error"]["violation"].items()
                            if k != "type" and v is not None}, sort_keys=True)
                for row in json.loads(result.stderr or b"[]") if "violation" in row["error"]
            )

        def write(path, data):
            path.write_text(json.dumps(data))

        def attribute(key):
            return dict(key=key, brief="Collision fixture.", stability="stable", type="string")

        for tag in ("included", "hidden", "deleted"):
            test = root / tag
            author = test / "author"
            author.mkdir(parents=True)
            keys = [KEPT] if tag == "deleted" else [KEPT, HIDDEN]
            attrs = [attribute(key) for key in keys]
            if tag == "hidden":
                attrs[1]["annotations"] = {"code_generation": {"exclude": True}}
            write(author/"manifest.yaml", dict(file_format="definition_manifest/2.0",
                                                schema_url=URI, stability="stable"))
            authored = author/"model.yaml"
            write(authored, dict(file_format="definition/2", attributes=attrs, metrics=[
                dict(name="demo.requests", brief="Requests.", stability="stable", unit="1",
                     instrument="counter", requirement_level="recommended",
                     attributes=[{"ref": key, "requirement_level": "recommended"} for key in keys])
            ]))
            model = test / "model.cue"
            raw = run(cue, "export", core, HERE/"import-v2.cue", authored,
                      "-l", "source:", "-e", "registry").stdout
            model.write_bytes(b"package registry\nregistry: "+raw)
            expected_findings = 2 if tag == "included" else 0
            stock_rows = findings(registry(stock, "check", "-r", author, "-p", rules,
                                           status=int(bool(expected_findings))))
            assert len(stock_rows) == expected_findings
            assert all(json.loads(row)["id"] == "naming_convention_attribute_constant_collision"
                       for row in stock_rows)
            assert not run(cue, "vet", "-c", *policy_files, model, publication, POLICY).stdout
            native_rows = json.loads(run(cue, "export", *policy_files, model, publication, POLICY,
                                         "-e", "packageFindings").stdout)
            assert sorted(json.dumps(row, sort_keys=True) for row in native_rows) == stock_rows
            stock_gen = test/"stock-gen"
            # Stock global --config replaces target configuration lookup.
            # Use the empty temporary cwd/HOME and explicit template root.
            run(stock, "--quiet", "registry", "generate", "--v2", "--skip-policies", "-r", author,
                "-t", templates.parent, "visibility", stock_gen)
            assert (stock_gen/"grouped-attributes.json").exists(), list(stock_gen.rglob("*"))
            generated = json.loads((stock_gen/"grouped-attributes.json").read_bytes())
            for group in generated:
                for attr in group["attributes"]:
                    assert attr.pop("provenance") == {"path": str(authored)}
            projected = json.loads(run(cue, "export", core, HERE/"grouped-attributes.cue", model,
                                       "-e", "groupedAttributes").stdout)
            assert projected == generated
            assert sorted(attr["key"] for g in projected for attr in g["attributes"]) == (
                sorted(keys) if tag == "included" else [KEPT]
            )
            published = test / "stock-package"
            registry(stock, "package", "--skip-policies", "-r", author,
                     "--resolved-registry-uri", "resolved.yaml", "-o", published)
            decoded = json.loads(run(cue, "export", published/"resolved.yaml").stdout)
            canon = json.loads(run(cue, "export", core, HERE/"package.cue", model, publication,
                                   "-e", "publicationArtifacts.resolved").stdout)
            assert canon == decoded, (tag, canon, decoded)
            info = canon["registry"]
            catalog = canon["attribute_catalog"]
            assert [catalog[i]["key"] for i in info["attributes"]] == keys
            for metric in (info["metrics"][0], canon["refinements"]["metrics"][0]):
                assert [catalog[a["base"]]["key"] for a in metric["attributes"]] == keys
            if tag == "hidden":
                assert catalog[info["attributes"][1]]["annotations"] == {
                    "code_generation": {"exclude": True}
                }
            for i, bin in enumerate(native):
                check = registry(bin, "check", "--cue-file", model, "--cue-policy-file", POLICY,
                                 status=int(bool(expected_findings)))
                assert findings(check) == stock_rows
                generated_path = test/f"native-gen-{i}"
                registry(bin, "generate", "--skip-policies", "--cue-file", model,
                         "cue-grouped-attributes", generated_path)
                assert json.loads((generated_path/"grouped-attributes.json").read_bytes()) == projected
                package_path = test/f"native-package-{i}"
                registry(bin, "package", "--skip-policies", "--cue-file", model, "--cue-file",
                         publication, "--resolved-registry-uri", "resolved.yaml", "-o", package_path)
                assert json.loads(run(cue, "export", package_path/"resolved.yaml").stdout) == canon
            evidence[tag] = {"authored": json.loads(authored.read_bytes()), "findings": stock_rows, "generation": projected, "canonical": canon}

        hidden, deleted = (evidence[k] for k in ("hidden", "deleted"))
        assert hidden["findings"] == deleted["findings"] == []
        assert hidden["generation"] == deleted["generation"]
        assert hidden["canonical"] != deleted["canonical"], "deletion passed canonical equality"
        print(json.dumps({"cases": evidence, "native_binaries": len(native),
                          "deletion_rejected_by_canonical_equality": True}, sort_keys=True))


if __name__ == "__main__":
    main(*(Path(x).resolve() for x in sys.argv[1:]))
