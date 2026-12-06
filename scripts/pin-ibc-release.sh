#!/usr/bin/env bash
# Pin a release of the IBC fork in versions.json: version, release tag and the SHA-256 of its
# Linux zip, computed here from the downloaded bytes (RocketEdge computes every pinned
# checksum; the release's own .sha256 files come from the same place as the zip).
#
# Usage: scripts/pin-ibc-release.sh <tag> [<versions.json>]
#   <tag>            a release tag of the fork, <upstream>-rocketedge.<n> (e.g. 3.24.2-rocketedge.2)
#   <versions.json>  the file to update (default: versions.json at the repository root)
# Output: one line on stdout, `<sha256> <asset>`: the SHA-256 of the pinned zip and the name of
# the asset pinned (detect-ibc-release.yml puts both in its pull request). Exit 0 pinned; 1 the
# release cannot be read, carries no Linux zip it may pin, or a download or write failed
# (versions.json is then unchanged); 2 bad usage, before anything is asked of GitHub.
# Needs: gh (GH_TOKEN with read access to the fork's releases), jq, sha256sum.
#
# Which zip: the fork's release.yml builds with -Dver=<tag>, so every release it makes carries
# IBCLinux-<tag>.zip, and IBC logs `IBC: version: <tag>`; the first release (3.24.2-rocketedge.1)
# was uploaded by hand as upstream's bytes and carries IBCLinux-<upstream>.zip. So
# IBCLinux-<tag>.zip is pinned when the release has it, IBCLinux-<upstream>.zip only for a tag
# that ends in -rocketedge.1, and any other release fails naming the asset it lacks: a later
# release with only the upstream zip was not built from the fork, and pinning it would ship
# upstream IBC (without the fork's `Gateway dialog text:` line, which H4 needs) under the fork's
# tag (review Y6). `version` is set to the name pinned, because the Dockerfile downloads
# IBCLinux-${IBC_VERSION}.zip from the release tag. The repository is versions.json's
# .ibc.repo, the one source of truth for what the image pins. Why a script:
# detect-ibc-release.yml cannot be run from a checkout; this part can be tested
# (tests/bats/ci/pin-ibc-release.bats).
set -euo pipefail

usage() {
  echo "usage: $0 <upstream>-rocketedge.<n> [versions.json]" >&2
  exit 2
}

tag="${1:-}"
versions="${2:-$(dirname "$0")/../versions.json}"
[[ "${tag}" =~ ^[0-9]+\.[0-9]+\.[0-9]+-rocketedge\.[0-9]+$ ]] || usage
[ -f "${versions}" ] || {
  echo "pin-ibc-release.sh: ${versions} does not exist" >&2
  exit 2
}
upstream="${tag%-rocketedge.*}"
repo="$(jq -er '.ibc.repo' "${versions}")"

work="$(mktemp -d)"
trap 'rm -rf "${work}" "${versions}.new"' EXIT

# The asset list first: a failure to read it is an error, never "there is no such zip".
if ! names="$(gh release view "${tag}" -R "${repo}" --json assets --jq '.assets[].name')"; then
  echo "pin-ibc-release.sh: cannot read the assets of ${repo} release ${tag}" >&2
  exit 1
fi
if grep -qxF -- "IBCLinux-${tag}.zip" <<<"${names}"; then
  version="${tag}"
elif [[ "${tag}" != *-rocketedge.1 ]]; then
  echo "pin-ibc-release.sh: ${repo} release ${tag} carries no IBCLinux-${tag}.zip; only ${upstream}-rocketedge.1 may pin IBCLinux-${upstream}.zip" >&2
  exit 1
elif grep -qxF -- "IBCLinux-${upstream}.zip" <<<"${names}"; then
  version="${upstream}"
else
  echo "pin-ibc-release.sh: ${repo} release ${tag} carries neither IBCLinux-${tag}.zip nor IBCLinux-${upstream}.zip" >&2
  exit 1
fi
zip="IBCLinux-${version}.zip"

if ! gh release download "${tag}" -R "${repo}" --pattern "${zip}" --dir "${work}/zip" >&2; then
  echo "pin-ibc-release.sh: downloading ${zip} of ${repo} release ${tag} failed" >&2
  exit 1
fi
sha="$(sha256sum "${work}/zip/${zip}" | cut -d' ' -f1)"

# Written next to versions.json and moved over it, so a failure leaves the old file whole.
jq --arg v "${version}" --arg t "${tag}" --arg s "${sha}" \
  '.ibc.version = $v | .ibc.release_tag = $t | .ibc.sha256 = $s' "${versions}" >"${versions}.new"
mv -f "${versions}.new" "${versions}"
printf '%s %s\n' "${sha}" "${zip}"
