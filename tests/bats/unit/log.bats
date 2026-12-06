#!/usr/bin/env bats
# Unit tests for log.sh (log contract v2): every event goes to stdout AND, as the identical
# line, to ${LOG_DIR}/events/events.jsonl, so a sidecar that only mounts the log volume sees
# the same events as `docker logs`. Each line carries the boot id and a sequence number that
# increases per boot across all processes of the container: a gap in the file means a lost
# event, but a lost event can leave no gap (docs/log-contract.md, the seq row).

bats_require_minimum_version 1.5.0

setup() {
  : "${BROKERSRE_LIB:?set BROKERSRE_LIB to rootfs/usr/local/lib/brokersre}"
  export LOG_DIR="$(mktemp -d)"
  export BOOT_ID="0123456789abcdef"
  unset LOG_MAX_BYTES LOG_KEEP
}

teardown() {
  chmod -R u+w "${LOG_DIR}" 2>/dev/null || true
  rm -rf "${LOG_DIR}"
}

emit() { bash -c "source '${BROKERSRE_LIB}/log.sh'; log_event \"\$@\"" _ "$@"; }

# emit_limited KIB ARGS...: emit under a file size limit of KIB KiB. A write that crosses the limit
# is cut short and the next one fails (SIGXFSZ ignored), as on a volume that has no free block.
emit_limited() {
  local kib="$1"
  shift
  bash -c "trap '' XFSZ; ulimit -f ${kib}; source '${BROKERSRE_LIB}/log.sh'; log_event \"\$@\"" _ "$@"
}

# emit_stderr ARGS...: emit and print only what the writer put on stderr.
# shellcheck disable=SC2069 # stderr to the caller, stdout discarded: the order is intended
emit_stderr() { bash -c "source '${BROKERSRE_LIB}/log.sh'; log_event \"\$@\"" _ "$@" 2>&1 >/dev/null; }

# emit_bounded ARGS...: emit, ended after 10 s: a writer that blocks (opening a FIFO that has no
# reader) fails with status 124 instead of hanging the suite.
emit_bounded() { timeout 10 bash -c "source '${BROKERSRE_LIB}/log.sh'; log_event \"\$@\"" _ "$@"; }

# file_seqs: the seq of every line of events.jsonl that is a JSON object, in file order.
file_seqs() { jq -R -r 'fromjson? | .seq // empty' "${LOG_DIR}/events/events.jsonl" | tr '\n' ' '; }

@test "an event keeps the five v1 keys and gains boot_id and seq" {
  run emit entrypoint info container_start "hello world"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.src == "entrypoint" and .level == "info" and .event == "container_start" and .msg == "hello world" and .boot_id == "0123456789abcdef" and .seq == 1' >/dev/null
  echo "$output" | jq -e '.ts | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\\.[0-9]{3}Z$")' >/dev/null
}

@test "the identical line is appended to events/events.jsonl" {
  run emit ibc warn twofa_dialog "twofa_dialog"
  [ "$status" -eq 0 ]
  [ "$(cat "${LOG_DIR}/events/events.jsonl")" == "$output" ]
}

@test "seq increases by one per event within a boot" {
  emit entrypoint info a x >/dev/null
  emit entrypoint info b x >/dev/null
  run emit entrypoint info c x
  echo "$output" | jq -e '.seq == 3' >/dev/null
  [ "$(jq -r .seq "${LOG_DIR}/events/events.jsonl" | tr '\n' ' ')" == "1 2 3 " ]
}

@test "events written by many processes at once get unique, gap-free sequence numbers" {
  local -a writers=()
  for i in $(seq 1 25); do
    emit ibc info "event_${i}" "x" >/dev/null 3>&- &
    writers+=("$!")
  done
  # Wait for these processes by pid: a bare `wait` also waits for the watchdog bats starts
  # when BATS_TEST_TIMEOUT is set, and then never returns.
  wait "${writers[@]}"
  [ "$(wc -l <"${LOG_DIR}/events/events.jsonl")" == "25" ]
  [ "$(jq -r .seq "${LOG_DIR}/events/events.jsonl" | sort -n | tr '\n' ' ')" == "$(seq 1 25 | tr '\n' ' ')" ]
  # In the file the numbers are also in order: the file order is the sequence order.
  [ "$(jq -r .seq "${LOG_DIR}/events/events.jsonl" | tr '\n' ' ')" == "$(seq 1 25 | tr '\n' ' ')" ]
  jq -e . "${LOG_DIR}/events/events.jsonl" >/dev/null
}

@test "a new boot id restarts the sequence at 1" {
  emit entrypoint info a x >/dev/null
  emit entrypoint info b x >/dev/null
  BOOT_ID="fedcba9876543210" run emit entrypoint info c x
  echo "$output" | jq -e '.seq == 1 and .boot_id == "fedcba9876543210"' >/dev/null
}

@test "without BOOT_ID in the environment the boot id comes from state/boot_id" {
  mkdir -p "${LOG_DIR}/state"
  printf 'aaaabbbbccccdddd\n' >"${LOG_DIR}/state/boot_id"
  unset BOOT_ID
  run emit doctor info doctor_ok "x"
  echo "$output" | jq -e '.boot_id == "aaaabbbbccccdddd" and .seq == 1' >/dev/null
}

@test "an unwritable log directory never costs the stdout line" {
  if [ "$(id -u)" -eq 0 ]; then skip "root ignores directory permissions"; fi
  chmod 0500 "${LOG_DIR}"
  run emit entrypoint error dirs_not_writable "cannot write"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.event == "dirs_not_writable" and .msg == "cannot write" and (has("seq") | not)' >/dev/null
}

@test "with no LOG_DIR at all the event is still printed" {
  unset LOG_DIR BOOT_ID
  run emit entrypoint info container_start "x"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.event == "container_start" and (has("seq") | not) and (has("boot_id") | not)' >/dev/null
}

@test "the events file rotates by size and the sequence continues across the rotation" {
  export LOG_MAX_BYTES=400 LOG_KEEP=2
  for i in $(seq 1 12); do emit entrypoint info "event_${i}" "padding-padding-padding" >/dev/null; done
  [ -f "${LOG_DIR}/events/events.jsonl.1" ]
  [ ! -e "${LOG_DIR}/events/events.jsonl.3" ]
  [ "$(stat -c %s "${LOG_DIR}/events/events.jsonl")" -le 400 ]
  [ "$(tail -1 "${LOG_DIR}/events/events.jsonl" | jq -r .seq)" == "12" ]
  # No event is split or lost at the boundary between the generations that are kept.
  cat $(ls -r "${LOG_DIR}"/events/events.jsonl.[0-9]) "${LOG_DIR}/events/events.jsonl" | jq -e . >/dev/null
}

# events.jsonl holds the newer lines: once a rotated file exists, its newest line must never
# replace the one found in events.jsonl (review of PR #73, round 2, finding 1).
@test "while the counter cannot be written the newest line of events.jsonl wins over the rotated file's" {
  export LOG_MAX_BYTES=400 LOG_KEEP=2
  local printed
  printed="$(emit entrypoint info event_1 "padding-padding-padding" | jq -r .seq) "
  mkdir "${LOG_DIR}/events/.seq.tmp"
  for i in $(seq 2 12); do
    printed+="$(emit entrypoint info "event_${i}" "padding-padding-padding" | jq -r .seq) "
  done
  [ -f "${LOG_DIR}/events/events.jsonl.1" ]
  [ "${printed}" == "$(seq 1 12 | tr '\n' ' ')" ]
}

