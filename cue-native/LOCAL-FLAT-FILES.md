# Local flat CUE generation

```sh
weaver registry generate --v2 --skip-policies --cue-file registry.cue \
  --templates ./generator -D heading=Source -D include_details=true \
  cue-local-flat-files ./out
```

Use a single standalone `generator.cue` in a real local directory. It receives
the validated registry's publication URL in the closed
`weaver.generator.context/v1` input, a required ASCII letter/space heading,
and a boolean `include_details` that defaults to false. The package returns
one occurrence list in the closed `weaver.generator.files/v1` plan:

```cue
package generator

generatorOutput: {
    version: "weaver.generator.files/v1"
    files: [
        {path: "summary.txt", contents: "\(generatorParameters.heading): \(generatorInput.schema_url)"},
        if generatorParameters.include_details {
            {path: "selected.txt", contents: "selected=\(generatorInput.schema_url)"},
        },
    ]
}
```

The host accepts 1–16 flat lowercase ASCII `.txt` or `.md` files, up to
64 KiB per file and 256 KiB total. It refuses duplicates, reserved names and
extra fields. It validates the complete package and file plan before staging any
output bytes. The caller chooses a fresh output directory under an existing,
caller-owned parent that is not writable by other users or groups. Path
aliases containing dot components, consecutive separators, or a trailing
separator refuse. The caller must control and keep source and output ancestors
stable; this route is not a boundary against an adversarial same-UID process.

The generator, registry and optional policy inputs are opened as path-only
descriptors and verified as regular files before bounded UTF-8 reads (256 KiB
per input; up to 32 registry files). Final symlinks and FIFOs refuse. Snapshot
paths are private and owned; the output directory is staged mode `0700` under
the already open parent and retains that mode after a single Linux atomic
no-replace rename. Unsupported hosts, missing procfs or unsupported
filesystem capabilities refuse without a copy or replacing fallback.

The resulting bytes match the scoped stock fixture, but this is not
translation of arbitrary Jinja/jaq, a tree renderer, an untrusted-code sandbox,
or a power-loss durability guarantee.

The model, optional policy, and generator evaluate without a CUE module
registry or shared cache. CUE standard-library imports remain available.
