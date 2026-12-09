# Weaver CUE migration acceptance inventory

Source baseline: upstream Weaver `6a5ce735150a86a37f10a0bcb8d96eff82cfed7b`,
with stock Weaver 0.29.0 as the executable oracle. This is a migration in
progress, not a compatibility claim. Partial means the listed CUE path has
tests, but the original implementation is still shipped. Retain host effects
such as process I/O, protocol handling, and network services in Rust; move
their semantic-convention decisions to CUE where they actually consume them.

| Command | Current disposition | Evidence or remaining gate |
| --- | --- | --- |
| `weaver` | Rust host | Keep CLI parsing and configuration plumbing; audit defaults and diagnostics after cutover. |
| `weaver registry` | Rust host | Keep dispatch; remove alternate execution paths only once their workflows have replacements. |
| `weaver registry check` | Partial | CUE v2 check and scoped policy, including span removals against a separate CUE baseline. Broader comparisons and policy coverage remain. |
| `weaver registry generate` | Partial | CUE registry index and metric/attribute namespace pages match complete stock v2 fixture trees in scope. Rendering attribute groups, richer namespaces, examples, external generators, and template compatibility remain. |
| `weaver registry resolve` | Legacy deprecated | Decide the retirement or compatibility path with an explicit diagnostic and package replacement. |
| `weaver registry search` | Legacy deprecated | Decide its retirement or route it to the CUE-resolved model; do not silently drop it. |
| `weaver registry stats` | Partial | CUE v2 metric, span, and event fixtures across output formats. Re-audit on a complete real registry. |
| `weaver registry update-markdown` | Partial | Exact metric markers and opt-in span attribute references share generated CUE blocks. Other markers, legacy arguments, jq queries, and broad downstream parity remain. |
| `weaver registry json-schema` | Rust schema output | Preserve diagnostic/config/registry schema output and verify it against the new authoritative CUE contract. |
| `weaver registry diff` | Partial | Local v2 JSON and built-in Markdown reports cover add/remove/deprecation with deterministic ordering. Local public group identities use the same subject projection. Dependency-backed inputs, deeper group comparisons, ANSI, and custom formats remain. |
| `weaver registry emit` | Rust effects, legacy input | Keep OTLP transport; verify emitted telemetry from the CUE registry, including validation failures. |
| `weaver registry live-check` | Rust effects, legacy input | Keep receiver/transport; verify checks consume CUE declarations and preserve findings. |
| `weaver registry mcp` | Rust effects, legacy input | Keep MCP protocol; compare query and generation results using the same CUE registry. |
| `weaver registry infer` | Rust effects, legacy output | Compare inferred conventions and errors, and validate their CUE representation. |
| `weaver registry package` | Partial | Pinned CUE v2 dependency, signal, override, and provenance fixtures. General graphs, other imports, rich attributes, and full policy gate remain. |
| `weaver diagnostic` | Rust host, legacy formatter | Preserve format contracts and audit custom formatter engine dependencies. |
| `weaver diagnostic init` | Rust host, legacy assets | Verify bundled diagnostic assets match the final formatter. |
| `weaver completion` | Rust host | Regenerate and verify against the final command surface. |
| `weaver serve` | Experimental Rust service, legacy input | Verify the CUE data path for registry browse/query/generation or document any intentional scope change. |

## Shared model foundation

[The resolved CUE contract](MODEL.md) is shared by existing native workflows.
Extend it for rich attributes, groups, broader dependency graphs, and
refinements before using those features in downstream commands. Keep telemetry
observations and public schema formats as separate boundary types.

## Release gates

1. Keep this inventory aligned with generated CLI help. Give legacy formats,
   external Jinja/Rego packages, and deprecated commands an explicit tested
   behavior before retiring any implementation. Refusing a valid stock setup
   is not parity.
2. Establish a nonempty downstream oracle from the official
   [OpenTelemetry Weaver Packages](https://github.com/open-telemetry/opentelemetry-weaver-packages).
   Pin a revision that passes stock, lock expected files, and forbid regeneration
   during comparison. The template runner can skip cases with no expectations:
   count executed cases and check complete output trees. Verify namespace
   generation, in-place snippets, the full-generation/snippet cross-check, and a
   no-change second run. Add independent naming/compatibility policy cases
   with nonempty expected findings. `qualify-markdown-oracle.sh` has qualified
   the stock Markdown half at packages commit `40f1609` (nine generation
   cases and four snippet cases), and verified a native link projection
   for the cross-registry fixture. The pinned public span-refinement case
   also matches all five native compatibility findings. Full native corpus
   parity and broader policy coverage remain open.
3. Record dependency reachability, lockfile, target, feature flags, CUE runtime
   version, and a clean release build. A CUE flag bypass is not removal.
   Audit MiniJinja, jaq and Regorus individually, including diagnostic and
   compatibility paths. A comparison harness dependency such as jq does not
   imply the CLI ships that engine.
4. Track delivery separately from source tests: local branch, replayable patch,
   final tested commit, and actual authorized fork/push state. Do not use
   GitHub Actions as acceptance evidence.

`./cue-native/audit-surface.sh` checks that every documented command is covered
by this inventory and prints the engines that are still reachable in the
default build dependency graph. A successful inventory check is not a release
gate pass.