# The counter file is a cache of the newest line: when it cannot be written, or is lost or
# torn while the container runs, a seq is still never given twice in one boot (a repeated seq
# made brokersre-ib-gateway PR #72's events reader replay an older line over a newer one).
@test "a counter write that fails never makes a later event reuse a seq" {
  emit entrypoint info first "one" >/dev/null
  rm -f "${LOG_DIR}/events/.seq"
  mkdir "${LOG_DIR}/events/.seq"
  for i in 2 3 4; do emit entrypoint info "event_${i}" "x" >/dev/null; done
  [ "$(jq -r .seq "${LOG_DIR}/events/events.jsonl" | tr '\n' ' ')" == "1 2 3 4 " ]
}

@test "a temporary counter file that cannot be written costs no event and no seq" {
  emit entrypoint info first "one" >/dev/null
  mkdir "${LOG_DIR}/events/.seq.tmp"
  for i in 2 3 4; do
    run emit entrypoint info "event_${i}" "x"
    [ "$status" -eq 0 ]
    echo "$output" | jq -e --argjson n "${i}" '.seq == $n' >/dev/null
  done
  [ "$(jq -r .seq "${LOG_DIR}/events/events.jsonl" | tr '\n' ' ')" == "1 2 3 4 " ]
}

@test "a counter that cannot be replaced leaves no temporary file behind" {
  emit entrypoint info first "one" >/dev/null
  rm -f "${LOG_DIR}/events/.seq"
  mkdir -p "${LOG_DIR}/events/.seq/kept"
  emit entrypoint info second "two" >/dev/null
  [ ! -e "${LOG_DIR}/events/.seq.tmp" ]
}

@test "a counter or newest seq that is not a plain decimal of at most 18 digits is ignored" {
  for i in 1 2 3; do emit entrypoint info "event_${i}" "x" >/dev/null; done
  printf '%s 09\n' "${BOOT_ID}" >"${LOG_DIR}/events/.seq"
  run emit entrypoint info event_4 "leading zero"
  echo "$output" | jq -e '.seq == 4' >/dev/null
  printf '%s 99999999999999999999\n' "${BOOT_ID}" >"${LOG_DIR}/events/.seq"
  run emit entrypoint info event_5 "twenty digits"
  echo "$output" | jq -e '.seq == 5' >/dev/null
  printf '{"event":"y","boot_id":"%s","seq":0099}\n' "${BOOT_ID}" >>"${LOG_DIR}/events/events.jsonl"
  run emit entrypoint info event_6 "newest line with a leading zero"
  echo "$output" | jq -e '.seq == 6' >/dev/null
  printf '{"event":"y","boot_id":"%s","seq":99999999999999999999}\n' "${BOOT_ID}" >>"${LOG_DIR}/events/events.jsonl"
  run emit entrypoint info event_7 "newest line with twenty digits"
  echo "$output" | jq -e '.seq == 7' >/dev/null
}

@test "when the counter write fails the stdout line is still the identical line" {
  emit entrypoint info first "one" >/dev/null
  rm -f "${LOG_DIR}/events/.seq"
  mkdir "${LOG_DIR}/events/.seq"
  run emit ibc info twofa_initiated "prompt"
  [ "$status" -eq 0 ]
  [ "$(tail -1 "${LOG_DIR}/events/events.jsonl")" == "$output" ]
  echo "$output" | jq -e '.seq == 2' >/dev/null
}

@test "a counter file lost or emptied while the container runs continues from the newest line" {
  for i in 1 2 3; do emit entrypoint info "event_${i}" "x" >/dev/null; done
  rm -f "${LOG_DIR}/events/.seq"
  emit entrypoint info event_4 "x" >/dev/null
  : >"${LOG_DIR}/events/.seq"
  emit entrypoint info event_5 "x" >/dev/null
  printf 'garbage\n' >"${LOG_DIR}/events/.seq"
  emit entrypoint info event_6 "x" >/dev/null
  [ "$(jq -r .seq "${LOG_DIR}/events/events.jsonl" | tr '\n' ' ')" == "1 2 3 4 5 6 " ]
}

@test "after a rotation whose append failed the sequence continues from the rotated file" {
  export LOG_MAX_BYTES=400 LOG_KEEP=2
  for i in $(seq 1 6); do emit entrypoint info "event_${i}" "padding-padding-padding" >/dev/null; done
  last="$(tail -1 "${LOG_DIR}/events/events.jsonl" | jq -r .seq)"
  # The failed append's `>>` has already created the new file: it is there and empty.
  mv "${LOG_DIR}/events/events.jsonl" "${LOG_DIR}/events/events.jsonl.1"
  : >"${LOG_DIR}/events/events.jsonl"
  rm -f "${LOG_DIR}/events/.seq"
  emit entrypoint info next "x" >/dev/null
  [ "$(tail -1 "${LOG_DIR}/events/events.jsonl" | jq -r .seq)" == "$((last + 1))" ]
  # And when the new file is missing altogether.
  mv "${LOG_DIR}/events/events.jsonl" "${LOG_DIR}/events/events.jsonl.1"
  rm -f "${LOG_DIR}/events/.seq"
  emit entrypoint info after_next "x" >/dev/null
  [ "$(tail -1 "${LOG_DIR}/events/events.jsonl" | jq -r .seq)" == "$((last + 2))" ]
}

# A full volume: an append that needs a block it cannot get is cut short, and the temporary
# counter file (a new file) cannot be written either, so the counter falls behind the file
# (review of brokersre-ib-gateway PR #73, finding 1, reproduced on a 64 KiB tmpfs).
@test "an append cut short while the counter cannot be written never makes a later event reuse a seq" {
  local events="${LOG_DIR}/events/events.jsonl" printed="" size line_len limit_kib pad after_1
  printed+="$(emit entrypoint info event_1 "x" | jq -r .seq) "
  mkdir "${LOG_DIR}/events/.seq.tmp"
  for i in 2 3; do printed+="$(emit entrypoint info "event_${i}" "x" | jq -r .seq) "; done
  # Pad the file to 40 bytes below a KiB boundary; a size limit at the boundary cuts the next
  # append 40 bytes in.
  size="$(stat -c %s "${events}")"
  line_len="$(tail -n 1 "${events}" | wc -c)"
  limit_kib=$(((size + line_len + 64) / 1024 + 1))
  pad=$((limit_kib * 1024 - 40 - size - line_len + 1))
  printed+="$(emit entrypoint info event_4 "$(head -c "${pad}" /dev/zero | tr '\0' x)" | jq -r .seq) "
  [ "$(stat -c %s "${events}")" -eq $((limit_kib * 1024 - 40)) ]
  run emit_limited "${limit_kib}" entrypoint info cut "x"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.event == "cut" and (has("seq") | not)' >/dev/null
  [ "$(stat -c %s "${events}")" -eq $((limit_kib * 1024)) ]
  after_1="$(emit entrypoint info after_1 "x")"
  printed+="$(echo "${after_1}" | jq -r .seq) "
  printed+="$(emit entrypoint info after_2 "x" | jq -r .seq) "
  [ "${printed}" == "1 2 3 4 5 6 " ]
  # The cut line never swallows the next event: after_1 is a line of its own, the same line
  # as on stdout.
  grep -qFx -- "${after_1}" "${events}"
  [ "$(file_seqs)" == "1 2 3 4 5 6 " ]
}

