#!/bin/bash
# Publishing must leave the Homebrew cask on the new version with the checksum of the real download,
# and must leave the tap alone when the download or the release isn't right.
set -euo pipefail

release_script="$(cd "$(dirname "$0")/../Scripts" && pwd)/release.sh"
fixture_dir="$(mktemp -d)"
trap 'rm -rf "${fixture_dir}"' EXIT
cd "${fixture_dir}"
export HOME="${fixture_dir}" GIT_CONFIG_NOSYSTEM=1
git config --global user.name Test
git config --global user.email test@example.com
git config --global init.defaultBranch main

# A tap with a cask on an older version, and a gh that publishes and reports the latest release.
git init -q --bare tap.git
git clone -q tap.git seed 2>/dev/null
mkdir seed/Casks bin
cat > seed/Casks/imcp-plus.rb <<EOF
cask "imcp-plus" do
  version "0.0.1-beta.1"
  sha256 "$(printf '0%.0s' {1..64})"

  app "iMCP.app"
end
EOF
git -C seed add . && git -C seed commit -qm seed && git -C seed push -q origin HEAD
cat > bin/gh <<'EOF'
#!/bin/bash
[[ "$1 $2" == "release edit" ]] && exit 0
[[ "$1 $2" == "release view" ]] && echo "${LATEST}"
EOF
chmod +x bin/gh

add_release() {
  mkdir -p "downloads/$1"
  echo "app $1" > "downloads/$1/iMCP.zip"
  (cd "downloads/$1" && shasum -a 256 iMCP.zip > iMCP.zip.sha256)
}
run_release() {
  env -i HOME="${HOME}" GIT_CONFIG_NOSYSTEM=1 PATH="${fixture_dir}/bin:/usr/bin:/bin" CI=1 \
    VERSION="$2" LATEST="${3:-$2}" HOMEBREW_TAP_URL="${fixture_dir}/tap.git" \
    RELEASE_DOWNLOAD_BASE="file://${fixture_dir}/downloads" /bin/bash "${release_script}" "$1"
}
cask_has() { git -C tap.git show HEAD:Casks/imcp-plus.rb > cask.rb && grep -qxF "$1" cask.rb; }
fail() { echo "FAILED: $1" >&2; exit 1; }

add_release 0.0.1-beta.2
run_release publish 0.0.1-beta.2
checksum="$(shasum -a 256 downloads/0.0.1-beta.2/iMCP.zip)"
cask_has '  version "0.0.1-beta.2"' || fail "publish didn't update the cask's version"
cask_has "  sha256 \"${checksum%% *}\"" || fail "publish didn't update the cask's checksum"
cask_has '  app "iMCP.app"' || fail "publish changed the rest of the cask"

published="$(git -C tap.git rev-parse HEAD)"
run_release tap 0.0.1-beta.2
[[ "$(git -C tap.git rev-parse HEAD)" == "${published}" ]] || fail "a second run made another commit"

add_release 0.0.1-beta.3
if run_release tap 0.0.1-beta.3 0.0.1-beta.2; then fail "it accepted a release that isn't the latest"; fi
echo tampered >> downloads/0.0.1-beta.3/iMCP.zip
if run_release publish 0.0.1-beta.3; then fail "it accepted a download with the wrong checksum"; fi
[[ "$(git -C tap.git rev-parse HEAD)" == "${published}" ]] || fail "a refused run changed the tap"
echo "The Homebrew cask follows the published release"
