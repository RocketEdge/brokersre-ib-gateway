#!/usr/bin/env bats
# Tests that keep the workflows' security-relevant settings in step. Needs bash and awk:
#   tests/.bats-core/bin/bats tests/bats/ci
#
# Workflows cannot be run from a checkout, and several of their settings are easy to change
# on one side only: the gate flags live in three files, the cron strings in two places, the
# scanner version on every scanner step. Each property below is asserted on the real files
# and, where a regression has a known shape, on a copy with that regression put back in (the
# check must then fail).
#
# The steps are read by workflow-steps.awk (this directory), which relies on the files'
# layout; the first test pins what it finds, so a layout change cannot turn every other test
# into a check of nothing.
#
# "Must not be there" is written `run ! grep ...`: a bare `! command` that is not the last
# line of a test never fails it (bash exempts negated commands from errexit).

bats_require_minimum_version 1.5.0 # `run !`

setup() {
  ROOT="${BATS_TEST_DIRNAME}/../../.."
  WF="${ROOT}/.github/workflows"
  LISTER="${BATS_TEST_DIRNAME}/workflow-steps.awk"
  WORK="$(mktemp -d)"
  # The Trivy release every scanner step must ask for (invariant 1: every input is pinned).
  TRIVY_VERSION="v0.76.2"
  # Workflows whose scanner steps must carry that version.
  VERSION_PINNED=(ci.yml publish.yml rebuild.yml)
}

teardown() {
  rm -rf "${WORK}"
}

# steps FILE: the facts of every step, tab separated (step number, key, value).
steps() {
  awk -f "${LISTER}" "$1"
}

# step_run FILE NAME: the script lines of the first step called NAME (nothing when none is).
step_run() {
  local n
  n="$(steps "$1" | awk -F '\t' -v name="$2" '$2 == "name" && $3 == name { print $1; exit }')"
  [ -n "${n}" ] || return 0
  steps "$1" | awk -F '\t' -v step="${n}" '$1 == step && $2 == "run" { print $3 }'
}

# scanner_steps FILE: the numbers of the steps that run the scanner action.
scanner_steps() {
  steps "$1" | awk -F '\t' '$2 == "uses" && $3 ~ /^aquasecurity\/trivy-action@/ { print $1 }'
}

# value FILE STEP KEY: the value of one key of one step (empty when the step has no such key).
value() {
  steps "$1" | awk -F '\t' -v step="$2" -v key="$3" '$1 == step && $2 == key { print $3 }'
}

# gate_steps FILE: the scanner steps that can fail the job (exit-code 1).
gate_steps() {
  local n
  for n in $(scanner_steps "$1"); do
    if [ "$(value "$1" "${n}" with.exit-code)" = 1 ]; then echo "${n}"; fi
  done
}

# gate_problems FILE: print what is wrong with the gate steps of FILE; fail when anything is.
# A gate is: OS packages only, CRITICAL and HIGH, fixed findings only; and when it writes SARIF,
# limit-severities-for-sarif, without which the scanner action drops the severity filter.
gate_problems() {
  local file="$1" n key want got bad=0
  for n in $(gate_steps "${file}"); do
    for key in with.severity=CRITICAL,HIGH with.ignore-unfixed=true with.vuln-type=os; do
      want="${key#*=}"
      got="$(value "${file}" "${n}" "${key%%=*}")"
      if [ "${got}" != "${want}" ]; then
        echo "$(basename "${file}") step ${n}: ${key%%=*} is '${got}', expected '${want}'"
        bad=1
      fi
    done
    if [ "$(value "${file}" "${n}" with.format)" = sarif ] \
      && [ "$(value "${file}" "${n}" with.limit-severities-for-sarif)" != true ]; then
      echo "$(basename "${file}") step ${n}: a SARIF gate without limit-severities-for-sarif ignores its severities"
      bad=1
    fi
  done
  return "${bad}"
}

# unpinned_actions FILE: print every `uses` that is not `<action>@<40 hex> # v<version>`.
unpinned_actions() {
  steps "$1" | awk -F '\t' '$2 == "uses" && $3 !~ /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.\/-]+@[0-9a-f]+ # v[0-9]+(\.[0-9]+)*$/ { print $3 }
    $2 == "uses" && $3 ~ /@[0-9a-f]+ # v/ { split($3, part, /[@ ]/); if (length(part[2]) != 40) print $3 }'
}

# pasted_expressions FILE: print every script line that holds a ${{ }} expression.
pasted_expressions() {
  steps "$1" | awk -F '\t' '$2 == "run" && index($3, "${{") > 0 { print "step " $1 ": " $3 }'
}