@test "when events.jsonl holds only a cut line after a rotation the sequence continues from the rotated file" {
  emit entrypoint info event_1 "x" >/dev/null
  mkdir "${LOG_DIR}/events/.seq.tmp"
  for i in 2 3 4; do emit entrypoint info "event_${i}" "x" >/dev/null; done
  mv "${LOG_DIR}/events/events.jsonl" "${LOG_DIR}/events/events.jsonl.1"
  printf '{"ts":"2026-12-06T00:00:00.000Z","src":"entrypoint"' >"${LOG_DIR}/events/events.jsonl"
  run emit entrypoint info next "x"
  echo "$output" | jq -e '.seq == 5' >/dev/null
  grep -qFx -- "$output" "${LOG_DIR}/events/events.jsonl"
}

@test "a file that a rotation starts never begins with an empty line, even after a cut line" {
  export LOG_MAX_BYTES=400 LOG_KEEP=2
  local events="${LOG_DIR}/events/events.jsonl"
  for i in 1 2 3; do emit entrypoint info "event_${i}" "x" >/dev/null; done
  printf '{"ts":"2026-12-06T00:00:00.000Z","src":"entrypoint"' >>"${events}"
  run emit entrypoint info event_4 "x"
  echo "$output" | jq -e '.seq == 4' >/dev/null
  [ "$(cat "${events}")" == "$output" ]
  # An append that failed after that rotation leaves events.jsonl empty beside a rotated file
  # that ends with the cut line: the next line still starts the file.
  : >"${events}"
  run emit entrypoint info event_5 "x"
  echo "$output" | jq -e '.seq == 5' >/dev/null
  [ "$(cat "${events}")" == "$output" ]
}

# The rename is what keeps the counter when its write fails part-way: a write in place truncates
# it first (review of PR #73, finding 3).
@test "a counter write that fails as it starts keeps the previous counter" {
  emit entrypoint info first "one" >/dev/null
  # Lose one append, so the counter (2) is ahead of the newest line (1).
  mv "${LOG_DIR}/events/events.jsonl" "${LOG_DIR}/events/saved"
  mkdir "${LOG_DIR}/events/events.jsonl"
  emit entrypoint info lost "two" >/dev/null
  rmdir "${LOG_DIR}/events/events.jsonl"
  mv "${LOG_DIR}/events/saved" "${LOG_DIR}/events/events.jsonl"
  [ "$(cat "${LOG_DIR}/events/.seq")" == "${BOOT_ID} 2" ]
  emit_limited 0 entrypoint info no_room "three" >/dev/null
  [ "$(cat "${LOG_DIR}/events/.seq")" == "${BOOT_ID} 2" ]
  run emit entrypoint info next "four"
  echo "$output" | jq -e '.seq == 3' >/dev/null
}

@test "a counter write that fails as it starts leaves no temporary file behind" {
  emit entrypoint info first "one" >/dev/null
  emit_limited 0 entrypoint info no_room "two" >/dev/null
  [ ! -e "${LOG_DIR}/events/.seq.tmp" ]
}

# With LOG_KEEP=0 a rotation deletes the file, the only other record of the newest seq (review
# of PR #73, finding 4). keep0_rotation BLOCKED: block the counter at the path BLOCKED (a
# directory), fill the file to its rotation, fail that rotating append, and check the seqs.
keep0_rotation() {
  export LOG_MAX_BYTES=400 LOG_KEEP=0
  local blocked="$1" printed=""
  printed+="$(emit entrypoint info event_1 "x" | jq -r .seq) "
  rm -f "${LOG_DIR}/events/${blocked}"
  mkdir "${LOG_DIR}/events/${blocked}"
  for i in 2 3; do printed+="$(emit entrypoint info "event_${i}" "x" | jq -r .seq) "; done
  # The next event would rotate; its append fails for a reason other than a full volume.
  run emit_limited 0 entrypoint info rotating "x"
  echo "$output" | jq -e 'has("seq") | not' >/dev/null
  printed+="$(emit entrypoint info event_5 "x" | jq -r .seq) "
  [ "${printed}" == "1 2 3 4 " ]
  # Once the counter can be written again the file rotates.
  rm -rf "${LOG_DIR}/events/${blocked}"
  run emit entrypoint info event_6 "x"
  echo "$output" | jq -e '.seq == 5' >/dev/null
  [ "$(file_seqs)" == "5 " ]
}

@test "with LOG_KEEP=0 the events file is deleted only once the counter holds the newest seq" {
  keep0_rotation .seq.tmp
}

# `mv -f` into a counter path that is a directory succeeds by moving the file inside it; only
# `mv -T` reports that the counter was not written.
@test "with LOG_KEEP=0 a counter path that is a directory never counts as a written counter" {
  keep0_rotation .seq
}

@test "the newline that ends a cut last line counts toward LOG_MAX_BYTES" {
  local events="${LOG_DIR}/events/events.jsonl" line_len
  emit entrypoint info event_1 "x" >/dev/null
  line_len="$(wc -c <"${events}")"
  printf '{"ts":"2026-12-06T00:00:00.000Z","src":"entrypoint"' >>"${events}"
  # Room for event_2's line and its newline, not for the newline that ends the cut line first.
  export LOG_MAX_BYTES=$(($(stat -c %s "${events}") + line_len))
  emit entrypoint info event_2 "x" >/dev/null
  [ "$(stat -c %s "${events}")" -le "${LOG_MAX_BYTES}" ]
}

@test "a newest line damaged by NUL bytes prints nothing on stderr and never swallows the next event" {
  emit entrypoint info event_1 "x" >/dev/null
  emit entrypoint info event_2 "x" >/dev/null
  printf '\0\0\0\0' >>"${LOG_DIR}/events/events.jsonl"
  [ -z "$(emit_stderr entrypoint info event_3 "x")" ]
  [ "$(file_seqs)" == "1 2 3 " ]
}

@test "a counter that cannot be read prints nothing on stderr" {
  [ "$(id -u)" -ne 0 ] || skip "root reads a file of mode 000"
  emit entrypoint info event_1 "x" >/dev/null
  chmod 000 "${LOG_DIR}/events/.seq"
  [ -z "$(emit_stderr entrypoint info event_2 "x")" ]
  [ "$(file_seqs)" == "1 2 " ]
}

@test "a lock file that cannot be opened prints nothing on stderr and the event is still printed" {
  emit entrypoint info event_1 "x" >/dev/null
  rm -f "${LOG_DIR}/events/.lock"
  mkdir "${LOG_DIR}/events/.lock"
  [ -z "$(emit_stderr entrypoint info event_2 "x")" ]
  run emit entrypoint info event_3 "x"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.event == "event_3" and (has("seq") | not)' >/dev/null
}

