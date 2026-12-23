#!/usr/bin/env bash
#
# Static additivity gate: compares CloudKit/schema.ckdb against the
# committed CloudKit/schema-prod-baseline.ckdb. Pure text — no CloudKit
# calls. Run by CI on every PR.
set -euo pipefail

# Build the pure-text CLI, then invoke it directly on both platforms.
# This avoids depending on SwiftPM's Linux exec handoff.
swift build --package-path tools/CKDBSchemaGen --product ckdb-schema-gen
binary_dir="$(swift build --package-path tools/CKDBSchemaGen --show-bin-path)"
"$binary_dir/ckdb-schema-gen" check-additive \
    --proposed CloudKit/schema.ckdb \
    --baseline CloudKit/schema-prod-baseline.ckdb
