#!/usr/bin/env bash
# Render IBC's config.ini and the Gateway's jts.ini from templates and the environment.
#
# Purpose: turn the documented environment variables (docs/env-vars.md) into the two files IBC
# and IB Gateway read, with the credentials present only in the tmpfs-resident config.ini.
#
# Contract (sourced by entrypoint.sh after common.sh):
#   render_config
#     - CUSTOM_CONFIG=yes: use ${RUN_DIR}/config.ini supplied by the operator (mounted), render nothing.
#     - otherwise: file_env TWS_USERID / TWS_PASSWORD / VNC_SERVER_PASSWORD, envsubst the IBC
#       template into ${RUN_DIR}/config.ini (mode 0600), then unset every secret.
#     - in both cases: render_jts_ini writes jts.ini into TWS_SETTINGS_PATH when absent and
#       otherwise sets only its [Logon] TimeZone to TIME_ZONE (the Gateway's other edits survive).
#   Exported for later stages: VNC_SERVER_PASSWORD is unset after start-vnc reads it, see start-vnc.sh.
#
# Why envsubst with an explicit variable list: an unlisted ${...} in the template (or a
# password containing a dollar sign) must never be expanded.

IBC_TEMPLATE="${IBC_TEMPLATE:-/etc/brokersre/ibc.config.ini.tmpl}"
JTS_TEMPLATE="${JTS_TEMPLATE:-/etc/brokersre/jts.ini.tmpl}"
IBC_INI="${RUN_DIR}/config.ini"
# shellcheck disable=SC2016  # literal $NAMES are the envsubst allow-list; bash must not expand them
IBC_VARS='$TWS_USERID $TWS_PASSWORD $TWOFA_DEVICE $RELOGIN_AFTER_TWOFA_TIMEOUT $TWOFA_EXIT_INTERVAL $TRADING_MODE $EXISTING_SESSION_DETECTED_ACTION $TWS_MASTER_CLIENT_ID $READ_ONLY_API $BYPASS_WARNING $AUTO_LOGOFF_TIME $AUTO_RESTART_TIME $TWS_ACCEPT_INCOMING $ALLOW_BLIND_TRADING $SAVE_TWS_SETTINGS $IBC_COMMAND_SERVER_PORT $IBC_SUPPRESS_INFO_MESSAGES'
# shellcheck disable=SC2016
JTS_VARS='$TIME_ZONE'

