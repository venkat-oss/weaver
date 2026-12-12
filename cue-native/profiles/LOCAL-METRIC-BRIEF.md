# Opt into CUE for an already-active local metric-brief policy

    weaver --quiet registry check --v2 -r /absolute/path/to/registry \
      --cue-local-metric-brief-policy --diagnostic-format json

This narrow Linux route replaces stock's actual automatic discovery
and Regorus evaluation of one exact `metric_brief_format.rego` asset
from Weaver Packages `40f160908195fe8042daeaddfdc6e7e2036aa986`.
It does not enable the rule unless those original bytes are present.
The directory must contain exactly `manifest.yaml`, `model.yaml`, and
the pinned original `metric_brief_format.rego`. No symlinks, children,
extra rules or other files. Rust uses a pinned directory descriptor and
bounded regular UTF-8 file captures, rejects observed concurrent edits,
and verifies the policy SHA-256 before opening model inputs. It never
passes Rego to an evaluator. This is not an atomic filesystem snapshot
or generic local-Rego replacement.

The CUE rule shares the canonical metric brief policy implementation.
It accepts one stamped stable V2 manifest and one file with up to four
stable count/gauge metrics with explicit recommended requirement levels,
unit 1 and the scoped local shape. It supports zero or one finding, not
a claim about ordering of multiple legacy findings. The same structured
warning precedes the single finding and its original path is retained.
Unknown data, additional policy or resolution options, future mode and
unverified route combinations are refused rather than falling back.

Ordinary checks do not select this option automatically. The named CUE
profile, compact CUE diagnostic format and standalone CUE ingress remain
independent. Stock `registry resolve` is not changed: its builtin writer
is not a Jinja route, and a policy failure can follow output there.

Reproduce the pinned stock/CUE differential:

    python3 cue-native/qualify-local-metric-brief-policy.py \
      /path/to/pinned-bin /path/to/pinned-weaver-packages

To also run the compiled check and local preflight guards, set
`WEAVER_LOCAL_BRIEF_DEFAULT` and `WEAVER_LOCAL_BRIEF_ALLOFF` together
to the corresponding verified build artifacts.
