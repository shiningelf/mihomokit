#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p packages

release=$(curl -fsSL https://api.github.com/repos/MetaCubeX/mihomo/releases/latest)
tag=$(jq -er '.tag_name | select(test("^v[0-9]"))' <<< "$release")
asset=$(jq -cer '
  [.assets[] | select(.name | test("^mihomo-linux-amd64-v1-v[0-9][^/]*\\.pkg\\.tar\\.zst$"))]
  | if length == 1 then .[0]
    else error("Expected exactly one official linux-amd64-v1 Arch package; inspect release assets")
    end
' <<< "$release")
name=$(jq -er '.name' <<< "$asset")
url=$(jq -er '.browser_download_url' <<< "$asset")
digest=$(jq -er '.digest | select(type == "string" and test("^sha256:[0-9a-f]{64}$"))' <<< "$asset")
expected_sha=${digest#sha256:}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl --fail --location --retry 3 --retry-all-errors "$url" -o "$tmp/$name"
printf '%s  %s\n' "$expected_sha" "$tmp/$name" | sha256sum --check --status || {
  echo "SHA256 verification failed for $name" >&2
  exit 1
}
pacman -Qp "$tmp/$name"

# Keep the previous manifest and package intact until the new download is verified.
mv -f "$tmp/$name" "packages/$name"
jq -n --arg version "$tag" --arg file "packages/$name" --arg sha256 "$expected_sha" \
  '{version:$version,file:$file,sha256:$sha256}' > manifest.json.tmp
mv -f manifest.json.tmp manifest.json
echo "Downloaded and verified $name ($tag). Review git status before committing."
