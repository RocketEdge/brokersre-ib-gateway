#!/usr/bin/env bats
# Unit tests for screenshot.sh: a picture of the Gateway's virtual screen, kept on the log
# volume, for the moment when a window nobody handles blocks the login. The image has no
# screenshot tool and gets none: Xvfb itself can keep its framebuffer in a file (XWD format),
# and a screenshot is a copy of that file. Opt-in (SCREENSHOTS=yes): the screen can show the
# username, so nothing is written unless the operator asked for it.

bats_require_minimum_version 1.5.0

setup() {
  : "${BROKERSRE_LIB:?set BROKERSRE_LIB to rootfs/usr/local/lib/brokersre}"
  WORK="$(mktemp -d)"
  export LOG_DIR="${WORK}/logs" RUN_DIR="${WORK}/run" BOOT_ID="0123456789abcdef"
  mkdir -p "${LOG_DIR}" "${RUN_DIR}/xvfb"
  FB="${RUN_DIR}/xvfb/Xvfb_screen0"
  # Not a real image: 4 KiB of known bytes are enough to prove a byte-exact copy.
  head -c 4096 /dev/urandom >"${FB}"
  SCREENS="${LOG_DIR}/screens"
  EVENTS="${LOG_DIR}/events/events.jsonl"
  unset SCREENSHOTS SCREENSHOT_KEEP SCREENSHOT_MIN_INTERVAL_S SCREENSHOT_NOW
}

teardown() {
  chmod -R u+rwx "${WORK}" 2>/dev/null || true
  rm -rf "${WORK}"
}

# shot ARGS...: call one function of screenshot.sh in a fresh shell with nounset.
shot() {
  bash -uc "source '${BROKERSRE_LIB}/log.sh'; source '${BROKERSRE_LIB}/screenshot.sh'; \"\$@\"" _ "$@"
}

# files: the screenshots on the volume, oldest first, one name per line.
files() {
  if [ -d "${SCREENS}" ]; then find "${SCREENS}" -maxdepth 1 -name '*.xwd' -printf '%f\n' | sort; fi
}

@test "off by default: nothing is saved and nothing is said" {
  run shot screenshot_save unknown_window
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -z "$(files)" ]
}

@test "SCREENSHOTS=yes saves the framebuffer byte for byte, private, under a timestamped name" {
  SCREENSHOTS=yes SCREENSHOT_NOW=1794441600 run shot screenshot_save unknown_window
  [ "$status" -eq 0 ]
  [ "$(files)" == "20261112T000000Z-unknown_window.xwd" ]
  cmp "${FB}" "${SCREENS}/20261112T000000Z-unknown_window.xwd"
  [ "$(stat -c %a "${SCREENS}/20261112T000000Z-unknown_window.xwd")" == "600" ]
  [ "$(stat -c %a "${SCREENS}")" == "700" ]
  [ -z "$(find "${SCREENS}" -name '*.tmp*')" ]
}

@test "the saved screenshot is announced with its file, reason and size, and nothing else" {
  SCREENSHOTS=yes SCREENSHOT_NOW=1794441600 run shot screenshot_save login_stalled
  [ "${#lines[@]}" -eq 1 ]
  echo "${lines[0]}" | jq -e '.event == "screenshot_saved" and .src == "xvfb" and .level == "info"' >/dev/null
  echo "${lines[0]}" | jq -e '.data.file == "screens/20261112T000000Z-login_stalled.xwd" and .data.reason == "login_stalled" and .data.bytes == "4096"' >/dev/null
}

@test "without a framebuffer file (Xvfb runs without one) nothing is saved and nothing is said" {
  rm -f "${FB}"
  SCREENSHOTS=yes run shot screenshot_save unknown_window
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -z "$(files)" ]
}

@test "the reason reaches the file name only as letters, digits, underscore and hyphen" {
  SCREENSHOTS=yes SCREENSHOT_NOW=1794441600 run shot screenshot_save '../../etc/Passwd x;$(id)'
  [ "$status" -eq 0 ]
  [ "$(files)" == "20261112T000000Z-etcasswdxid.xwd" ]
  # Nothing was written outside the screens directory.
  [ "$(find "${WORK}" -name '*.xwd' | wc -l)" == "1" ]
  SCREENSHOTS=yes SCREENSHOT_NOW=1794445200 run shot screenshot_save ''
  [ "$(files | tail -n 1)" == "20261112T010000Z-manual.xwd" ]
}

