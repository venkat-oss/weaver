# Publish a local V2 directory without Rego

In a Weaver build without `legacy-rego`, ordinary local V2 publication can
consume one to 32 flat `definition/2` YAML files and one
`definition_manifest/2.0` manifest:

```sh
weaver registry package --v2 -r ./model \
  --resolved-registry-uri resolved.yaml -o ./published
```

Definitions are decoded individually and validated together. References can
cross files, but duplicate declarations and invalid documents are rejected.
A dependency-free manifest provides the schema URL, optional description, and
stability. Omitted stability publishes as `development`. Explicit `alpha`,
`beta` and `release_candidate` remain distinct; the older
`experimental` spelling publishes as `development` without changing the
authored manifest.

The same CUE registry model validates and builds both publication artifacts
before the output is created. Use a fresh destination: this route will not
overwrite an existing one. An optional local `registry-policy.cue` may supply
concrete `packagePolicy` checks, evaluated before publication. Rego files,
archives, nested directories, symlinks, dependency manifests, and unsupported
options are not accepted by this route.

Rego-enabled builds and explicit `--skip-policies` keep their legacy routes.
Explicit `--cue-file` continues to use its own documented CUE flags.
