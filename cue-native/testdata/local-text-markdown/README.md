# Typed local Markdown text generation

`weaver registry generate --v2 --skip-policies --cue-file registry.cue -t generator-directory cue-local-text-markdown fresh-output-directory`
writes one `out.md`. Put the `generator` package in `generator-directory/generator.cue`. Copy this fixture to see the authoring fields.

- `textGenerator.package_config` and `textGenerator.project_config` are explicit CUE data. Acronyms override by ASCII case-folded name; a named project text map replaces the whole package map. A project layer can be `{}`.
- `textGenerator.lines` is an ordered list of up to 64 acronym or map requests. Acronyms normalize ASCII word tokens only, without altering punctuation, spaces, or tabs. The contract rejects conflicting case variants within each layer, rather than relying on a duplicate declaration's position. Map keys are case sensitive, preserve an explicit empty replacement, and fall back to the supplied value or the input string.
- `generatorInput.attribute_names` comes from the validated canonical registry's code-generation view. A generator can derive requests from it. Existing output directories are refused.
- This is a bounded CUE-native replacement for the qualified stock workload, not a loader for TOML/YAML project configuration, a Unicode acronym engine, or a Jinja/jaq interpreter.