# properties_escape VALUE: print VALUE in java.util.Properties escaping, as pure ASCII.
#
# Why: IBC loads config.ini with Properties.load(InputStream). That parser decodes the bytes as
# ISO-8859-1, treats a backslash as the escape character and drops leading whitespace of a
# value, so a credential written verbatim is silently altered when it contains a backslash, a
# non-ASCII character or a leading space, and IBC then types a wrong password. Repeated wrong
# passwords can lock an IBKR account, hence the exact escaping:
#   backslash -> \\ ; a leading space -> "\ " ; tab, LF, CR -> \t \n \r ;
#   every other character outside printable ASCII -> \uXXXX (UTF-16 code units, so a code
#   point above U+FFFF becomes a surrogate pair).
# Contract: VALUE is UTF-8 text; the output contains only bytes 0x20-0x7E and round-trips
# through Properties.load to VALUE. Uses bash builtins only (the secret never reaches `ps`).
properties_escape() {
  # Character (not byte) indexing for the loop below; C.UTF-8 is built into glibc.
  local LC_ALL=C.UTF-8
  local value="$1" out="" ch esc
  local -i code i high low
  for ((i = 0; i < ${#value}; i++)); do
    ch="${value:i:1}"
    printf -v code '%d' "'${ch}"
    # A byte that is not valid UTF-8 comes back as a (possibly negative) byte value.
    if ((code < 0)); then code=$((code + 256)); fi
    if ((code == 92)); then
      # shellcheck disable=SC1003  # two literal backslashes: the escaped form of one backslash
      out+='\\'
    elif ((code == 32 && i == 0)); then
      out+='\ '
    elif ((code == 9)); then
      out+='\t'
    elif ((code == 10)); then
      out+='\n'
    elif ((code == 13)); then
      out+='\r'
    elif ((code >= 32 && code <= 126)); then
      out+="${ch}"
    elif ((code > 65535)); then
      high=$((55296 + ((code - 65536) >> 10)))
      low=$((56320 + ((code - 65536) & 1023)))
      printf -v esc '\\u%04x\\u%04x' "${high}" "${low}"
      out+="${esc}"
    else
      printf -v esc '\\u%04x' "${code}"
      out+="${esc}"
    fi
  done
  printf '%s' "${out}"
}

# config_fingerprint: print 16 hex characters that identify the NON-SECRET configuration.
#
# Purpose: an operator or an auditor wants to know that the configuration changed between two
# starts ("who changed what, when"). The fingerprint is the SHA-256 of config.ini without its
# credential lines, plus the settings that live only in the environment.
# Why the credentials are excluded: events leave the host. A hash that depended on the password
# would let anyone who can read the events test password guesses offline, and it would change
# on every password rotation although nothing about the gateway's behaviour changed.
config_fingerprint() {
  {
    grep -v -i -E '^[[:space:]]*(IbLoginId|IbPassword|FIXLoginId|FIXPassword)[[:space:]]*[=:]' "${IBC_INI}" 2>/dev/null
    printf '%s\n' "TIME_ZONE=${TIME_ZONE:-}" "TWOFA_TIMEOUT_ACTION=${TWOFA_TIMEOUT_ACTION:-}" \
      "TWOFA_MAX_PROMPTS=${TWOFA_MAX_PROMPTS:-}" "RELAY_MODE=${RELAY_MODE:-}" "JAVA_HEAP_MB=${JAVA_HEAP_MB:-}" \
      "CUSTOM_CONFIG=${CUSTOM_CONFIG:-no}"
  } | sha256sum | cut -c1-16
}

# config_data: the `data` object of the config_rendered / config_custom event. twofa_max_prompts
# is the second-factor prompt cap the classifier of this start begins with (EFFECTIVE_PROMPT_CAP,
# set by the entrypoint: review Y3); an implicit cap (TWOFA_MAX_PROMPTS sets none) applies until
# the start's first completed login only (review F1, classify-ibc-log.sh). It is left out when
# the entrypoint set none, rather than reported as 0 (no cap) without evidence.
config_data() {
  local -a prompt_cap=()
  if [[ "${EFFECTIVE_PROMPT_CAP:-}" =~ ^[0-9]{1,9}$ ]]; then
    prompt_cap=(twofa_max_prompts "${EFFECTIVE_PROMPT_CAP}")
  fi
  json_object config_hash "$(config_fingerprint)" trading_mode "${TRADING_MODE:-}" \
    read_only_api "${READ_ONLY_API:-}" auto_restart_time "${AUTO_RESTART_TIME:-}" time_zone "${TIME_ZONE:-}" \
    "${prompt_cap[@]}"
}

render_config() {
  mkdir -p "${RUN_DIR}" "${TWS_SETTINGS_PATH}"
  if [ "${CUSTOM_CONFIG:-no}" = "yes" ]; then
    if [ ! -r "${IBC_INI}" ]; then
      log_event entrypoint error config_missing "CUSTOM_CONFIG=yes but ${IBC_INI} is not readable"
      exit 1
    fi
    log_event_data entrypoint info config_custom "$(config_data)" "using operator-supplied ${IBC_INI}"
  else
    file_env TWS_USERID
    file_env TWS_PASSWORD
    if [ -z "${TWS_USERID:-}" ] || [ -z "${TWS_PASSWORD:-}" ]; then
      log_event entrypoint error config_missing "TWS_USERID and TWS_PASSWORD (or their _FILE variants) are required"
      exit 1
    fi
    : "${TWOFA_DEVICE:=}" "${TWS_MASTER_CLIENT_ID:=}" "${AUTO_LOGOFF_TIME:=}" "${AUTO_RESTART_TIME:=}" "${SAVE_TWS_SETTINGS:=}"
    export TWOFA_DEVICE TWS_MASTER_CLIENT_ID AUTO_LOGOFF_TIME AUTO_RESTART_TIME SAVE_TWS_SETTINGS
    umask 077
    # The two free-text values are escaped for IBC's .properties parser; only this one command
    # sees the escaped copies.
    TWS_USERID="$(properties_escape "${TWS_USERID}")" TWS_PASSWORD="$(properties_escape "${TWS_PASSWORD}")" \
      envsubst "${IBC_VARS}" <"${IBC_TEMPLATE}" >"${IBC_INI}.tmp"
    mv -f "${IBC_INI}.tmp" "${IBC_INI}"
    chmod 0600 "${IBC_INI}"
    umask 022
    log_event_data entrypoint info config_rendered "$(config_data)" "IBC config rendered to ${IBC_INI} (mode 0600)"
    unset_secret TWS_PASSWORD
    unset_secret TWS_USERID
  fi

  render_jts_ini
}

# The value of jts.ini's TimeZone that may be written: what Java's TimeZone takes as an id, an
# IANA name (America/Port-au-Prince, Etc/GMT+5), UTC or a custom offset (GMT+05:00). Anything
# else, a space, an `=` or a line break above all, could add lines to jts.ini, so it is refused.
JTS_ZONE_PATTERN='^[A-Za-z0-9_+/:-]{1,64}$'

# The awk program of render_jts_ini. Reads jts.ini, writes it to the file named by the
# environment variable JTS_OUT with the first TimeZone line of the [Logon] section set to
# JTS_ZONE, and prints the old value (empty when there was none).
#
# Contract, the same parsing IBC's JtsIniManager uses for its own keys: a line starting with
# `[` starts a section; a setting is the line starting with `TimeZone=`. A second TimeZone line
# in [Logon] is dropped (the Gateway could read the old zone from it), a [Logon] section without
# one gains it as its last line, a file without [Logon] gains the section at its end. Every
# other line is copied unchanged; a line ending in CR keeps it, and lines added at the end of
# the file take the line end of the last line. Values come from the environment (ENVIRON), not
# from `-v`, which would interpret backslashes. Not handled like Java's readAllLines: a file
# with CR-only line ends (awk sees one line, so a second [Logon] is appended) and section or key
# spellings IBC does not match either (`[logon]`, `TimeZone = x`); only hand-edited files have
# them.
# shellcheck disable=SC2016  # an awk program: its $0 is awk's, not the shell's
JTS_SYNC_AWK='
function emit(cr) { print "TimeZone=" zone cr > out; done = 1 }
BEGIN { zone = ENVIRON["JTS_ZONE"]; out = ENVIRON["JTS_OUT"]; section = ""; done = 0; found = 0; old = ""; eol = "" }
{
  line = $0; cr = ""
  if (sub(/\r$/, "", line)) cr = "\r"
  eol = cr
  if (substr(line, 1, 1) == "[") {
    if (section == "[Logon]" && !done) emit(cr)
    section = line
  } else if (section == "[Logon]" && substr(line, 1, 9) == "TimeZone=") {
    if (!found) { old = substr(line, 10); found = 1 }
    if (!done) emit(cr)
    next
  }
  print $0 > out
}
END {
  if (!done) {
    if (section != "[Logon]") print "[Logon]" eol > out
    emit(eol)
  }
  close(out)
  print old
}'

# render_jts_ini: make the Gateway's jts.ini carry the TIME_ZONE of this start.
#
# Purpose: the Gateway stamps its log lines (and IBC's after `Starting Gateway`) and reads its
# daily restart time in jts.ini's [Logon] TimeZone, while the agent, the doctor and the
# sidecar read TIME_ZONE. Until 2026-12 jts.ini was written only when absent, so a TIME_ZONE
# changed after the settings volume's first start left the Gateway in the old zone (monorepo
# L20). TIME_ZONE is therefore the source of truth on every start; every other setting the
# Gateway wrote into jts.ini is kept.
#
# Contract (runs before the Gateway starts, so no other process writes jts.ini). jts.ini is
# reached through a symbolic link to its target; every write goes to a temporary file in the
# target's directory, is flushed (sync FILE) and renamed over the target, so a crash or a full
# volume never leaves a half-written jts.ini:
#   - absent: rendered from JTS_TEMPLATE; event jts_ini_written.
#   - present, TimeZone already TIME_ZONE (and nothing else to correct): left as it is, not
#     even rewritten; event jts_ini_kept.
#   - present, another zone (or a duplicate TimeZone line, or no final line end): replaced,
#     mode kept, the owner becomes the container user; event jts_ini_time_zone_set with data
#     `from` (the old value; empty when there was none, `unrecognised` when it is no zone id)
#     and `to`.
#   - TIME_ZONE empty or not a zone id (JTS_ZONE_PATTERN): an existing jts.ini is not touched;
#     a new one gets an empty TimeZone value (the Gateway then picks its own zone); event
#     jts_ini_time_zone_skipped (warn). The event gives the value's length, never the value.
#   - a link that leads nowhere (a loop, a missing directory), or a file that cannot be read,
#     written or replaced: left as it is (when absent, IBC writes its own minimal jts.ini);
#     jts_ini_time_zone_skipped (warn).
# Never fails the start: a Gateway in the wrong zone is reported, a Gateway that never starts
# would be an outage.
render_jts_ini() {
  local file="${TWS_SETTINGS_PATH}/jts.ini" zone="${TIME_ZONE:-}" target tmp old note
  if ! target="$(readlink -f -- "${file}" 2>/dev/null)" || [ -z "${target}" ]; then
    log_event entrypoint warn jts_ini_time_zone_skipped "jts.ini in ${TWS_SETTINGS_PATH} is a link that leads to no file (a loop or a missing directory); it was not written"
    return 0
  fi
  if ! [[ "${zone}" =~ ${JTS_ZONE_PATTERN} ]]; then
    note="TIME_ZONE is empty"
    [ -z "${zone}" ] || note="TIME_ZONE (${#zone} characters) is no time-zone id: letters, digits and _ + / : - only, at most 64"
    if [ -e "${target}" ]; then
      log_event entrypoint warn jts_ini_time_zone_skipped "${note}; jts.ini in ${TWS_SETTINGS_PATH} keeps its TimeZone"
      return 0
    fi
    log_event entrypoint warn jts_ini_time_zone_skipped "${note}; the new jts.ini gets no TimeZone value"
    zone=""
  fi
  tmp="${target}.tmp.$$"
  if [ ! -e "${target}" ]; then
    if ! TIME_ZONE="${zone}" envsubst "${JTS_VARS}" 2>/dev/null <"${JTS_TEMPLATE}" >"${tmp}" \
      || ! sync -- "${tmp}" 2>/dev/null || ! mv -f -- "${tmp}" "${target}" 2>/dev/null; then
      rm -f -- "${tmp}"
      log_event entrypoint warn jts_ini_time_zone_skipped "jts.ini could not be created in ${TWS_SETTINGS_PATH}; IBC writes its own minimal one, without TIME_ZONE=${zone}"
      return 0
    fi
    log_event entrypoint info jts_ini_written "jts.ini created in ${TWS_SETTINGS_PATH} (TimeZone=${zone})"
    return 0
  fi
  if ! old="$(JTS_ZONE="${zone}" JTS_OUT="${tmp}" awk "${JTS_SYNC_AWK}" "${target}" 2>/dev/null)"; then
    rm -f -- "${tmp}"
    log_event entrypoint warn jts_ini_time_zone_skipped "jts.ini in ${TWS_SETTINGS_PATH} could not be read or its copy written; the Gateway keeps its TimeZone, not TIME_ZONE=${zone}"
    return 0
  fi
  if cmp -s -- "${tmp}" "${target}"; then
    rm -f -- "${tmp}"
    log_event entrypoint info jts_ini_kept "jts.ini in ${TWS_SETTINGS_PATH} already has TimeZone=${zone}; its other settings are the Gateway's"
    return 0
  fi
  if ! chmod --reference="${target}" -- "${tmp}" 2>/dev/null || ! sync -- "${tmp}" 2>/dev/null \
    || ! mv -f -- "${tmp}" "${target}" 2>/dev/null; then
    rm -f -- "${tmp}"
    log_event entrypoint warn jts_ini_time_zone_skipped "jts.ini in ${TWS_SETTINGS_PATH} could not be replaced; the Gateway keeps its TimeZone, not TIME_ZONE=${zone}"
    return 0
  fi
  [[ "${old}" =~ ${JTS_ZONE_PATTERN} ]] || [ -z "${old}" ] || old="unrecognised"
  note="TimeZone set to ${zone} (was ${old:-not set})"
  [ "${old}" != "${zone}" ] || note="TimeZone stays ${zone}; a second TimeZone line or a missing final line end was corrected"
  log_event_data entrypoint info jts_ini_time_zone_set "$(json_object from "${old}" to "${zone}")" \
    "jts.ini in ${TWS_SETTINGS_PATH}: ${note}; its other settings are kept"
}
