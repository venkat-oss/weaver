#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Offline, source-only preview proof. No Rust, packaging, or OTLP."""
from copy import deepcopy
from hashlib import file_digest, sha256
import json
import os
from pathlib import Path
import shutil
import subprocess
from tempfile import TemporaryDirectory

import yaml

here = Path(__file__).resolve().parent
fixtures = here / "testdata/v1-resource-carrier-preview"
cue = Path(shutil.which(os.environ.get("CUE", "cue"))).resolve(strict=True)
with cue.open("rb") as executable:
    assert file_digest(executable, "sha256").hexdigest() == (
        "b1e73b13d87ed1812de7626108324600f478b9b862bc926f9a360ffd01d19297"
    ), "expected the repository-pinned CUE executable"
fixture_pins = {
    "1.21.0": "cd3fd7fd43cc04e89938fe643fe75519911887416f47e82626ec314d1433d0a6",
    "1.22.0": "fe0bd1e8083bc1f3ec29f4dca07b0ffa40234444b92cbd83540ca38888391606",
}

# In-product event preview already runs the strict directory YAML stage; use
# a fixture-only strict equivalent here, not cue import alone (identical
# duplicate keys can unify away). Never install another production decoder.
class StrictFixtureYaml(yaml.SafeLoader):
    def construct_mapping(self, node, deep=False):
        out = {}
        for key_node, value in node.value:
            key = self.construct_object(key_node)
            if not isinstance(key, str) or key == "<<" or key in out:
                raise ValueError(f"unsupported or duplicate fixture key: {key!r}")
            out[key] = self.construct_object(value, deep=deep)
        return out


def strict_docs(raw):
    for token in yaml.scan(raw):
        if isinstance(token, (yaml.tokens.AnchorToken, yaml.tokens.AliasToken, yaml.tokens.TagToken)):
            raise ValueError("aliases, anchors and custom tags are out of proof scope")
    return list(yaml.load_all(raw, Loader=StrictFixtureYaml))


with TemporaryDirectory(prefix="weaver-resource-source-preview-") as scratch:
    work = Path(scratch)
    source = work / "telemetry_experimental.yaml"
    overlay = work / "authored.cue"
    env = {**os.environ, "CUE": str(cue), "CUE_CACHE_DIR": str(work / "cache"), "CUE_REGISTRY": "none"}

    def run(*command):
        return subprocess.run(command, cwd=work, env=env, capture_output=True, timeout=15)

    def preview(docs, expression="v1ResourceCarrierPreview"):
        overlay.write_text('package registry\nimport "encoding/json"\n'
                           '_v1ResourcePreviewDocuments: json.Unmarshal('
                           + json.dumps(json.dumps(docs)) + ')\n')
        return run(cue, "export", here / "v1-resource-carrier-preview.cue", overlay,
                   "-t", f"source_path={source}", "-e", expression)

    def accept(docs):
        receipt = preview(docs)
        assert receipt.returncode == 0 and not receipt.stderr, receipt
        actual = json.loads(receipt.stdout)
        assert actual == {
            "receipt_version": "weaver.cue/v1-resource-carrier-preview/1",
            "source": {"path": str(source), "representation": "typed_authored_source",
                       "document": docs[0]},
            "wire_assessment": {
                "target_format": "resolved/2.0", "disposition": "publication_refused",
                "reverse_mapping": "unavailable", "rollout_authorized": False,
                "resource_carrier_pointer": "/groups/0/type", "authored_prefix_pointer": "/groups/0/prefix",
                "code": "legacy_resource_carrier_not_preserved_in_v2_projection",
            },
        }

    def refuse(docs, expression="v1ResourceCarrierPreview"):
        result = preview(docs, expression)
        assert result.returncode and not result.stdout, result

    parsed = {}
    for version, digest in fixture_pins.items():
        raw = (fixtures / f"{version}-resource.yaml").read_bytes()
        assert sha256(raw).hexdigest() == digest
        source.write_bytes(raw)
        docs = strict_docs(raw)
        decoded_by_cue = run(cue, "export", source)
        assert decoded_by_cue.returncode == 0, decoded_by_cue
        assert json.loads(decoded_by_cue.stdout) == docs[0]
        parsed[version] = docs
        accept(docs)

        # The preview overlay does not change either ordinary admission
        # route, and cannot produce a resolved registry or V2 artifact.
        for flags in ([], ["--with-sources"]):
            result = run(here / "import-mixed.sh", *flags, source)
            assert result.returncode == 1 and not result.stdout, result
            assert b"typed source normalization refused" in result.stderr
        for expression in ("resolvedRegistry", "materialized", "mixedImport", "publicationArtifacts",
                           "publicationWire", "migrationPlan"):
            refuse(docs, expression)

    original = parsed["1.22.0"]
    attrs = original[0]["groups"][0]["attributes"]
    assert attrs[0]["note"].endswith("\n")
    assert "note" not in attrs[1] and "file_format" not in original[0]
    presence_variant = deepcopy(original)
    presence_variant[0]["file_format"] = "definition/1"
    variant_attrs = presence_variant[0]["groups"][0]["attributes"]
    variant_attrs[0]["note"] = ""
    variant_attrs[0]["examples"] = []
    del variant_attrs[1]["examples"]
    accept(presence_variant)

    # Authored text corrections are not a new schema era, identity, or
    # authorization. Preserve the parsed correction verbatim and compare
    # it with a fresh replay of the original (no stale receipt reuse).
    corrected = deepcopy(original)
    corrected[0]["groups"][0]["attributes"][0]["brief"] = "Corrected description.\n"
    corrected[0]["groups"][0]["attributes"][0]["note"] = "Authored correction.\n"
    assert corrected != original
    accept(corrected)
    accept(original)

    for key, invalid_value in (("note", None), ("examples", None), ("note", 42)):
        invalid_presence = deepcopy(original)
        invalid_presence[0]["groups"][0]["attributes"][0][key] = invalid_value
        refuse(invalid_presence)
        refuse(invalid_presence, "v1ResourceCarrierPreview.source.document")


    for change in ("carrier", "prefix", "unknown", "numeric_sample", "mixed_eras", "reordered", "extra_doc", "extra_group"):
        wrong = deepcopy(original)
        group = wrong[0]["groups"][0]
        if change == "carrier":
            group["type"] = "entity"
        if change == "prefix":
            group["prefix"] = "not-telemetry"
        if change == "unknown":
            group["attributes"][0]["default"] = "not authored by either endpoint"
        if change == "numeric_sample":
            group["attributes"][0]["examples"] = [1234]
        if change == "mixed_eras":
            group["attributes"][0]["id"] = "auto.version"
        if change == "reordered":
            group["attributes"].reverse()
        if change == "extra_doc":
            wrong.append(deepcopy(original[0]))
        if change == "extra_group":
            wrong[0]["groups"].append(deepcopy(group))
        refuse(wrong)
        refuse(wrong, "v1ResourceCarrierPreview.source.document")

    original_bytes = (fixtures / "1.21.0-resource.yaml").read_bytes()
    duplicate = original_bytes.replace(b"    type: resource\n", b"    type: resource\n    type: resource\n")
    for raw in (duplicate, b"groups: &data []\nother: *data\n"):
        try:
            strict_docs(raw)
        except ValueError:
            pass
        else:
            raise AssertionError("proof YAML input accepted an unsupported or duplicate key")
    print("Typed source retained exactly; resource carrier remains unavailable to V2 packaging or inverse.")
