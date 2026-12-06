#!/usr/bin/env bats
# The IBC pattern table (rootfs/etc/brokersre/ibc-patterns.tsv) has a second reader. The
# image matches each row with bash's [[ =~ ]] (glibc's extended regular expressions); the
# BrokerSRE reliability agent vendors the table, and its test (test_ibc_log_patterns.py) splits
# each row on tabs, compiles the regex with Python's re and expects the image and the agent to
# label every fixture line alike. A construct only one of the two reads breaks that agreement
# quietly: Python reads the POSIX class `[[:space:]]` as the set `[[:space:]` followed by a
# literal `]` (with nothing but a FutureWarning), so the session_expired row never matched
# there (review nit on H4, 2026-12-06). Here every row must compile under Python with warnings
# as errors, and Python must label IBKR's expiry lines as the image's classifier does
# (tests/bats/unit/classify.bats holds the image's side).
# Needs python3 (the GitHub runner has it). Elsewhere a missing python3 skips the tests; on
# GitHub Actions it fails them, so CI cannot pass by skipping:
#   tests/.bats-core/bin/bats tests/bats/ci/ibc-patterns-python.bats

bats_require_minimum_version 1.5.0 # `run --separate-stderr`

setup() {
  TABLE="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/ibc-patterns.tsv"
  EXPIRY_TEXT='Connection to server failed: The security tokens associated with your login credentials have expired (routinely) in accordance with our security protocols. Please manually enter your username and password to access IBKR Gateway.'
  PREFIX='2026-12-06 07:18:18:745 IBC: Gateway dialog text: '
}

# require_python: succeed when python3 is installed; otherwise skip the test, except on GitHub
# Actions, where a missing python3 fails it.
require_python() {
  if command -v python3 >/dev/null 2>&1; then
    return 0
  fi
  if [ "${GITHUB_ACTIONS:-}" = true ]; then
    echo "python3 is not installed on the runner"
    return 1
  fi
  skip "python3 is not installed here; the lint job of ci.yml runs this test"
}

# python_events LINE...: print, for each line, the event of the first row whose regex Python's
# re finds in it (as the agent's test reads the table), or `-` when no row matches. Warnings
# are errors, so a regex Python reads differently from glibc fails here.
python_events() {
  python3 -W error -c '
import pathlib
import re
import sys

rows = []
for raw in pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines():
    if raw and not raw.startswith("#"):
        event, regex, _phase, _level = raw.split("\t")
        rows.append((event, re.compile(regex)))
for line in sys.argv[2:]:
    print(next((event for event, rx in rows if rx.search(line)), "-"))
' "${TABLE}" "$@"
}

@test "every row of the IBC pattern table compiles under Python's re without a warning" {
  require_python
  run --separate-stderr python_events
  [ "$status" -eq 0 ] || { echo "${stderr}"; false; }
  [ -z "$output" ]
}

@test "Python's re labels IBKR's expiry session_expired, also with a word masked by the IBC fork" {
  require_python
  run --separate-stderr python_events \
    "${PREFIX}${EXPIRY_TEXT}" \
    "${PREFIX}${EXPIRY_TEXT/ your / [USERNAME] }" \
    "${PREFIX}${EXPIRY_TEXT/ security / [USERNAME] }" \
    "${PREFIX}${EXPIRY_TEXT/ your login / [USERNAME] [USERNAME] }" \
    '<html><body>Connection to server failed: The security  tokens	associated with   your login credentials have expired' \
    "${PREFIX}${EXPIRY_TEXT/ your login / [USERNAME] }" \
    "${PREFIX}The security tokens associated with your login credentials will expire on Sunday"
  [ "$status" -eq 0 ] || { echo "${stderr}"; false; }
  [ "$output" == $'session_expired\nsession_expired\nsession_expired\nsession_expired\nsession_expired\n-\n-' ]
}