# A regular lock file the writer may not open passes the check for a regular file; the silent
# trial open refuses it (round 4: a directory there is refused before that open).
@test "a lock file of mode 000 prints nothing on stderr and costs no seq" {
  [ "$(id -u)" -ne 0 ] || skip "root opens a file of mode 000"
  emit entrypoint info event_1 "x" >/dev/null
  chmod 000 "${LOG_DIR}/events/.lock"
  [ -z "$(emit_stderr entrypoint info event_2 "x")" ]
  chmod 644 "${LOG_DIR}/events/.lock"
  emit entrypoint info event_3 "x" >/dev/null
  [ "$(file_seqs)" == "1 2 " ]
}

@test "a state/boot_id of mode 000 prints nothing on stderr and the event is still printed" {
  [ "$(id -u)" -ne 0 ] || skip "root reads a file of mode 000"
  unset BOOT_ID
  mkdir -p "${LOG_DIR}/state"
  printf '0123456789abcdef\n' >"${LOG_DIR}/state/boot_id"
  chmod 000 "${LOG_DIR}/state/boot_id"
  [ -z "$(emit_stderr entrypoint info event_1 "x")" ]
  run emit entrypoint info event_2 "x"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.event == "event_2" and (has("seq") | not)' >/dev/null
}

# A directory at a middle generation path took .1 in on every rotation, and each move replaced
# the copy the previous one had put there (found by the review of the log contract's monorepo
# mirror, during round 4 of PR #73): a directory at any generation path holds the rotation back.
@test "a directory at a middle generation path costs no generation" {
  export LOG_MAX_BYTES=200 LOG_KEEP=3
  local events="${LOG_DIR}/events/events.jsonl" e
  emit entrypoint info event_1 "x" >/dev/null
  printf 'one\n' >"${events}.1"
  mkdir "${events}.2"
  printf 'three\n' >"${events}.3"
  for e in event_2 event_3; do emit entrypoint info "${e}" "x" >/dev/null; done
  [ "$(cat "${events}.1")" == "one" ]
  [ "$(cat "${events}.3")" == "three" ]
  [ -d "${events}.2" ]
  [ -z "$(ls -A "${events}.2")" ]
  [ "$(file_seqs)" == "1 2 3 " ]
}

# A plain move onto a symlink to a directory moves the generation into that directory, outside
# events/: the shift takes -T, so the symlink itself is replaced.
@test "a symlink at a middle generation path is replaced, never followed" {
  export LOG_MAX_BYTES=200 LOG_KEEP=3
  local events="${LOG_DIR}/events/events.jsonl"
  mkdir "${LOG_DIR}/elsewhere"
  emit entrypoint info event_1 "x" >/dev/null
  printf 'one\n' >"${events}.1"
  ln -s "${LOG_DIR}/elsewhere" "${events}.2"
  emit entrypoint info event_2 "x" >/dev/null
  [ -z "$(ls -A "${LOG_DIR}/elsewhere")" ]
  [ -f "${events}.2" ]
  [ ! -L "${events}.2" ]
  [ "$(cat "${events}.2")" == "one" ]
  [ "$(jq -r .seq "${events}.1")" == "1" ]
  [ "$(file_seqs)" == "2 " ]
}

# Only a real directory at events.jsonl.1 holds the rotation back: a symlink there (to a
# directory, even outside events/) is replaced by the last move, and the cap holds.
@test "a symlink at events.jsonl.1 to a directory is replaced and the cap holds" {
  export LOG_MAX_BYTES=200 LOG_KEEP=2
  local events="${LOG_DIR}/events/events.jsonl"
  mkdir "${LOG_DIR}/elsewhere"
  emit entrypoint info event_1 "x" >/dev/null
  ln -s "${LOG_DIR}/elsewhere" "${events}.1"
  emit entrypoint info event_2 "x" >/dev/null
  [ -f "${events}.1" ]
  [ ! -L "${events}.1" ]
  [ "$(jq -r .seq "${events}.1")" == "1" ]
  [ -z "$(ls -A "${LOG_DIR}/elsewhere")" ]
  [ "$(file_seqs)" == "2 " ]
}

# A directory at the oldest generation path (rm of a directory and a move onto a non-empty
# directory fail, review of PR #73, round 2, finding 2) holds the rotation back like any other.
@test "a directory at the oldest generation path prints nothing on stderr and overwrites no generation" {
  export LOG_MAX_BYTES=200 LOG_KEEP=3
  local events="${LOG_DIR}/events/events.jsonl"
  emit entrypoint info event_1 "x" >/dev/null
  mkdir -p "${events}.3/events.jsonl.2/kept"
  printf 'two\n' >"${events}.2"
  printf 'one\n' >"${events}.1"
  [ -z "$(emit_stderr entrypoint info event_2 "x")" ]
  [ "$(cat "${events}.2")" == "two" ]
  [ "$(cat "${events}.1")" == "one" ]
  [ "$(file_seqs)" == "1 2 " ]
}

# A step can fail where no directory predicts it (a generation bind-mounted on its own cannot be
# removed or renamed: EBUSY); stand-in commands show it, as for the LOG_KEEP=0 delete below. A
# generation that stays stops the steps below it: moving .2 onto a .3 that stayed would
# overwrite it (review of PR #73, rounds 2 and 4).
@test "a generation the rotation cannot remove stops the shift, prints nothing on stderr and is never overwritten" {
  export LOG_MAX_BYTES=200 LOG_KEEP=3
  local events="${LOG_DIR}/events/events.jsonl" stub="${LOG_DIR}/stub"
  mkdir "${stub}"
  printf '%s\n' '#!/usr/bin/env bash' \
    'for a in "$@"; do case "${a}" in */events.jsonl.3) echo "rm: cannot remove ${a}: Device or resource busy" >&2; exit 1 ;; esac; done' \
    'exec /bin/rm "$@"' >"${stub}/rm"
  chmod +x "${stub}/rm"
  emit entrypoint info event_1 "x" >/dev/null
  printf 'three\n' >"${events}.3"
  printf 'two\n' >"${events}.2"
  printf 'one\n' >"${events}.1"
  [ -z "$(PATH="${stub}:${PATH}" emit_stderr entrypoint info event_2 "x")" ]
  [ "$(cat "${events}.3")" == "three" ]
  [ "$(cat "${events}.2")" == "two" ]
  [ "$(cat "${events}.1")" == "one" ]
  [ "$(file_seqs)" == "1 2 " ]
}

# The shift's move of .2 fails (stand-in mv, matched on the source only): the steps below it
# stop, so .1 never overwrites the .2 that stayed, and the last move never overwrites the .1
# that stayed (review of PR #73, round 4, finding 1).
@test "a generation the shift could not move stops the steps below it, prints nothing on stderr and is never overwritten" {
  export LOG_MAX_BYTES=200 LOG_KEEP=3
  local events="${LOG_DIR}/events/events.jsonl" stub="${LOG_DIR}/stub"
  mkdir "${stub}"
  printf '%s\n' '#!/usr/bin/env bash' \
    'case "${@: -2:1}" in */events.jsonl.2) echo "mv: cannot move ${@: -2:1}: Device or resource busy" >&2; exit 1 ;; esac' \
    'exec /bin/mv "$@"' >"${stub}/mv"
  chmod +x "${stub}/mv"
  emit entrypoint info event_1 "x" >/dev/null
  printf 'one\n' >"${events}.1"
  printf 'two\n' >"${events}.2"
  [ -z "$(PATH="${stub}:${PATH}" emit_stderr entrypoint info event_2 "x")" ]
  [ ! -e "${events}.3" ]
  [ "$(cat "${events}.2")" == "two" ]
  [ "$(cat "${events}.1")" == "one" ]
  [ "$(file_seqs)" == "1 2 " ]
}

