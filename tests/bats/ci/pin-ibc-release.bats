#!/usr/bin/env bats
# Unit tests for scripts/pin-ibc-release.sh: pin a release of the IBC fork in versions.json
# (version, release tag, SHA-256 of its Linux zip). Runs wherever bash 5, jq and sha256sum exist:
#   tests/.bats-core/bin/bats tests/bats/ci
#
# The contract under test: the fork's release.yml builds with -Dver=<tag>, so a release it made
# carries IBCLinux-<tag>.zip and the image must download that name; the first release
# (3.24.2-rocketedge.1) was uploaded by hand and carries IBCLinux-<upstream>.zip. The script
# reads the release's asset list, pins whichever Linux zip is there (the tag's name first) and
# sets `version` to the name it found, because the Dockerfile downloads
# IBCLinux-${IBC_VERSION}.zip. Before this, detect-ibc-release.yml looked only for the upstream
# name and would have failed on every release that release.yml made.
#
# `gh` is a stand-in on PATH: `release view` prints the asset names listed in a state file (or
# fails when told to), `release download` writes a zip whose bytes name the asset.

bats_require_minimum_version 1.5.0 # `run --separate-stderr`

setup() {
  REPO="${BATS_TEST_DIRNAME}/../../.."
  SCRIPT="${REPO}/scripts/pin-ibc-release.sh"
  WORK="$(mktemp -d)"
  STATE="${WORK}/state"
  CALLS="${WORK}/calls"
  mkdir -p "${WORK}/bin" "${STATE}"
  : >"${CALLS}"
  : >"${STATE}/assets"
  cat >"${WORK}/bin/gh" <<'STANDIN'
#!/usr/bin/env bash
# Stand-in for the GitHub CLI: only `release view` and `release download`.
set -u
state="${GH_STANDIN_STATE:?}"
printf '%s\n' "$*" >>"${GH_STANDIN_CALLS:?}"
[ "${1:-}" = "release" ] || { echo "stand-in gh: only 'release' is known, got: $*" >&2; exit 64; }
case "${2:-}" in
  view)
    if [ -f "${state}/fail.view" ]; then echo "HTTP 502: Server Error" >&2; exit 1; fi
    cat "${state}/assets"
    ;;
  download)
    if [ -f "${state}/fail.download" ]; then echo "HTTP 502: Server Error" >&2; exit 1; fi
    pattern="" dir=""
    shift 3
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --pattern) pattern="$2"; shift 2 ;;
        --dir) dir="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    grep -qxF -- "${pattern}" "${state}/assets" || { echo "no assets match the file pattern" >&2; exit 1; }
    mkdir -p "${dir}"
    printf 'zip bytes of %s\n' "${pattern}" >"${dir}/${pattern}"
    ;;
  *) echo "stand-in gh: unexpected: $*" >&2; exit 64 ;;
esac
STANDIN
  chmod +x "${WORK}/bin/gh"
  export PATH="${WORK}/bin:${PATH}" GH_STANDIN_STATE="${STATE}" GH_STANDIN_CALLS="${CALLS}"
  VERSIONS="${WORK}/versions.json"
  printf '%s\n' '{' \
    '  "schema_version": 1,' \
    '  "ibc": { "version": "3.24.2", "release_tag": "3.24.2-rocketedge.1", "repo": "RocketEdge/ibc", "sha256": "old" },' \
    '  "channels": { "stable": { "version": "10.50.1j" } }' \
    '}' >"${VERSIONS}"
  ORIGINAL="$(cat "${VERSIONS}")"
}

teardown() {
  rm -rf "${WORK}"
}

# assets NAME...: the asset names the stand-in release lists.
assets() {
  printf '%s\n' "$@" >"${STATE}/assets"
}

# sha_of NAME: the SHA-256 of the bytes the stand-in downloads for asset NAME.
sha_of() {
  printf 'zip bytes of %s\n' "$1" | sha256sum | cut -d' ' -f1
}