# cron_schedule FILE / cron_conditions FILE: the cron strings that start the workflow, and
# the ones its job conditions compare github.event.schedule with.
cron_schedule() {
  sed -n -E 's/^ +- cron: *"([^"]*)" *$/\1/p' "$1" | sort
}
cron_conditions() {
  grep -o "github\.event\.schedule == '[^']*'" "$1" | sed -E "s/^[^']*'([^']*)'$/\1/" | sort -u
}

@test "the step lister reads the workflows: the expected scanner steps and gates are found" {
  [ "$(scanner_steps "${WF}/ci.yml" | wc -l)" -eq 3 ]
  [ "$(gate_steps "${WF}/ci.yml" | wc -l)" -eq 1 ]
  [ "$(scanner_steps "${WF}/publish.yml" | wc -l)" -eq 5 ]
  [ "$(gate_steps "${WF}/publish.yml" | wc -l)" -eq 2 ]
  [ "$(scanner_steps "${WF}/rebuild.yml" | wc -l)" -eq 2 ]
  [ "$(gate_steps "${WF}/rebuild.yml" | wc -l)" -eq 0 ]
}

@test "every gate has the same flags: OS packages, CRITICAL and HIGH, fixed findings only" {
  run gate_problems "${WF}/ci.yml"
  [ "$status" -eq 0 ]
  run gate_problems "${WF}/publish.yml"
  [ "$status" -eq 0 ]
}

@test "a gate with one flag changed is caught" {
  sed 's/severity: CRITICAL,HIGH/severity: CRITICAL/' "${WF}/publish.yml" > "${WORK}/publish.yml"
  run gate_problems "${WORK}/publish.yml"
  [ "$status" -eq 1 ]
  [[ "$output" == *"with.severity"* ]]
  sed 's/ignore-unfixed: true/ignore-unfixed: false/' "${WF}/ci.yml" > "${WORK}/ci.yml"
  run gate_problems "${WORK}/ci.yml"
  [ "$status" -eq 1 ]
  sed 's/vuln-type: os$/vuln-type: os,library/' "${WF}/publish.yml" > "${WORK}/publish.yml"
  run gate_problems "${WORK}/publish.yml"
  [ "$status" -eq 1 ]
}

@test "a SARIF gate without limit-severities-for-sarif is caught (it would fail on any severity)" {
  grep -q 'limit-severities-for-sarif: "true"' "${WF}/ci.yml"
  grep -v 'limit-severities-for-sarif' "${WF}/ci.yml" > "${WORK}/ci.yml"
  run gate_problems "${WORK}/ci.yml"
  [ "$status" -eq 1 ]
  [[ "$output" == *"limit-severities-for-sarif"* ]]
}

@test "the publish gates read linux/amd64 and linux/arm64 of the pushed digest from the registry" {
  platforms=""
  for n in $(gate_steps "${WF}/publish.yml"); do
    [ "$(value "${WF}/publish.yml" "${n}" env.TRIVY_IMAGE_SRC)" = remote ]
    [ "$(value "${WF}/publish.yml" "${n}" with.format)" = json ]
    [[ "$(value "${WF}/publish.yml" "${n}" with.image-ref)" == *'steps.push.outputs.digest'* ]]
    platforms+="$(value "${WF}/publish.yml" "${n}" env.TRIVY_PLATFORM) "
  done
  [ "${platforms}" = "linux/amd64 linux/arm64 " ]
  # Each gate's report is checked against the platform it was asked for.
  grep -q 'scripts/check-report-arch.sh trivy-os-amd64.json linux/amd64' "${WF}/publish.yml"
  grep -q 'scripts/check-report-arch.sh trivy-os-arm64.json linux/arm64' "${WF}/publish.yml"
}

@test "the daily scan reads both platforms with the gate's flags, and never fails on a finding" {
  platforms=""
  for n in $(scanner_steps "${WF}/rebuild.yml"); do
    [ "$(value "${WF}/rebuild.yml" "${n}" with.severity)" = "CRITICAL,HIGH" ]
    [ "$(value "${WF}/rebuild.yml" "${n}" with.ignore-unfixed)" = true ]
    [ "$(value "${WF}/rebuild.yml" "${n}" with.vuln-type)" = os ]
    [ "$(value "${WF}/rebuild.yml" "${n}" with.format)" = json ]
    [ "$(value "${WF}/rebuild.yml" "${n}" with.exit-code)" = 0 ]
    [ "$(value "${WF}/rebuild.yml" "${n}" env.TRIVY_IMAGE_SRC)" = remote ]
    platforms+="$(value "${WF}/rebuild.yml" "${n}" env.TRIVY_PLATFORM) "
  done
  [ "${platforms}" = "linux/amd64 linux/arm64 " ]
  grep -q 'scripts/check-report-arch.sh os-amd64.json linux/amd64' "${WF}/rebuild.yml"
  grep -q 'scripts/check-report-arch.sh os-arm64.json linux/arm64' "${WF}/rebuild.yml"
}

