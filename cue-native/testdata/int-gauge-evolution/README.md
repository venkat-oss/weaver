# Conditional inverse for an integer gauge width change

The Weaver semantic registry does not declare an integer width for gauge
points. This fixture adds an explicit, versioned payload mapping for one
otherwise unchanged local gauge. Its signed int32-to-int64 forward mapping
preserves the exact value, timestamp, and attributes, and changes the schema
pin. It is not a claim about OTLP encoding or actual storage migration.

The inverse is partial. Post-cutover values in the original domain can be
rewritten losslessly; 2,147,483,648 is a valid new value but has no valid old
representation. Tests also cover the lower boundary and exact integers above
2^53, as well as invalid or mispinned inputs. Nothing is truncated or clamped.

A conditional inverse is not release rollback authorization. That additionally
requires either proving that every relevant post-cutover value fits the old
domain under a complete, fenced read, or enforcing the old range on writers
until the rollback window closes. Restoring the recorded pre-cutover
checkpoint is recovery, not a lossless rollback of post-cutover data.
