#!/usr/bin/env bats
# The IBC release versions.json pins must write the line H4 reads (ADR 0020). IB Gateway 10.50
# shows IBKR's session-expiry message outside the dialog's labels, and only the RocketEdge IBC
# fork from 3.24.2-rocketedge.2 on logs it, as `IBC: Gateway dialog text: ...` (RocketEdge/ibc
# pull request #1). With an earlier IBC the session_expired row can match only a label echo,
# which the real dialog does not produce, so H4 is switched on and never fires (review Y1 of
# #75). The test reads the pin, not the jar: the image has no unzip or Java of its own to look
# inside IBC.jar, and the fork's release workflow builds every rocketedge.N >= 2 from the
# tagged source that carries the line.
#   tests/.bats-core/bin/bats tests/bats/ci/ibc-pin.bats

setup() {
  VERSIONS="${BATS_TEST_DIRNAME}/../../../versions.json"
}

@test "versions.json pins a release of the IBC fork that logs the Gateway dialog text (rocketedge.2 or later)" {
  local repo tag
  repo="$(jq -er '.ibc.repo' "${VERSIONS}")"
  tag="$(jq -er '.ibc.release_tag' "${VERSIONS}")"
  [ "${repo}" = "RocketEdge/ibc" ]
  [[ "${tag}" =~ ^[0-9]+\.[0-9]+\.[0-9]+-rocketedge\.([2-9]|[1-9][0-9]+)$ ]]
}

@test "versions.json pins the fork's own build of that release, not upstream's zip" {
  local tag version
  tag="$(jq -er '.ibc.release_tag' "${VERSIONS}")"
  version="$(jq -er '.ibc.version' "${VERSIONS}")"
  # pin-ibc-release.sh sets the version to the tag when the release carries IBCLinux-<tag>.zip,
  # the zip the fork's release workflow builds (the Dockerfile downloads IBCLinux-<version>.zip).
  [ "${version}" = "${tag}" ]
}
