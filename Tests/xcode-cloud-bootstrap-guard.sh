#!/bin/bash
# Xcode Cloud builds the iPhone app without the dev bootstrap, and refuses one that carries a value.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
fixture_dir="$(mktemp -d)"
trap 'rm -rf "${fixture_dir}"' EXIT
mkdir -p "${fixture_dir}/Scripts" "${fixture_dir}/Shared/Mobile"
cp -R "${root}/ci_scripts" "${fixture_dir}/"
cp "${root}/Scripts/generate-bootstrap-secrets.sh" "${fixture_dir}/Scripts/"
secrets="${fixture_dir}/Shared/Mobile/GeneratedBootstrapSecrets.swift"

"${fixture_dir}/ci_scripts/ci_post_clone.sh"
"${fixture_dir}/ci_scripts/ci_pre_xcodebuild.sh"

sed -i '' 's/mobileDeviceKeyBase64: String = ""/mobileDeviceKeyBase64: String = "fixture-device-key"/' "${secrets}"
if "${fixture_dir}/ci_scripts/ci_pre_xcodebuild.sh" 2> /dev/null; then
  echo "A bootstrap with a value was accepted." >&2
  exit 1
fi

rm "${secrets}"
if "${fixture_dir}/ci_scripts/ci_pre_xcodebuild.sh" 2> /dev/null; then
  echo "A missing bootstrap file was accepted." >&2
  exit 1
fi
echo "Xcode Cloud builds carry no bootstrap values."