@test "every scanner step asks for the pinned Trivy version" {
  for name in "${VERSION_PINNED[@]}"; do
    for n in $(scanner_steps "${WF}/${name}"); do
      [ "$(value "${WF}/${name}" "${n}" with.version)" = "${TRIVY_VERSION}" ]
    done
  done
  # A scanner step without the pin is caught.
  grep -v "version: ${TRIVY_VERSION}" "${WF}/rebuild.yml" > "${WORK}/rebuild.yml"
  first="$(scanner_steps "${WORK}/rebuild.yml" | head -n 1)"
  [ -z "$(value "${WORK}/rebuild.yml" "${first}" with.version)" ]
}

@test "a scanner step that is not a gate cannot fail the publish" {
  for n in $(scanner_steps "${WF}/publish.yml"); do
    if [ "$(value "${WF}/publish.yml" "${n}" with.exit-code)" = 1 ]; then continue; fi
    [ "$(value "${WF}/publish.yml" "${n}" continue-on-error)" = true ]
  done
}

@test "every action in publish.yml and rebuild.yml is pinned by commit, with its version as a comment" {
  for name in publish.yml rebuild.yml; do
    [ "$(steps "${WF}/${name}" | awk -F '\t' '$2 == "uses"' | wc -l)" -ge 2 ]
    run unpinned_actions "${WF}/${name}"
    [ -z "$output" ]
  done
}

@test "an action pinned by tag, by a short hash or without the version comment is caught" {
  sed -E 's/(actions\/checkout)@[0-9a-f]{40} # (v[0-9.]+)/\1@\2/' "${WF}/rebuild.yml" > "${WORK}/tag.yml"
  run unpinned_actions "${WORK}/tag.yml"
  [[ "$output" == *"actions/checkout@v"* ]]
  sed -E 's/(actions\/checkout)@([0-9a-f]{7})[0-9a-f]{33} #/\1@\2 #/' "${WF}/rebuild.yml" > "${WORK}/short.yml"
  run unpinned_actions "${WORK}/short.yml"
  [[ "$output" == *"actions/checkout@"* ]]
  sed -E 's/(actions\/checkout@[0-9a-f]{40}) # v[0-9.]+/\1/' "${WF}/rebuild.yml" > "${WORK}/bare.yml"
  run unpinned_actions "${WORK}/bare.yml"
  [[ "$output" == *"actions/checkout@"* ]]
}

@test "no expression is pasted into a script of publish.yml or rebuild.yml" {
  for name in publish.yml rebuild.yml; do
    [ "$(steps "${WF}/${name}" | awk -F '\t' '$2 == "run"' | wc -l)" -ge 5 ]
    run pasted_expressions "${WF}/${name}"
    [ -z "$output" ]
  done
  # The shape of the defect this guards against: the channel pasted into a script.
  sed 's/docker buildx bake "\$CHANNEL"/docker buildx bake ${{ matrix.channel }}/' "${WF}/publish.yml" > "${WORK}/publish.yml"
  run pasted_expressions "${WORK}/publish.yml"
  [[ "$output" == *'${{ matrix.channel }}'* ]]
}

@test "the channel list reaches the plan through the environment and a tested script" {
  plan="$(steps "${WF}/publish.yml" | awk -F '\t' '$2 == "id" && $3 == "plan" { print $1 }')"
  [ -n "${plan}" ]
  [[ "$(value "${WF}/publish.yml" "${plan}" env.RAW)" == *'inputs.channels'* ]]
  steps "${WF}/publish.yml" | awk -F '\t' -v step="${plan}" '$1 == step && $2 == "run"' | grep -q 'scripts/publish-channels.sh "\$RAW"'
  grep -q 'docker buildx bake --print stable latest | scripts/check-bake-tags.sh' "${WF}/publish.yml"
}

