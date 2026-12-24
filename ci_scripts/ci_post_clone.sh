#!/bin/bash
# Xcode Cloud setup for the iPhone app. Builds use the public source only: this writes the empty bootstrap,
# so an archive carries none of the hub, Cloudflare or pairing keys that a local dev build has.
# The workflow needs no secrets. Never give it any, because this repository is public.
set -euo pipefail
cd "$(dirname "$0")/.."
IMCP_SKIP_1PASSWORD=1 Scripts/generate-bootstrap-secrets.sh