@test "a second screenshot within SCREENSHOT_MIN_INTERVAL_S is skipped without a word" {
  SCREENSHOTS=yes SCREENSHOT_NOW=1000 shot screenshot_save unknown_window >/dev/null
  SCREENSHOTS=yes SCREENSHOT_NOW=1059 run shot screenshot_save unknown_window
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(files | wc -l)" == "1" ]
  SCREENSHOTS=yes SCREENSHOT_NOW=1060 run shot screenshot_save unknown_window
  [ "$(files | wc -l)" == "2" ]
  # The interval can be set; 0 means every call saves.
  SCREENSHOTS=yes SCREENSHOT_MIN_INTERVAL_S=0 SCREENSHOT_NOW=1061 run shot screenshot_save unknown_window
  [ "$(files | wc -l)" == "3" ]
}

@test "only the newest SCREENSHOT_KEEP screenshots are kept" {
  for now in 1000 2000 3000 4000; do
    SCREENSHOTS=yes SCREENSHOT_KEEP=2 SCREENSHOT_NOW="${now}" shot screenshot_save unknown_window >/dev/null
  done
  [ "$(files | wc -l)" == "2" ]
  [ "$(files | head -n 1)" == "19700101T005000Z-unknown_window.xwd" ]
  [ "$(files | tail -n 1)" == "19700101T010640Z-unknown_window.xwd" ]
}

@test "a bad SCREENSHOT_KEEP or interval falls back to the default instead of deleting everything" {
  for now in 1000 2000 3000; do
    SCREENSHOTS=yes SCREENSHOT_KEEP=none SCREENSHOT_MIN_INTERVAL_S=soon SCREENSHOT_NOW="${now}" shot screenshot_save unknown_window >/dev/null
  done
  [ "$(files | wc -l)" == "3" ]
}

@test "a screens directory that cannot be written is reported and never fails the caller" {
  : >"${SCREENS}"
  SCREENSHOTS=yes run shot screenshot_save unknown_window
  [ "$status" -eq 0 ]
  echo "${lines[0]}" | jq -e '.event == "screenshot_failed" and .level == "warn" and .src == "xvfb"' >/dev/null
}

@test "a time of the last screenshot that cannot be written says nothing on stderr; the picture is saved" {
  # bash opens a redirect's file before a later 2>/dev/null applies: `printf >.last
  # 2>/dev/null` put bash's own "Permission denied" into the container's output (JSON only).
  if [ "$(id -u)" -eq 0 ]; then skip "root writes a file of mode 0444"; fi
  mkdir -p "${SCREENS}"
  printf '1000\n' >"${SCREENS}/.last"
  chmod 0444 "${SCREENS}/.last"
  SCREENSHOTS=yes SCREENSHOT_NOW=1794441600 run --separate-stderr shot screenshot_save unknown_window
  [ "$status" -eq 0 ]
  [ -z "$stderr" ] || {
    echo "stderr: ${stderr}"
    false
  }
  [ "$(files)" == "20261112T000000Z-unknown_window.xwd" ]
  [ "${#lines[@]}" -eq 1 ]
  echo "${lines[0]}" | jq -e '.event == "screenshot_saved"' >/dev/null
  [ "$(cat "${SCREENS}/.last")" == "1000" ]
}

@test "screenshot.sh as a command takes one screenshot now" {
  SCREENSHOTS=yes SCREENSHOT_NOW=1794441600 run "${BROKERSRE_LIB}/screenshot.sh"
  [ "$status" -eq 0 ]
  [ "$(files)" == "20261112T000000Z-manual.xwd" ]
  SCREENSHOTS=yes SCREENSHOT_NOW=1794445200 run "${BROKERSRE_LIB}/screenshot.sh" before_restart
  [ "$(files | tail -n 1)" == "20261112T010000Z-before_restart.xwd" ]
}

@test "as a command with SCREENSHOTS off it says how to switch them on and changes nothing" {
  run "${BROKERSRE_LIB}/screenshot.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"SCREENSHOTS=yes"* ]]
  [ -z "$(files)" ]
}

# --- the two moments a screenshot is taken by itself -----------------------------------------

@test "classifier: a window IBC has no handler for is photographed" {
  # Reported at once here; the test after this one covers the grace period.
  export SCREENSHOTS=yes SCREENSHOT_NOW=1794441600 UNKNOWN_WINDOW_GRACE_S=0
  printf '%s\n' '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Hunter2 Promo Offer 12345; event=Opened' \
    | IBC_PATTERNS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/ibc-patterns.tsv" \
      IBC_KNOWN_WINDOWS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/known-windows.txt" \
      "${BROKERSRE_LIB}/classify-ibc-log.sh" >/dev/null
  # The copy runs beside the classifier, which must never wait for a volume: poll for it.
  for _ in $(seq 1 50); do
    if [ -n "$(files)" ] && grep -q '"event":"screenshot_saved"' "${EVENTS}" 2>/dev/null; then break; fi
    sleep 0.1
  done
  [ "$(files)" == "20261112T000000Z-unknown_window.xwd" ]
  jq -e 'select(.event == "screenshot_saved") | .data.reason == "unknown_window"' "${EVENTS}" >/dev/null
  # The window title never reaches the file name or the event.
  ! grep -q -i 'promo' "${EVENTS}" || false
}

