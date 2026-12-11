# Generate a typed schema URL artifact

```sh
weaver registry generate --v2 --skip-policies --cue-file registry.cue \
  --templates ./generator cue-local-schema-url-text ./output
```

Put one regular `generator.cue` in the named local directory:

```cue
package generator

generatorOutput: mode_txt: "mode=\(generatorInput.schema_url)"
```

The generator receives only a read-only value projected from the validated
canonical publication's schema URL. It has no parameters or dynamic output
paths; the single string maps to the literal `mode.txt` file. The CUE
extension may instead bind the complete admitted input to a local alias before
selecting this string. The host evaluates and validates the complete generator
package before reserving the output directory, then publishes a complete file
without overwriting a previous directory or file.

This explicit target does not translate a stock template or a jq program.
It covers the pinned identity and scalar-selector examples with equivalent
authored CUE and leaves legacy format dispatch unchanged.

The model, optional policy, and generator evaluate without a CUE module
registry or shared cache. CUE standard-library imports remain available.
