# SemConv 1.30.0 test snapshot

`registry.yaml` is the unmodified
[`model/error/registry.yaml`](https://github.com/open-telemetry/semantic-conventions/blob/ac424df0d09fae721913f2a399b90ac16ba960fd/model/error/registry.yaml)
from OpenTelemetry Semantic Conventions v1.30.0, commit
`ac424df0d09fae721913f2a399b90ac16ba960fd` (Apache-2.0).
It is the complete upstream attribute group that supplies `error.type`, the
only reference imported by the unchanged ACME fixture. The stats integration
test exercises manifest dependency resolution and the ordinary CLI without
cloning the whole registry. It does not qualify remote Git transport.

The original ACME GitHub dependency manifest is unchanged. To qualify that
transport explicitly with network access, run an already built Weaver from the
repository root and require a successful exit:

```sh
/absolute/path/to/weaver registry stats -r tests/custom_registry
```