@test "publishes are serialised per channel, not per workflow; scans per channel" {
  # A workflow-level group let a one-channel rebuild request replace a pending two-channel run.
  run ! grep -q '^concurrency:' "${WF}/publish.yml"
  grep -q '^      group: publish-\${{ matrix.channel }}$' "${WF}/publish.yml"
  grep -A1 '^      group: publish-\${{ matrix.channel }}$' "${WF}/publish.yml" | grep -q 'cancel-in-progress: false'
  grep -q '^      group: rebuild-scan-\${{ matrix.channel }}$' "${WF}/rebuild.yml"
  grep -A1 '^      group: rebuild-scan-\${{ matrix.channel }}$' "${WF}/rebuild.yml" | grep -q 'cancel-in-progress: false'
}

@test "the publish build reads and writes no build cache" {
  # A cached `apt-get upgrade` layer would make an OS-patch rebuild publish yesterday's packages.
  run ! grep -q -e 'cache-from' -e 'cache-to' "${WF}/publish.yml"
}

@test "the cron strings of rebuild.yml are the same in the schedule and in the job conditions" {
  [ "$(cron_schedule "${WF}/rebuild.yml" | wc -l)" -eq 2 ]
  [ "$(cron_schedule "${WF}/rebuild.yml")" = "$(cron_conditions "${WF}/rebuild.yml")" ]
  # Editing one side only is caught: the job would silently never run.
  sed 's/- cron: "30 5 \* \* \*"/- cron: "45 5 * * *"/' "${WF}/rebuild.yml" > "${WORK}/rebuild.yml"
  [ "$(cron_schedule "${WORK}/rebuild.yml")" != "$(cron_conditions "${WORK}/rebuild.yml")" ]
}

@test "the documented signing identity is anchored to the main branch" {
  # `...publish.yml@` alone would accept a signature made by this workflow file on any branch.
  run ! grep -q "publish.yml@'" "${WF}/publish.yml"
  grep -q 'publish.yml@refs/heads/main\$' "${WF}/publish.yml"
  run ! grep -q "publish.yml@'" "${ROOT}/docs/evidence.md"
  grep -q 'publish.yml@refs/heads/main\$' "${ROOT}/docs/evidence.md"
}

@test "CI builds the test image with the build helper, so main builds while IBKR is ahead of the pin" {
  # A bake build of the pin failed every pull request from the day IBKR replaced stable 10.50.1g
  # (2026-11-17) unless the private archive held the pinned installer (ADR 0018).
  run awk '/^  build-test:/ { job = 1; next } /^  [a-z-]+:$/ { job = 0 } job' "${WF}/ci.yml"
  [[ "$output" == *"scripts/build-image.sh --channel stable --platform linux/amd64 --tag \"\$TEST_IMAGE\""* ]]
  [[ "$output" != *"docker buildx bake stable"* ]]
  [[ "$output" != *"prefetch-installers.sh"* ]]
  [[ "$output" != *"ARCHIVE_READ_TOKEN"* ]]
  # The build helper's smoke test runs (no --no-smoke), and the rest of the job still does.
  [[ "$output" != *"--no-smoke"* ]]
  [[ "$output" == *"tests/bats/run-in-image.sh \"\$TEST_IMAGE\""* ]]
  [[ "$output" == *"tests/container/run.sh"* ]]
}

@test "CI lints the helper's Dockerfile and checks build_datetime in versions.json" {
  grep -q 'dockerfile: scripts/build-helper/Dockerfile' "${WF}/ci.yml"
  grep -q 'build_datetime' "${WF}/ci.yml"
}

@test "CI shellchecks and formats every tracked .sh and .bash file, the list taken from git" {
  # Hand-written globs left tests/bats/unit/socat-server.bash and tests/bats/ci/fake-installer.bash
  # out of both checks (review of #48). The two lint lines of ci.yml run here with stand-ins for
  # shellcheck and docker that print the files they are given; those must be what git tracks.
  if ! git -C "${ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
      echo "a git work tree is required on GitHub Actions" >&2
      false
    fi
    skip "needs git and a work tree"
  fi
  mkdir "${WORK}/bin"
  printf '%s\n' '#!/usr/bin/env bash' \
    'for a in "$@"; do case "${a}" in -*) ;; *) printf "%s\n" "${a}" ;; esac; done' >"${WORK}/bin/shellcheck"
  # The files follow shfmt's last flag, -d.
  printf '%s\n' '#!/usr/bin/env bash' \
    'while [ "$#" -gt 0 ] && [ "$1" != -d ]; do shift; done' 'shift' 'printf "%s\n" "$@"' >"${WORK}/bin/docker"
  chmod +x "${WORK}/bin/shellcheck" "${WORK}/bin/docker"
  git -C "${ROOT}" ls-files -- '*.sh' '*.bash' | sort >"${WORK}/tracked"
  grep -qx 'tests/bats/unit/socat-server.bash' "${WORK}/tracked"
  grep -qx 'tests/bats/ci/fake-installer.bash' "${WORK}/tracked"
  line="$(step_run "${WF}/ci.yml" shellcheck | grep 'shellcheck -x')"
  [ -n "${line}" ]
  (cd "${ROOT}" && PATH="${WORK}/bin:${PATH}" bash -c "${line}") | sort >"${WORK}/shellchecked"
  diff "${WORK}/tracked" "${WORK}/shellchecked"
  line="$(step_run "${WF}/ci.yml" 'shfmt (diff only)')"
  [ -n "${line}" ]
  (cd "${ROOT}" && PATH="${WORK}/bin:${PATH}" bash -c "${line}") | sort >"${WORK}/formatted"
  diff "${WORK}/tracked" "${WORK}/formatted"
}