@test "classifier: the picture is taken when the window is reported, not when it opens" {
  # A window is drawn a moment after IBC reports it (the first automatic picture of a real
  # dialog, 2026-11-13, showed an empty frame). Reporting after the grace period takes the
  # picture of a window that has been on the screen for that long.
  export SCREENSHOTS=yes SCREENSHOT_NOW=1794441600 UNKNOWN_WINDOW_GRACE_S=3
  {
    printf '%s\n' '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Hunter2 Promo Offer 12345; event=Opened'
    sleep 8
  } | IBC_PATTERNS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/ibc-patterns.tsv" \
    IBC_KNOWN_WINDOWS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/known-windows.txt" \
    "${BROKERSRE_LIB}/classify-ibc-log.sh" >/dev/null &
  classifier_pid=$!
  sleep 1.5
  [ -z "$(files)" ]
  # Not a bare `wait`: bats keeps jobs of its own in this shell.
  wait "${classifier_pid}"
  for _ in $(seq 1 50); do
    if [ -n "$(files)" ]; then break; fi
    sleep 0.1
  done
  [ "$(files)" == "20261112T000000Z-unknown_window.xwd" ]
}

@test "classifier: a window that closes within the grace period is not photographed" {
  export SCREENSHOTS=yes SCREENSHOT_NOW=1794441600 UNKNOWN_WINDOW_GRACE_S=1
  {
    printf '%s\n' '2026-11-15 15:15:41:567 IBC: detected dialog entitled: Warning; event=Opened' \
      '2026-11-15 15:15:41:858 IBC: detected dialog entitled: Warning; event=Closed'
    sleep 4
  } | IBC_PATTERNS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/ibc-patterns.tsv" \
    IBC_KNOWN_WINDOWS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/known-windows.txt" \
    "${BROKERSRE_LIB}/classify-ibc-log.sh" >/dev/null
  sleep 0.5
  [ -z "$(files)" ]
  [ ! -s "${EVENTS}" ]
}

@test "classifier: an expired session is photographed, whatever the phase, with or without a trip" {
  # Review Y4: by the time a person looks (a held start, an alert), the watchdog has ended the
  # Gateway and its dialog is gone; the picture is what is left of what IBKR said. Its background
  # job is started first in session_expired_request, before the marker that makes the watchdog
  # end the windows (it copies 1 s later, re-review F2), and also where no trip is asked for (a
  # pending second factor, a stop).
  local expiry phase
  expiry='2026-12-06 07:18:18:745 IBC: Gateway dialog text: Connection to server failed: The security tokens associated with your login credentials have expired (routinely) in accordance with our security protocols. Please manually enter your username and password to access IBKR Gateway.'
  export SCREENSHOTS=yes SCREENSHOT_NOW=1794441600 SCREENSHOT_MIN_INTERVAL_S=0
  for phase in logged-in 2fa-pending stopping; do
    rm -rf "${SCREENS}" "${LOG_DIR}/events" "${RUN_DIR}/session-expired"
    mkdir -p "${LOG_DIR}/state"
    printf '%s\n' "${phase}" >"${LOG_DIR}/state/phase"
    printf '%s\n' "${expiry}" \
      | IBC_PATTERNS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/ibc-patterns.tsv" \
        IBC_KNOWN_WINDOWS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/known-windows.txt" \
        "${BROKERSRE_LIB}/classify-ibc-log.sh" >/dev/null
    for _ in $(seq 1 50); do
      if [ -n "$(files)" ] && grep -q '"event":"screenshot_saved"' "${EVENTS}" 2>/dev/null; then break; fi
      sleep 0.1
    done
    [ "$(files)" == "20261112T000000Z-session_expired.xwd" ] || { echo "${phase}: $(files)"; false; }
    jq -e 'select(.event == "screenshot_saved") | .data.reason == "session_expired"' "${EVENTS}" >/dev/null
  done
}