# A generation stuck low (a bind mount: EBUSY; a stand-in mv refuses to move .1 here) let each
# later event's rotation drop the generation above it until none was left (review of PR #73,
# confirmation of round 4, finding 1): the generations move only up to the lowest free path,
# so the oldest is dropped once, as a completed rotation would, and nothing after it.
@test "a generation stuck at a low path costs no generation beyond the oldest, and that once" {
  export LOG_MAX_BYTES=200 LOG_KEEP=4
  local events="${LOG_DIR}/events/events.jsonl" stub="${LOG_DIR}/stub" errors="" e
  mkdir "${stub}"
  printf '%s\n' '#!/usr/bin/env bash' \
    'case "${@: -2:1}" in */events.jsonl.1) echo "mv: cannot move ${@: -2:1}: Device or resource busy" >&2; exit 1 ;; esac' \
    'exec /bin/mv "$@"' >"${stub}/mv"
  chmod +x "${stub}/mv"
  emit entrypoint info event_1 "x" >/dev/null
  printf 'one\n' >"${events}.1"
  printf 'two\n' >"${events}.2"
  printf 'three\n' >"${events}.3"
  printf 'four\n' >"${events}.4"
  for e in event_2 event_3 event_4; do
    errors+="$(PATH="${stub}:${PATH}" emit_stderr entrypoint info "${e}" "x")"
  done
  [ -z "${errors}" ]
  [ "$(cat "${events}.1")" == "one" ]
  [ ! -e "${events}.2" ]
  [ "$(cat "${events}.3")" == "two" ]
  [ "$(cat "${events}.4")" == "three" ]
  [ "$(file_seqs)" == "1 2 3 4 " ]
}

# A path that is neither a regular file nor a directory (here a FIFO) is a free generation path:
# the move replaces it and the cap holds (review of PR #73, confirmation of round 4, finding 4).
@test "a FIFO at a generation path is replaced and the cap holds" {
  export LOG_MAX_BYTES=200 LOG_KEEP=3
  local events="${LOG_DIR}/events/events.jsonl"
  emit entrypoint info event_1 "x" >/dev/null
  printf 'one\n' >"${events}.1"
  mkfifo "${events}.2"
  run emit_bounded entrypoint info event_2 "x"
  [ "$status" -eq 0 ]
  [ -f "${events}.2" ]
  [ "$(cat "${events}.2")" == "one" ]
  [ "$(jq -r .seq "${events}.1")" == "1" ]
  [ ! -e "${events}.3" ]
  [ "$(file_seqs)" == "2 " ]
}

# Bash arithmetic reads a leading zero as octal: LOG_KEEP=08 printed "value too great for base"
# on every event past the cap, and the file was never rotated (review of PR #73, round 5). It is
# read as 8, not as the default: the fourth generation stays (review of PR #73, confirmation of
# round 5).
@test "a LOG_KEEP with a leading zero is read as decimal and prints nothing on stderr" {
  export LOG_MAX_BYTES=200 LOG_KEEP=08
  local events="${LOG_DIR}/events/events.jsonl"
  emit entrypoint info event_1 "x" >/dev/null
  printf 'one\n' >"${events}.1"
  printf 'two\n' >"${events}.2"
  printf 'three\n' >"${events}.3"
  [ -z "$(emit_stderr entrypoint info event_2 "x")" ]
  [ "$(cat "${events}.4")" == "three" ]
  [ "$(cat "${events}.3")" == "two" ]
  [ "$(cat "${events}.2")" == "one" ]
  [ "$(jq -r .seq "${events}.1")" == "1" ]
  [ "$(file_seqs)" == "2 " ]
}

# The 9-digit bound and the leading zero together: nine digits with leading zeros still count,
# in base 10. A bound narrowed to 8 digits reads the default 3 and loses the fourth generation
# (review of PR #73 at 14c4cc3).
@test "a LOG_KEEP of 9 digits with leading zeros is read as decimal" {
  export LOG_MAX_BYTES=200 LOG_KEEP=000000008
  local events="${LOG_DIR}/events/events.jsonl"
  emit entrypoint info event_1 "x" >/dev/null
  printf 'one\n' >"${events}.1"
  printf 'two\n' >"${events}.2"
  printf 'three\n' >"${events}.3"
  [ -z "$(emit_stderr entrypoint info event_2 "x")" ]
  [ "$(cat "${events}.4")" == "three" ]
  [ "$(cat "${events}.3")" == "two" ]
  [ "$(cat "${events}.2")" == "one" ]
}

# The 18-digit bound from below: a LOG_MAX_BYTES of 18 digits is taken as given, so a file one
# byte past the default cap (10485760) is not rotated. A bound narrowed to 17 digits reads the
# default and rotates it (review of PR #73 at 14c4cc3). The file is sparse.
@test "a LOG_MAX_BYTES of 18 digits is taken as given" {
  export LOG_MAX_BYTES=100000000000000000
  local events="${LOG_DIR}/events/events.jsonl"
  mkdir -p "${LOG_DIR}/events"
  truncate -s 10485761 "${events}"
  [ -z "$(emit_stderr entrypoint info event_1 "x")" ]
  [ ! -e "${events}.1" ]
  [ "$(stat -c %s "${events}")" -gt 10485761 ]
  [ "$(tail -n 1 "${events}" | jq -r .seq)" == "1" ]
}

# A 19-digit value can overflow bash's arithmetic (9999999999999999999 does; 1000000000000000000
# would not): `[ -gt ]` printed "integer expected" on stderr. A LOG_MAX_BYTES of more than 18
# digits falls back to the default (10485760 bytes), silently.
@test "a LOG_MAX_BYTES of 19 digits falls back to the default silently" {
  export LOG_MAX_BYTES=9999999999999999999
  emit entrypoint info event_1 "x" >/dev/null
  [ -z "$(emit_stderr entrypoint info event_2 "x")" ]
  [ ! -e "${LOG_DIR}/events/events.jsonl.1" ]
  [ "$(file_seqs)" == "1 2 " ]
}

# A LOG_KEEP of more than 9 digits falls back to 3 generations, silently: far above any real
# use, and far below what overflows bash's arithmetic (19 digits printed on stderr).
@test "a LOG_KEEP of more than 9 digits falls back to 3 generations silently" {
  export LOG_MAX_BYTES=200 LOG_KEEP=1000000000
  local events="${LOG_DIR}/events/events.jsonl"
  emit entrypoint info event_1 "x" >/dev/null
  printf 'one\n' >"${events}.1"
  printf 'two\n' >"${events}.2"
  printf 'three\n' >"${events}.3"
  [ -z "$(emit_stderr entrypoint info event_2 "x")" ]
  [ "$(cat "${events}.3")" == "two" ]
  [ "$(cat "${events}.2")" == "one" ]
  [ "$(jq -r .seq "${events}.1")" == "1" ]
  [ ! -e "${events}.4" ]
  [ "$(file_seqs)" == "2 " ]
}

