#!/bin/bash
# Xcode Cloud: refuse to build if the bootstrap file holds any value.
set -euo pipefail
secrets="$(dirname "$0")/../Shared/Mobile/GeneratedBootstrapSecrets.swift"
if ! grep -q 'isConfigured: Bool = false' "$secrets" || grep -qE 'String = "[^"]' "$secrets"; then
  echo "The bootstrap file isn't empty, so this build would carry private keys." >&2
  exit 1
fi
