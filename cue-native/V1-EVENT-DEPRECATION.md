# V1 structured event deprecation

A bodyless, named V1 event can retain structured deprecation in its V2 base
event and corresponding refinement. This uses the same typed deprecation
conversion as legacy attributes and metrics. The resolved package uses the
stock reason, note, and rename target. An omitted note takes the existing
stock default, and an explicit note is not rewritten.

The pinned SemConv `rpc/deprecated/events-deprecated.yaml` fixture is used
unchanged, with only its four exact bindings and original group header selected
from the pinned deprecated RPC attribute provider. The test compares both
decoded publication artifacts. Derived controls exercise an omitted note and a
rename using the authored event name, not its V1 group ID.

The native path still requires the exact named rename target to resolve
locally. Stock's legacy V1 conversion can emit a dangling rename; the native
path intentionally refuses it without touching an existing publication.
This slice does not publish event bodies or accept text shorthand.