# A directory at events.jsonl.1 makes every last move fail, so the file stays over the cap and
# each event rotates again: the steps before the last move must not drop the older generations
# one event at a time (review of PR #73, round 4, finding 2).
@test "a directory at events.jsonl.1 costs no older generation" {
  export LOG_MAX_BYTES=200 LOG_KEEP=3
  local events="${LOG_DIR}/events/events.jsonl" e
  emit entrypoint info event_1 "x" >/dev/null
  mkdir "${events}.1"
  printf 'two\n' >"${events}.2"
  printf 'three\n' >"${events}.3"
  for e in event_2 event_3 event_4; do emit entrypoint info "${e}" "x" >/dev/null; done
  [ "$(cat "${events}.2")" == "two" ]
  [ "$(cat "${events}.3")" == "three" ]
  [ "$(file_seqs)" == "1 2 3 4 " ]
}

# A plain `mv` into a directory left at events.jsonl.1 moves the file inside it, out of both
# names the writer reads, so one failed append after it repeated a seq (review of PR #73,
# round 3, finding 3).
@test "a directory at events.jsonl.1 never swallows the events file and its newest seq" {
  export LOG_MAX_BYTES=200 LOG_KEEP=2
  local printed
  printed="$(emit entrypoint info event_1 "x" | jq -r .seq) "
  mkdir "${LOG_DIR}/events/.seq.tmp" "${LOG_DIR}/events/events.jsonl.1"
  printed+="$(emit entrypoint info event_2 "x" | jq -r .seq) "
  run emit_limited 0 entrypoint info no_room "x"
  echo "$output" | jq -e 'has("seq") | not' >/dev/null
  printed+="$(emit entrypoint info event_4 "x" | jq -r .seq) "
  [ "${printed}" == "1 2 3 " ]
}

# An events.jsonl bind-mounted on its own cannot be deleted (EBUSY); a stand-in rm shows the
# LOG_KEEP=0 delete failing without a root-only setup (review of PR #73, round 3, finding 1).
@test "with LOG_KEEP=0 a delete that fails prints nothing on stderr and costs no seq" {
  export LOG_MAX_BYTES=400 LOG_KEEP=0
  local stub="${LOG_DIR}/stub" errors=""
  mkdir "${stub}"
  printf '%s\n' '#!/usr/bin/env bash' \
    'for a in "$@"; do case "${a}" in */events.jsonl) echo "rm: cannot remove ${a}: Device or resource busy" >&2; exit 1 ;; esac; done' \
    'exec /bin/rm "$@"' >"${stub}/rm"
  chmod +x "${stub}/rm"
  for i in 1 2 3 4 5; do
    errors+="$(PATH="${stub}:${PATH}" emit_stderr entrypoint info "event_${i}" "x")"
  done
  [ -z "${errors}" ]
  [ "$(file_seqs)" == "1 2 3 4 5 " ]
}

# The last move can fail where no generation path predicts it (an events.jsonl bind-mounted on
# its own: EBUSY); a stand-in mv shows it, as the rm above does for LOG_KEEP=0.
@test "a last move that fails prints nothing on stderr and keeps the events file" {
  export LOG_MAX_BYTES=200 LOG_KEEP=2
  local stub="${LOG_DIR}/stub" errors="" i
  mkdir "${stub}"
  printf '%s\n' '#!/usr/bin/env bash' \
    'for a in "$@"; do case "${a}" in */events.jsonl) echo "mv: cannot move ${a}: Device or resource busy" >&2; exit 1 ;; esac; done' \
    'exec /bin/mv "$@"' >"${stub}/mv"
  chmod +x "${stub}/mv"
  for i in 1 2 3; do
    errors+="$(PATH="${stub}:${PATH}" emit_stderr entrypoint info "event_${i}" "x")"
  done
  [ -z "${errors}" ]
  [ "$(file_seqs)" == "1 2 3 " ]
}

# A FIFO opened with no reader blocks the process that opens it, so the writer never opens a
# path on its way that is not a regular file (review of PR #73, round 4, finding 3: state/boot_id
# was read after -r, which a FIFO passes).
@test "a FIFO at state/boot_id never blocks an event" {
  unset BOOT_ID
  mkdir -p "${LOG_DIR}/state"
  mkfifo "${LOG_DIR}/state/boot_id"
  run emit_bounded entrypoint info event_1 "x"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.event == "event_1" and (has("seq") | not)' >/dev/null
}

@test "a FIFO at the lock never blocks an event and costs no seq" {
  emit entrypoint info event_1 "x" >/dev/null
  rm "${LOG_DIR}/events/.lock"
  mkfifo "${LOG_DIR}/events/.lock"
  run emit_bounded entrypoint info event_2 "x"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.event == "event_2" and (has("seq") | not)' >/dev/null
  rm "${LOG_DIR}/events/.lock"
  emit entrypoint info event_3 "x" >/dev/null
  [ "$(file_seqs)" == "1 2 " ]
}

@test "a FIFO at events.jsonl never blocks an event and leaves a gap, as a failed append does" {
  emit entrypoint info event_1 "x" >/dev/null
  mv "${LOG_DIR}/events/events.jsonl" "${LOG_DIR}/events/saved"
  mkfifo "${LOG_DIR}/events/events.jsonl"
  run emit_bounded entrypoint info lost "x"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.event == "lost" and (has("seq") | not)' >/dev/null
  rm "${LOG_DIR}/events/events.jsonl"
  mv "${LOG_DIR}/events/saved" "${LOG_DIR}/events/events.jsonl"
  emit entrypoint info event_3 "x" >/dev/null
  [ "$(file_seqs)" == "1 3 " ]
}

# A regular events file the writer may not open still reaches the append: its failed `>>` must
# not report on stderr (round 4: a directory there is refused before the append).
@test "an events file of mode 000 prints nothing on stderr and leaves a gap" {
  [ "$(id -u)" -ne 0 ] || skip "root opens a file of mode 000"
  emit entrypoint info event_1 "x" >/dev/null
  chmod 000 "${LOG_DIR}/events/events.jsonl"
  [ -z "$(emit_stderr entrypoint info lost "x")" ]
  chmod 644 "${LOG_DIR}/events/events.jsonl"
  emit entrypoint info event_3 "x" >/dev/null
  [ "$(file_seqs)" == "1 3 " ]
}

@test "a FIFO left at the counter's temporary path never blocks an event and the counter is still written" {
  emit entrypoint info event_1 "x" >/dev/null
  mkfifo "${LOG_DIR}/events/.seq.tmp"
  run emit_bounded entrypoint info event_2 "x"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.seq == 2' >/dev/null
  [ "$(cat "${LOG_DIR}/events/.seq")" == "0123456789abcdef 2" ]
}

