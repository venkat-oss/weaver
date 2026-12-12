# Scoped OpenTelemetry role projection across SemConv 1.36 → 1.37

SemConv's 1.37 schema maps enduser.role to user.roles. The old definition is a scalar string, while the replacement is an array of strings. A rename alone cannot preserve the wire shape. This CUE transform wraps exactly one scalar as a singleton array, or preserves absence. The inverse accepts only an absent role or a singleton **string** array from the head schema. A present empty array is not absence; it and multi-role arrays (even repeated identical strings) have no admitted reverse result. No trimming, splitting on a comma, picking a primary role, or silently discarding values is performed.

The CUE model checks exact original YAML SHA-256 values before accepting the plan or record. The two schema files and two definitions come from pinned SemConv v1.40.0 commit 7fe537301d17919af7d7eb65b32e9be35da2c497. The historical schema files supply exact release URLs and mapping. The v1.40.0 authored deprecated/active definitions supply the scalar and array witnesses. We do not claim to have retrieved full historical 1.36/1.37 registry snapshots. Stock Weaver 0.29.0 packages each original file and confirms these types and the real head two-role example; stock Weaver is not the record transformer.

Run the source-pinned plan or one projection using the existing `registry diff` evolution flags. This opt-in Linux adapter uses pinned evidence, not synthesized canonical snapshots; it therefore cannot mix with snapshot inputs, batch, cohort, templates, or an output directory. The ordinary diff and metric mapping paths remain unchanged.

Prepare a JSON mapping envelope with the exact four source blobs as strings (change the SemConv checkout path):

    python3 - /path/to/pinned-semconv >mapping.json <<'PYCODE'
    import json, subprocess, sys
    ref = "7fe537301d17919af7d7eb65b32e9be35da2c497"
    paths = dict(prior_schema="schemas/1.36.0", rollout_schema="schemas/1.37.0",
                 deprecated_model="model/enduser/deprecated/registry-deprecated.yaml",
                 head_model="model/user/registry.yaml")
    print(json.dumps({"mapping_version":"weaver.cue/enduser-role-evolution/1",
          "sources":{key:subprocess.check_output(["git","-C",sys.argv[1],"show",f"{ref}:{path}"]).decode()
                     for key,path in paths.items()}}))
    PYCODE

With CUE 0.18.0 on PATH (this scoped mapping declares native 0.18 language semantics; it does not upgrade the entire canonical registry):

    weaver --quiet registry diff --v2 --format json --cue-pinned-role-evolution --cue-evolution-map mapping.json
    weaver --quiet registry diff --v2 --format json --cue-pinned-role-evolution --cue-evolution-map mapping.json --cue-evolution-record record.json

A forward request:

    {"direction":"forward","value":{"schema_url":"https://opentelemetry.io/schemas/1.36.0","record_id":"row-1","attributes":[{"key":"enduser.role","value":{"kind":"string","value":"administrator"}}]}}

Result:

    {"schema_url":"https://opentelemetry.io/schemas/1.37.0","record_id":"row-1","attributes":[{"key":"user.roles","value":{"kind":"string_array","value":["administrator"]}}]}

For reverse, use that result as value and set direction to reverse. The closed projection accepts one record and one scoped role (or none), not arbitrary attributes or OTLP/SDK envelopes. A guarded reverse is not general reader compatibility and never proves deployment rollback. Retained checks do not fence writers, authorize rollout, serialize actual telemetry, or describe a complete migration of application registries.

Reproduce the stock and CUE qualification without Cargo:

    python3 cue-native/qualify-enduser-role-evolution.py "$PWD" /path/to/pinned-semconv /path/to/pinned-tools-bin

Set `WEAVER_CLI` to the Linux candidate executable to exercise the compiled diff adapter in the same qualification.
