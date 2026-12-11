# Staged span owner and same-ID refinement readback

`cue-native/verify-staged-span.sh STAGED_INPUT.json REPORT.json` takes a staged
graph evidence object like the staged payload oracle emits (authored root and
provider headers and independently supplied provider wire documents), with
`stagedDependencySymbols` narrowed to exactly one named base span. It evaluates
the existing CUE graph and payload selector, then rereads the selected provider,
its original defining provider, and each offering direct provider. Use pinned
CUE v0.17.1, GNU tools, and a new report path whose parent exists. The command
does not fetch providers. It writes only a report; an existing destination
is never replaced.

The report preserves the canonical typed span, exact selected and original
owners, wire binding order, and whether the wire signal explicitly specified
its requirement. These are distinct from the defaulted canonical value. Each
readback checks that the same-ID wire refinement is an actual peer of the base
span: identical typed payload, owner, explicit requirement and binding order.
A missing, duplicate, wrong-type or mismatched alias is not inferred or
synthesized. The graph still checks that every supplied provider matches the
original authored closure, and will not fall back to an old available symbol
when the selected version lacks it.

`test-staged-span-owner.sh` compares the pristine authored stock diamond and
a separate derived fixture. In the derived fixture a span comes from old C
through A and rebinds to the independently packaged newer C selected through
B. The winner changes metadata and binding membership, carries a new explicit
requirement, and retains sampling metadata. The test reads both stock base
and refinement packages and compares bindings after dereferencing indices. It
also rejects reordered aliases, forged explicit requirements, and an absent
winner while preserving an existing report.

This is verification of caller-provided staged evidence and one same-ID
published alias, not proof of where the staged bytes were obtained, support
for named refinements, or a registry packaging interface.