# A FIFO the writer cannot remove (another user's, in a sticky world-writable directory; a bind
# mount) was still opened, and the writer blocked (review of PR #73, confirmation of round 4,
# finding 2): a stand-in rm refuses it here, since those setups need root.
@test "a FIFO at the counter's temporary path that cannot be removed never blocks an event" {
  local stub="${LOG_DIR}/stub"
  mkdir "${stub}"
  printf '%s\n' '#!/usr/bin/env bash' \
    'for a in "$@"; do case "${a}" in */.seq.tmp) echo "rm: cannot remove ${a}: Operation not permitted" >&2; exit 1 ;; esac; done' \
    'exec /bin/rm "$@"' >"${stub}/rm"
  chmod +x "${stub}/rm"
  emit entrypoint info event_1 "x" >/dev/null
  mkfifo "${LOG_DIR}/events/.seq.tmp"
  PATH="${stub}:${PATH}" run emit_bounded entrypoint info event_2 "x"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.seq == 2' >/dev/null
  [ "$(cat "${LOG_DIR}/events/.seq")" == "0123456789abcdef 1" ]
  [ "$(file_seqs)" == "1 2 " ]
}

# A symlink at the temporary path would redirect the counter write to its target, wherever that
# is: it is removed first, also when it dangles, and one that cannot be removed is never written
# through.
@test "a symlink at the counter's temporary path is removed, never written through" {
  emit entrypoint info event_1 "x" >/dev/null
  ln -s "${LOG_DIR}/outside" "${LOG_DIR}/events/.seq.tmp"
  emit entrypoint info event_2 "x" >/dev/null
  [ ! -e "${LOG_DIR}/outside" ]
  [ ! -L "${LOG_DIR}/events/.seq.tmp" ]
  [ "$(cat "${LOG_DIR}/events/.seq")" == "0123456789abcdef 2" ]
}

@test "a symlink at the counter's temporary path that cannot be removed is never written through" {
  local stub="${LOG_DIR}/stub"
  mkdir "${stub}"
  printf '%s\n' '#!/usr/bin/env bash' \
    'for a in "$@"; do case "${a}" in */.seq.tmp) echo "rm: cannot remove ${a}: Operation not permitted" >&2; exit 1 ;; esac; done' \
    'exec /bin/rm "$@"' >"${stub}/rm"
  chmod +x "${stub}/rm"
  emit entrypoint info event_1 "x" >/dev/null
  ln -s "${LOG_DIR}/outside" "${LOG_DIR}/events/.seq.tmp"
  [ -z "$(PATH="${stub}:${PATH}" emit_stderr entrypoint info event_2 "x")" ]
  [ ! -e "${LOG_DIR}/outside" ]
  [ "$(cat "${LOG_DIR}/events/.seq")" == "0123456789abcdef 1" ]
  [ "$(file_seqs)" == "1 2 " ]
}

@test "a counter temporary path that is a directory prints nothing on stderr" {
  mkdir -p "${LOG_DIR}/events/.seq.tmp"
  [ -z "$(emit_stderr entrypoint info event_1 "x")" ]
}

@test "a boot_id path that is a directory prints nothing on stderr and the event is still printed" {
  unset BOOT_ID
  mkdir -p "${LOG_DIR}/state/boot_id"
  [ -z "$(emit_stderr entrypoint info event_1 "x")" ]
  run emit entrypoint info event_2 "x"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.event == "event_2" and (has("seq") | not)' >/dev/null
}

@test "an event that could not be appended leaves a gap: a gap means a lost event" {
  emit entrypoint info first "one" >/dev/null
  mv "${LOG_DIR}/events/events.jsonl" "${LOG_DIR}/events/saved"
  mkdir "${LOG_DIR}/events/events.jsonl"
  run emit entrypoint info lost "two"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.event == "lost" and (has("seq") | not)' >/dev/null
  rmdir "${LOG_DIR}/events/events.jsonl"
  mv "${LOG_DIR}/events/saved" "${LOG_DIR}/events/events.jsonl"
  emit entrypoint info third "three" >/dev/null
  [ "$(jq -r .seq "${LOG_DIR}/events/events.jsonl" | tr '\n' ' ')" == "1 3 " ]
}

@test "a newest line of an earlier boot or a partial newest line never sets the sequence" {
  export BOOT_ID="fedcba9876543210"
  for i in 1 2 3 4 5; do emit entrypoint info "event_${i}" "x" >/dev/null; done
  export BOOT_ID="0123456789abcdef"
  rm -f "${LOG_DIR}/events/.seq"
  run emit entrypoint info container_start "new boot"
  echo "$output" | jq -e '.seq == 1 and .boot_id == "0123456789abcdef"' >/dev/null
  printf '{"ts":"2026-12-06T00:00:00.000Z","src":"x","level":"info","event":"y","msg":"z","boot_id":"0123456789abcdef","seq":9\n' >>"${LOG_DIR}/events/events.jsonl"
  run emit entrypoint info after_partial "x"
  echo "$output" | jq -e '.seq == 2' >/dev/null
}

# The writer reads the last 8 lines of events.jsonl, as the log contract says (review of PR #73,
# round 2, finding 5). damaged_window N: a counter one behind the file, then N damaged lines
# after the newest complete line (seq 2); print the next event's seq.
damaged_window() {
  emit entrypoint info event_1 "x" >/dev/null
  mkdir "${LOG_DIR}/events/.seq.tmp"
  emit entrypoint info event_2 "x" >/dev/null
  for i in $(seq 1 "$1"); do printf 'damaged line %s\n' "${i}" >>"${LOG_DIR}/events/events.jsonl"; done
  emit entrypoint info event_3 "x" | jq -r .seq
}

@test "the newest line is found behind seven damaged lines" {
  [ "$(damaged_window 7)" == "3" ]
}

# The documented corner, pinned so that the docs and the window change together: behind eight
# damaged lines the counter, one behind, decides.
@test "behind eight damaged lines the counter decides, as the log contract says" {
  [ "$(damaged_window 8)" == "2" ]
}

@test "quotes, backslashes and control characters in a message stay valid JSON" {
  run emit entrypoint info x "$(printf 'a"b\\c\td\ne\001f')"
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | jq -r .msg)" == "$(printf 'a"b\\c\td\ne\001f')" ]
}

# --- structured data on an event (log contract v2) -------------------------------------------

emit_data() { bash -c "source '${BROKERSRE_LIB}/log.sh'; log_event_data \"\$@\"" _ "$@"; }

@test "log_event_data adds a data object and keeps every other key" {
  run emit_data entrypoint info container_start '{"gateway_version":"10.50.1g","n":3}' "starting"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.event == "container_start" and .msg == "starting" and .data.gateway_version == "10.50.1g" and .data.n == 3 and .seq == 1 and .boot_id == "0123456789abcdef"' >/dev/null
  [ "$(cat "${LOG_DIR}/events/events.jsonl")" == "$output" ]
}

@test "data that is not a JSON object is dropped, the event itself is still emitted" {
  run emit_data entrypoint info container_start 'not json' "starting"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.event == "container_start" and (has("data") | not)' >/dev/null
}

@test "json_object builds a flat object from key/value pairs and escapes the values" {
  run bash -c "source '${BROKERSRE_LIB}/log.sh'; json_object a 'x\"y' b 'line1
line2' c ''"
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.a == "x\"y" and .b == "line1\nline2" and .c == ""' >/dev/null
}