@test "a release built by release.yml pins IBCLinux-<tag>.zip, with the tag as the version" {
  assets IBCLinux-3.24.2-rocketedge.2.zip IBCLinux-3.24.2-rocketedge.2.zip.sha256 IBCWin-3.24.2-rocketedge.2.zip SHA256SUMS.txt
  run --separate-stderr "${SCRIPT}" 3.24.2-rocketedge.2 "${VERSIONS}"
  [ "$status" -eq 0 ]
  # Two fields: the SHA-256, then the asset pinned (detect-ibc-release.yml names it in its PR).
  [ "$output" = "$(sha_of IBCLinux-3.24.2-rocketedge.2.zip) IBCLinux-3.24.2-rocketedge.2.zip" ]
  [ "$(jq -r '.ibc.version' "${VERSIONS}")" = "3.24.2-rocketedge.2" ]
  [ "$(jq -r '.ibc.release_tag' "${VERSIONS}")" = "3.24.2-rocketedge.2" ]
  [ "$(jq -r '.ibc.sha256' "${VERSIONS}")" = "$(sha_of IBCLinux-3.24.2-rocketedge.2.zip)" ]
}

@test "a hand-uploaded release pins IBCLinux-<upstream>.zip, with the upstream version" {
  assets IBCLinux-3.24.2.zip IBCLinux-3.24.2.zip.sha256 IBCMacos-3.24.2.zip
  run --separate-stderr "${SCRIPT}" 3.24.2-rocketedge.1 "${VERSIONS}"
  [ "$status" -eq 0 ]
  [ "$output" = "$(sha_of IBCLinux-3.24.2.zip) IBCLinux-3.24.2.zip" ]
  [ "$(jq -r '.ibc.version' "${VERSIONS}")" = "3.24.2" ]
  [ "$(jq -r '.ibc.release_tag' "${VERSIONS}")" = "3.24.2-rocketedge.1" ]
  [ "$(jq -r '.ibc.sha256' "${VERSIONS}")" = "$(sha_of IBCLinux-3.24.2.zip)" ]
}

@test "the tag's name wins when a release carries both Linux zips" {
  assets IBCLinux-3.24.2.zip IBCLinux-3.24.2-rocketedge.3.zip
  run --separate-stderr "${SCRIPT}" 3.24.2-rocketedge.3 "${VERSIONS}"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.ibc.version' "${VERSIONS}")" = "3.24.2-rocketedge.3" ]
  grep -q -- '--pattern IBCLinux-3.24.2-rocketedge.3.zip' "${CALLS}"
  run ! grep -q -- '--pattern IBCLinux-3.24.2.zip' "${CALLS}"
}

@test "only the ibc keys change; the rest of versions.json is kept, and it stays valid JSON" {
  assets IBCLinux-3.24.2-rocketedge.2.zip
  "${SCRIPT}" 3.24.2-rocketedge.2 "${VERSIONS}" >/dev/null
  [ "$(jq -c 'del(.ibc.version, .ibc.release_tag, .ibc.sha256)' "${VERSIONS}")" = \
    "$(jq -c 'del(.ibc.version, .ibc.release_tag, .ibc.sha256)' <<<"${ORIGINAL}")" ]
  run ! ls "${WORK}"/versions.json.*
}

@test "the release is read from the repository versions.json names" {
  assets IBCLinux-3.24.2-rocketedge.2.zip
  "${SCRIPT}" 3.24.2-rocketedge.2 "${VERSIONS}" >/dev/null
  grep -q -- '^release view 3.24.2-rocketedge.2 -R RocketEdge/ibc ' "${CALLS}"
  grep -q -- '^release download 3.24.2-rocketedge.2 -R RocketEdge/ibc ' "${CALLS}"
}