@test "pre-commit shellchecks and formats .sh and .bash files" {
  grep -c 'files: \\.(sh|bash)\$' "${ROOT}/.pre-commit-config.yaml" | grep -qx 2
}

@test "CI runs the PowerShell build wrapper's Pester tests under both editions and its analyzer" {
  run awk '/^  build-image-ps1:/ { job = 1; next } /^  [a-z-]+:$/ { job = 0 } job' "${WF}/ci.yml"
  [[ "$output" == *"runs-on: windows-latest"* ]]
  [[ "$output" == *"shell: [powershell, pwsh]"* ]]
  [[ "$output" == *"\$config.Run.Path = 'scripts/tests'"* ]]
  [[ "$output" == *"Invoke-ScriptAnalyzer -Path scripts -Recurse -Settings windows/PSScriptAnalyzerSettings.psd1"* ]]
}

@test "CI says in a notice when the image it built is not qualified, naming the built version and the pin" {
  run awk '/^  build-test:/ { job = 1; next } /^  [a-z-]+:$/ { job = 0 } job' "${WF}/ci.yml"
  [[ "$output" == *"qualified_by_project: no"* ]]
  [[ "$output" == *"::notice title="* ]]
  [[ "$output" == *"jq -r .channels.stable.version versions.json"* ]]
  # The notice is the step's own text: no expression is pasted into the script.
  run awk '/^  build-test:/ { job = 1; next } /^  [a-z-]+:$/ { job = 0 } job && /::notice/' "${WF}/ci.yml"
  [[ "$output" != *'${{'* ]]
}

@test "publish.yml hands every variable of bake-env.sh, the build stamps included, to the push step" {
  # The push step's `docker buildx bake` sees only what "Resolve build variables" wrote to
  # GITHUB_ENV. A list of names written out by hand lost STABLE_BUILD_STAMP and
  # LATEST_BUILD_STAMP, so the published 10.50.1j image of 2026-12-04 carried an empty
  # com.rocketedge.brokersre.ibkr.build_stamp and its build skipped the post-install stamp
  # check. The step's own script runs here, in a sandbox, against the real versions.json.
  if ! command -v jq >/dev/null 2>&1; then
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
      echo "jq is not installed on the runner"
      return 1
    fi
    skip "needs jq (scripts/bake-env.sh)"
  fi
  script="$(step_run "${WF}/publish.yml" 'Resolve build variables')"
  [[ "${script}" == *'GITHUB_ENV'* ]]
  : >"${WORK}/env"
  : >"${WORK}/out"
  (cd "${ROOT}" && CHANNEL=stable REBUILD=false GITHUB_ENV="${WORK}/env" GITHUB_OUTPUT="${WORK}/out" \
    bash -euo pipefail -c "${script}")
  exports="$(cd "${ROOT}" && scripts/bake-env.sh)"
  eval "${exports}"
  names="$(sed -n -E 's/^export ([A-Z0-9_]+)=.*/\1/p' <<<"${exports}")"
  [[ "${names}" == *STABLE_BUILD_STAMP* ]]
  missing=""
  for name in ${names}; do
    if [ "${name}" = CREATED ]; then
      # The build time: the step's own run of bake-env.sh may be a second earlier.
      grep -qE '^CREATED=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$' "${WORK}/env" || missing+=" CREATED"
    elif ! grep -qxF "${name}=${!name}" "${WORK}/env"; then
      missing+=" ${name}"
    fi
  done
  echo "not handed on:${missing}"
  [ -z "${missing}" ]
}