# ---------------------------------------------------------------------------------------------
# phase_write: the phase file has two writers (the entrypoint and the IBC classifier) and four
# readers (health check, relay gate, sampler, every consumer outside the container). A reader
# must never see an empty or half-written file, and once the entrypoint has begun to stop the
# gateway no late line of IBC's output may move the phase back.
# ---------------------------------------------------------------------------------------------

phase_fn() { bash -c "source '${BROKERSRE_LIB}/log.sh'; phase_write \"\$@\"" _ "$@"; }

@test "phase_write publishes the token and leaves no temporary file behind" {
  run phase_fn logged-in
  [ "$status" -eq 0 ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "logged-in" ]
  [ -z "$(find "${LOG_DIR}/state" -name 'phase.tmp*')" ]
}

@test "phase_write creates the state directory when it is missing" {
  [ ! -d "${LOG_DIR}/state" ]
  run phase_fn starting
  [ "$status" -eq 0 ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "starting" ]
}

@test "phase_write --unless-ending leaves stopping, stopped and exited alone and says so" {
  mkdir -p "${LOG_DIR}/state"
  for phase in stopping stopped exited; do
    echo "${phase}" >"${LOG_DIR}/state/phase"
    run phase_fn logged-in --unless-ending
    [ "$status" -eq 3 ]
    [ "$(cat "${LOG_DIR}/state/phase")" == "${phase}" ]
  done
}

@test "phase_write --unless-ending writes in every other phase, and without a phase file" {
  run phase_fn login --unless-ending
  [ "$status" -eq 0 ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "login" ]
  for phase in starting login 2fa-pending logged-in restarting existing-session needs-human test-mode; do
    echo "${phase}" >"${LOG_DIR}/state/phase"
    run phase_fn restarting --unless-ending
    [ "$status" -eq 0 ]
    [ "$(cat "${LOG_DIR}/state/phase")" == "restarting" ]
  done
}

@test "phase_write --only-from=PHASE writes only over that phase, and says when it did not" {
  # The liveness watchdog moves logged-in to stopping in one step under the lock, so that a phase
  # IBC wrote after the watchdog's last look (needs-human, a re-login) is never overwritten.
  mkdir -p "${LOG_DIR}/state"
  echo logged-in >"${LOG_DIR}/state/phase"
  run phase_fn stopping --only-from=logged-in
  [ "$status" -eq 0 ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "stopping" ]
  for phase in needs-human login restarting stopped; do
    echo "${phase}" >"${LOG_DIR}/state/phase"
    run phase_fn stopping --only-from=logged-in
    [ "$status" -eq 3 ]
    [ "$(cat "${LOG_DIR}/state/phase")" == "${phase}" ]
  done
  rm -f "${LOG_DIR}/state/phase"
  run phase_fn stopping --only-from=logged-in
  [ "$status" -eq 3 ]
  [ ! -e "${LOG_DIR}/state/phase" ]
}

@test "phase_write --only-from=A,B,C writes over each listed phase and over no other" {
  # H4 (ADR 0020): the classifier and the watchdog act on an expired session from logged-in,
  # login or restarting, and never over a phase that waits for a person.
  mkdir -p "${LOG_DIR}/state"
  for phase in logged-in login restarting; do
    echo "${phase}" >"${LOG_DIR}/state/phase"
    run phase_fn stopping --only-from=logged-in,login,restarting
    [ "$status" -eq 0 ]
    [ "$(cat "${LOG_DIR}/state/phase")" == "stopping" ]
  done
  # A listed name is matched whole, never as a part of another (logged-in is not login).
  for phase in needs-human existing-session 2fa-pending stopping stopped exited test-mode starting log logged; do
    echo "${phase}" >"${LOG_DIR}/state/phase"
    run phase_fn login --only-from=logged-in,login,restarting
    [ "$status" -eq 3 ]
    [ "$(cat "${LOG_DIR}/state/phase")" == "${phase}" ]
  done
  # An empty phase file matches no listed phase, not even through an empty list item.
  : >"${LOG_DIR}/state/phase"
  run phase_fn login --only-from=logged-in,,login
  [ "$status" -eq 3 ]
  rm -f "${LOG_DIR}/state/phase"
  run phase_fn login --only-from=logged-in,login,restarting
  [ "$status" -eq 3 ]
  [ ! -e "${LOG_DIR}/state/phase" ]
}

@test "the entrypoint's own write is never refused (it is the one that ends the gateway)" {
  mkdir -p "${LOG_DIR}/state"
  echo stopping >"${LOG_DIR}/state/phase"
  run phase_fn stopped
  [ "$status" -eq 0 ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "stopped" ]
}

@test "two writers at once never publish an empty or mixed phase file" {
  mkdir -p "${LOG_DIR}/state"
  echo starting >"${LOG_DIR}/state/phase"
  # Two writers alternate between long and short tokens as fast as they can while a reader
  # samples the file. Every sample must be one whole token.
  bash -c "source '${BROKERSRE_LIB}/log.sh'; for i in \$(seq 1 150); do phase_write existing-session; phase_write login; done" >/dev/null 2>&1 3>&- &
  writer_a=$!
  bash -c "source '${BROKERSRE_LIB}/log.sh'; for i in \$(seq 1 150); do phase_write 2fa-pending --unless-ending; phase_write logged-in --unless-ending; done" >/dev/null 2>&1 3>&- &
  writer_b=$!
  bad=0
  samples=0
  while kill -0 "${writer_a}" 2>/dev/null || kill -0 "${writer_b}" 2>/dev/null; do
    value="$(cat "${LOG_DIR}/state/phase" 2>/dev/null)" || value="<unreadable>"
    samples=$((samples + 1))
    case "${value}" in
      starting | existing-session | login | 2fa-pending | logged-in) ;;
      *)
        bad=$((bad + 1))
        echo "bad sample: '${value}'"
        ;;
    esac
  done
  wait "${writer_a}" "${writer_b}"
  [ "${samples}" -gt 0 ]
  [ "${bad}" -eq 0 ]
  [ -z "$(find "${LOG_DIR}/state" -name 'phase.tmp*')" ]
}

@test "a phase file that cannot be written returns 1 and says nothing on stderr" {
  # The callers decide what a failed write means (the classifier goes on, the watchdog trips
  # anyway); bash's own "Permission denied" for the redirect was noise on the container log.
  if [ "$(id -u)" -eq 0 ]; then skip "root ignores directory permissions"; fi
  mkdir -p "${LOG_DIR}/state"
  echo logged-in >"${LOG_DIR}/state/phase"
  chmod 0500 "${LOG_DIR}/state"
  run --separate-stderr phase_fn login
  [ "$status" -eq 1 ]
  [ -z "$stderr" ] || { echo "stderr: ${stderr}"; false; }
  [ "$(cat "${LOG_DIR}/state/phase")" == "logged-in" ]
}

@test "a state directory that cannot hold a lock file does not cost the phase" {
  mkdir -p "${LOG_DIR}/state"
  # A directory where the lock file should be: opening the lock fails, the write must not.
  mkdir "${LOG_DIR}/state/.phase.lock"
  run phase_fn logged-in
  [ "$status" -eq 0 ]
  [ "$(cat "${LOG_DIR}/state/phase")" == "logged-in" ]
}
