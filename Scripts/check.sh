#!/bin/bash
# Fast pre-PR checks for iMCP. Runs from a fresh clone on macOS and on Linux cloud sessions.
# Xcode builds and imcp-serverTests are not run here; see .claude/skills/verify/SKILL.md.
set -uo pipefail
cd "$(dirname "$0")/.."

FAILED=()
run() { local name="$1"; shift; echo "== $name"; "$@" || FAILED+=("$name"); }
skip() { echo "== $1: skipped ($2)"; }

run "shell syntax" bash -c 'git ls-files -z "*.sh" | xargs -0 -n1 bash -n'
run "python syntax" bash -c 'git ls-files -z "*.py" | xargs -0 python3 -c "import ast,sys; [ast.parse(open(f).read(), f) for f in sys.argv[1:]]"'
run "plists parse" bash -c 'git ls-files -z "*.plist" | xargs -0 python3 -c "import plistlib,sys; [plistlib.load(open(f,\"rb\")) for f in sys.argv[1:]]"'
run "json parses" bash -c 'git ls-files -z "*.json" | xargs -0 python3 -c "import json,sys; [json.load(open(f)) for f in sys.argv[1:]]"'
run "every package has a license notice" python3 -c '
import json, sys
pins = json.load(open("iMCP.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"))["pins"]
notices = open("App/THIRD-PARTY-NOTICES.md").read().lower()
missing = [p["identity"] for p in pins if p["location"].removesuffix(".git").lower() not in notices]
sys.exit("Missing in App/THIRD-PARTY-NOTICES.md: " + ", ".join(missing) if missing else 0)
'

# Lint Swift files changed since CHECK_BASE (default HEAD: uncommitted changes only).
if swift format --version >/dev/null 2>&1; then
  run "swift format lint (changed files)" bash -c 'git diff -z --name-only --diff-filter=d "${CHECK_BASE:-HEAD}" -- "*.swift" | xargs -0 -r swift format lint --strict'
else
  skip "swift format lint" "swift format not installed"
fi

# The release script tests use BSD stat and ditto, so they only run on macOS.
if [ "$(uname)" = "Darwin" ]; then
  run "release bootstrap guard test" bash Tests/release-bootstrap-guard.sh
  run "release checksum test" bash Tests/release-checksum.sh
  run "release Homebrew cask test" bash Tests/release-homebrew-tap.sh
else
  skip "release script tests" "macOS only, skipped on Linux"
fi

if ! command -v xcodebuild >/dev/null 2>&1; then
  skip "Xcode builds and imcp-serverTests" "xcodebuild not found, skipped on Linux"
fi

if [ ${#FAILED[@]} -gt 0 ]; then
  printf 'Failed checks:\n'; printf '  - %s\n' "${FAILED[@]}"; exit 1
fi
echo "All checks passed"