@test "classifier: an expired session is photographed a second after its line, when IBKR's dialog is drawn" {
  # Re-review F2: IBC logs the dialog's text from its window handler, and the Gateway paints the
  # dialog after the handler returns; a copy taken the instant the classifier reads the line can
  # show the screen without the dialog. The copy waits 1 s (a reasoned margin, not a measured
  # one: L43). The wait is the classifier's `sleep 1`; here a stand-in for sleep, on the
  # classifier's PATH only, holds a wait of exactly 1 s until the test lets it go, so the order
  # is fixed whatever the host's load or clock (the verification round's mutant m7, no wait,
  # survived a test that slept 0.5 s from the launch, and a check of the two events' timestamps
  # failed the real code under CPU load). Every other duration goes to the real sleep. When
  # session_expired is in the events, the copy's job waits in the stand-in and no picture
  # exists; once released, the picture comes.
  local expiry='2026-12-06 07:18:18:745 IBC: Gateway dialog text: Connection to server failed: The security tokens associated with your login credentials have expired (routinely)'
  local gate="${WORK}/sleep-gate" real_sleep
  real_sleep="$(command -v sleep)"
  mkdir -p "${gate}/bin"
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [ "$*" = 1 ]; then' \
    '  : >"${SLEEP_GATE}/waiting"' \
    '  for _ in $(seq 1 100); do' \
    '    if [ -e "${SLEEP_GATE}/release" ]; then exit 0; fi' \
    '    "${REAL_SLEEP}" 0.1' \
    '  done' \
    '  exit 0' \
    'fi' \
    'exec "${REAL_SLEEP}" "$@"' >"${gate}/bin/sleep"
  chmod +x "${gate}/bin/sleep"
  export SCREENSHOTS=yes SCREENSHOT_NOW=1794441600
  mkdir -p "${LOG_DIR}/state"
  printf '%s\n' logged-in >"${LOG_DIR}/state/phase"
  {
    printf '%s\n' "${expiry}"
    sleep 3
  } | PATH="${gate}/bin:${PATH}" SLEEP_GATE="${gate}" REAL_SLEEP="${real_sleep}" \
    IBC_PATTERNS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/ibc-patterns.tsv" \
    IBC_KNOWN_WINDOWS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/known-windows.txt" \
    "${BROKERSRE_LIB}/classify-ibc-log.sh" >/dev/null &
  classifier_pid=$!
  for _ in $(seq 1 250); do
    if grep -q '"event":"session_expired"' "${EVENTS}" 2>/dev/null; then break; fi
    sleep 0.02
  done
  grep -q '"event":"session_expired"' "${EVENTS}"
  # The copy's job either waits in the stand-in or, without the wait, copies at once.
  for _ in $(seq 1 250); do
    if [ -e "${gate}/waiting" ] || [ -n "$(files)" ]; then break; fi
    sleep 0.02
  done
  [ -z "$(files)" ] || { echo "taken at once: $(files)"; false; }
  [ -e "${gate}/waiting" ] || { echo "the copy did not wait 1 s"; false; }
  : >"${gate}/release"
  # Not a bare `wait`: bats keeps jobs of its own in this shell.
  wait "${classifier_pid}"
  for _ in $(seq 1 50); do
    if [ -n "$(files)" ] && grep -q '"event":"screenshot_saved"' "${EVENTS}" 2>/dev/null; then break; fi
    sleep 0.1
  done
  [ "$(files)" == "20261112T000000Z-session_expired.xwd" ]
  jq -e 'select(.event == "screenshot_saved") | .data.reason == "session_expired"' "${EVENTS}" >/dev/null
}

@test "classifier: with SCREENSHOTS off an expired session is an event only" {
  printf '%s\n' logged-in >"${LOG_DIR}/state-phase.tmp"
  mkdir -p "${LOG_DIR}/state"
  mv "${LOG_DIR}/state-phase.tmp" "${LOG_DIR}/state/phase"
  printf '%s\n' '2026-12-06 07:18:18:745 IBC: Gateway dialog text: Connection to server failed: The security tokens associated with your login credentials have expired (routinely)' \
    | IBC_PATTERNS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/ibc-patterns.tsv" \
      IBC_KNOWN_WINDOWS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/known-windows.txt" \
      "${BROKERSRE_LIB}/classify-ibc-log.sh" >/dev/null
  sleep 0.5
  [ -z "$(files)" ]
  [ "$(jq -r .event "${EVENTS}" | tr '\n' ' ')" == "session_expired " ]
}

@test "classifier: with SCREENSHOTS off an unknown window is an event only" {
  export UNKNOWN_WINDOW_GRACE_S=0
  printf '%s\n' '2026-11-11 23:23:04:155 IBC: detected dialog entitled: Hunter2 Promo Offer 12345; event=Opened' \
    | IBC_PATTERNS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/ibc-patterns.tsv" \
      IBC_KNOWN_WINDOWS="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/known-windows.txt" \
      "${BROKERSRE_LIB}/classify-ibc-log.sh" >/dev/null
  sleep 0.5
  [ -z "$(files)" ]
  [ "$(jq -r .event "${EVENTS}" | tr '\n' ' ')" == "unknown_window " ]
}