@test "a release without a Linux zip fails and leaves versions.json as it was" {
  assets IBCWin-3.24.2-rocketedge.2.zip IBCLinux-3.24.2-rocketedge.9.zip
  run --separate-stderr "${SCRIPT}" 3.24.2-rocketedge.2 "${VERSIONS}"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"carries no IBCLinux-3.24.2-rocketedge.2.zip"* ]]
  [ "$(cat "${VERSIONS}")" = "${ORIGINAL}" ]
  assets IBCWin-3.24.2.zip
  run --separate-stderr "${SCRIPT}" 3.24.2-rocketedge.1 "${VERSIONS}"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"carries neither IBCLinux-3.24.2-rocketedge.1.zip nor IBCLinux-3.24.2.zip"* ]]
  [ "$(cat "${VERSIONS}")" = "${ORIGINAL}" ]
}

@test "a release after the first one without IBCLinux-<tag>.zip fails naming it, even with the upstream zip" {
  # Only 3.24.2-rocketedge.1 was uploaded by hand as upstream's bytes. A later release that
  # carries IBCLinux-<upstream>.zip alone was not built by release.yml from the fork: pinning it
  # would ship upstream IBC, without the fork's `Gateway dialog text:` line, as the fork's
  # release (review Y6).
  local tag
  for tag in 3.24.2-rocketedge.2 3.24.2-rocketedge.11 3.24.2-rocketedge.10 3.24.2-rocketedge.21; do
    assets IBCLinux-3.24.2.zip IBCLinux-3.24.2.zip.sha256
    : >"${CALLS}"
    run --separate-stderr "${SCRIPT}" "${tag}" "${VERSIONS}"
    [ "$status" -eq 1 ] || { echo "${tag}: ${status} ${output}"; false; }
    [[ "$stderr" == *"carries no IBCLinux-${tag}.zip"* ]] || { echo "${tag}: ${stderr}"; false; }
    [ "$(cat "${VERSIONS}")" = "${ORIGINAL}" ]
    run ! grep -q 'release download' "${CALLS}"
  done
}

@test "a failed asset listing or download fails and leaves versions.json as it was" {
  assets IBCLinux-3.24.2-rocketedge.2.zip
  : >"${STATE}/fail.view"
  run --separate-stderr "${SCRIPT}" 3.24.2-rocketedge.2 "${VERSIONS}"
  [ "$status" -eq 1 ]
  [ "$(cat "${VERSIONS}")" = "${ORIGINAL}" ]
  rm "${STATE}/fail.view"
  : >"${STATE}/fail.download"
  run --separate-stderr "${SCRIPT}" 3.24.2-rocketedge.2 "${VERSIONS}"
  [ "$status" -eq 1 ]
  [ "$(cat "${VERSIONS}")" = "${ORIGINAL}" ]
}

@test "a tag that is not <upstream>-rocketedge.<n> is refused before anything is asked" {
  local tag
  for tag in 3.24.2 3.24.2-rocketedge. 3.24.2-rocketedge.2x "3.24.2-rocketedge.2;true" v3.24.2-rocketedge.2 ""; do
    run --separate-stderr "${SCRIPT}" "${tag}" "${VERSIONS}"
    [ "$status" -eq 2 ]
    [[ "$stderr" == *"<upstream>-rocketedge.<n>"* ]]
  done
  [ ! -s "${CALLS}" ]
  [ "$(cat "${VERSIONS}")" = "${ORIGINAL}" ]
}

@test "detect-ibc-release.yml pins through the script, the tag passed in the environment" {
  local wf="${REPO}/.github/workflows/detect-ibc-release.yml"
  grep -q 'scripts/pin-ibc-release.sh "\$TAG"' "${wf}"
  grep -q 'TAG: \${{ steps.cmp.outputs.latest }}' "${wf}"
  # The pull request names the asset that was pinned, the script's second output field.
  grep -q 'asset="\${out#\* }"' "${wf}"
  grep -q 'Linux zip `\${{ env.asset }}`' "${wf}"
  # The download and the JSON edit live in the tested script, not in the workflow.
  run ! grep -q 'gh release download' "${wf}"
  run ! grep -q "jq --arg" "${wf}"
}
