# MCP exact-key advice proof (not a CLI mode)

This isolated projection models the upstream Weaver MCP custom policy and
denylist fixture. It is not wired to the MCP server. Read-only CUE MCP still
does not advertise a live-check tool.

The proof takes a validated, immutable canonical registry and three separate
inputs. Policy authoring is evaluated in isolation; only concrete
mcpAdvicePolicy data crosses the boundary. Associated data is a closed JSON
object with unique exact keys. The request is a strictly typed findings_only
batch of at most 64 standalone dotted-name string attribute samples. Neither
the request nor advice input can name files, supply raw legacy code, or add
canonical registry declarations. No sample values are passed into the
standalone policy evaluation. The final projection examines its canonical
attribute map, not an independently maintained registry index.

Only dependency-free canonical registries with stable, non-deprecated string
attribute definitions are covered. Findings attach to each original sample,
retain sequence and duplicates, and omit clean samples in the report. To
keep occurrence ordering deterministic and match the qualified fixture,
fixed-rule and denylist keys must be disjoint, custom IDs unique, and
missing_attribute reserved. Requests for Full or other sample types remain
unsupported. Malformed inputs fail whole-batch validation before any report
projection. This proof has no production listener, output path, or policy
file lookup from the request.

Run test-mcp-exact-advice-oracle.sh using pinned stock Weaver 0.29.0 and
CUE 0.17.1. It exercises actual stock MCP JSON-RPC with the unchanged
custom.rego and denylist.json fixtures and compares full compact reports,
internal typed findings, stock ordering, repeat occurrences, and clean
sample omission. It also checks refusal of unsupported request fields,
missing fields, malformed samples, excess batches, overlapping rules, and
registry data crossing the standalone policy envelope. None of the test
cases asserts arbitrary Rego, general MCP, or runtime engine retirement.
