#!/usr/bin/env bats
# Unit tests for render-config.sh: secrets via _FILE, rendered config permissions, env hygiene.

setup() {
  : "${BROKERSRE_LIB:?set BROKERSRE_LIB to rootfs/usr/local/lib/brokersre}"
  export RUN_DIR="$(mktemp -d)"
  export TWS_SETTINGS_PATH="$(mktemp -d)"
  export LOG_DIR="$(mktemp -d)"
  export IBC_TEMPLATE="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/ibc.config.ini.tmpl"
  export JTS_TEMPLATE="${BATS_TEST_DIRNAME}/../../../rootfs/etc/brokersre/jts.ini.tmpl"
  export TRADING_MODE=paper READ_ONLY_API=yes TWOFA_TIMEOUT_ACTION=restart RELOGIN_AFTER_TWOFA_TIMEOUT=yes \
         TWOFA_EXIT_INTERVAL=60 EXISTING_SESSION_DETECTED_ACTION=primary TWS_ACCEPT_INCOMING=reject \
         ALLOW_BLIND_TRADING=no BYPASS_WARNING=yes IBC_COMMAND_SERVER_PORT=7462 IBC_SUPPRESS_INFO_MESSAGES=no \
         TIME_ZONE=America/New_York CUSTOM_CONFIG=no
  SECRETS="$(mktemp -d)"
  printf 'dummyuser' > "${SECRETS}/u"
  printf 'hunter2hunter2$pecial' > "${SECRETS}/p"
}

teardown() {
  rm -rf "${RUN_DIR}" "${TWS_SETTINGS_PATH}" "${LOG_DIR}" "${SECRETS}"
}

# Runs render_config with the entrypoint's shell options, so a command that fails inside it
# ends the run here as it would end the container's start.
render() {
  bash -c "set -euo pipefail; source '${BROKERSRE_LIB}/common.sh'; source '${BROKERSRE_LIB}/render-config.sh'; render_config; $1"
}

@test "credentials from _FILE land in config.ini with mode 0600 and are not expanded" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  run render 'true'
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "${RUN_DIR}/config.ini")" == "600" ]
  grep -q '^IbLoginId=dummyuser$' "${RUN_DIR}/config.ini"
  grep -q '^IbPassword=hunter2hunter2$pecial$' "${RUN_DIR}/config.ini"
  grep -q '^CommandServerPort=7462$' "${RUN_DIR}/config.ini"
  grep -q '^BindAddress=127.0.0.1$' "${RUN_DIR}/config.ini"
  grep -q '^ReadOnlyApi=yes$' "${RUN_DIR}/config.ini"
  grep -q '^TradingMode=paper$' "${RUN_DIR}/config.ini"
}

@test "secrets are unset from the environment after rendering" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  run render 'echo "U=${TWS_USERID:-unset} P=${TWS_PASSWORD:-unset} F=${TWS_PASSWORD_FILE:-unset}"'
  [ "$status" -eq 0 ]
  [[ "$output" == *"U=unset P=unset F=unset"* ]]
}

@test "unset optional variables render as empty values, never as literal placeholders" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  unset TWOFA_DEVICE AUTO_RESTART_TIME
  render 'true' >/dev/null
  grep -q '^SecondFactorDevice=$' "${RUN_DIR}/config.ini"
  grep -q '^AutoRestartTime=$' "${RUN_DIR}/config.ini"
  ! grep -q '\${' "${RUN_DIR}/config.ini" || false
}

@test "jts.ini is created from the template with the time zone when absent" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  run render 'true'
  [ "$status" -eq 0 ]
  grep -q '^TimeZone=America/New_York$' "${TWS_SETTINGS_PATH}/jts.ini"
  [[ "$output" == *'"event":"jts_ini_written"'* ]]
}

# A jts.ini the Gateway has used: its own settings, written in its order. Only the [Logon]
# TimeZone line may change on a later start.
gateway_jts() {
  printf '%s\n' '[IBGateway]' 'WriteDebug=false' 'TrustedIPs=127.0.0.1' 'ApiOnly=true' \
    'MainWindow.Height=550' '[Logon]' 'Locale=en' 'TimeZone=Europe/Zurich' 'displayedproxymsg=1' \
    'UseSSL=true' 's3store=true' 'tradingMode=p' '[Communication]' 'Peer=cdc1.ibllc.com:4001' \
    'Region=usr' >"${TWS_SETTINGS_PATH}/jts.ini"
}

@test "an existing jts.ini takes the TIME_ZONE of this start and keeps every other line" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  gateway_jts
  sed 's|^TimeZone=Europe/Zurich$|TimeZone=America/New_York|' "${TWS_SETTINGS_PATH}/jts.ini" >"${SECRETS}/want"
  run render 'true'
  [ "$status" -eq 0 ]
  diff "${SECRETS}/want" "${TWS_SETTINGS_PATH}/jts.ini"
  [[ "$output" == *'"event":"jts_ini_time_zone_set"'* ]]
  [[ "$output" == *'"data":{"from":"Europe/Zurich","to":"America/New_York"}'* ]]
}

@test "a jts.ini already in TIME_ZONE is left as it is, not rewritten" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p" TIME_ZONE=Europe/Zurich
  gateway_jts
  cp -p "${TWS_SETTINGS_PATH}/jts.ini" "${SECRETS}/want"
  inode="$(stat -c %i "${TWS_SETTINGS_PATH}/jts.ini")"
  run render 'true'
  [ "$status" -eq 0 ]
  cmp "${SECRETS}/want" "${TWS_SETTINGS_PATH}/jts.ini"
  [ "$(stat -c %i "${TWS_SETTINGS_PATH}/jts.ini")" == "${inode}" ]
  [[ "$output" == *'"event":"jts_ini_kept"'* ]]
  [[ "$output" != *'jts_ini_time_zone_set'* ]]
}

@test "a TimeZone line outside [Logon] is not the Gateway's zone and stays" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  printf '%s\n' '[Logon]' 'Locale=en' 'TimeZone=Europe/Zurich' '[Other]' 'TimeZone=Asia/Tokyo' \
    >"${TWS_SETTINGS_PATH}/jts.ini"
  render 'true' >/dev/null
  [ "$(cat "${TWS_SETTINGS_PATH}/jts.ini")" == "$(printf '%s\n' '[Logon]' 'Locale=en' \
    'TimeZone=America/New_York' '[Other]' 'TimeZone=Asia/Tokyo')" ]
}

@test "a [Logon] section without TimeZone gains the line at the end of the section" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  printf '%s\n' '[IBGateway]' 'ApiOnly=true' '[Logon]' 'Locale=en' '[Communication]' 'Region=usr' \
    >"${TWS_SETTINGS_PATH}/jts.ini"
  run render 'true'
  [ "$(cat "${TWS_SETTINGS_PATH}/jts.ini")" == "$(printf '%s\n' '[IBGateway]' 'ApiOnly=true' \
    '[Logon]' 'Locale=en' 'TimeZone=America/New_York' '[Communication]' 'Region=usr')" ]
  [[ "$output" == *'"data":{"from":"","to":"America/New_York"}'* ]]
}

@test "a jts.ini without a [Logon] section gains one at the end" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  printf '%s\n' '[IBGateway]' 'ApiOnly=true' >"${TWS_SETTINGS_PATH}/jts.ini"
  render 'true' >/dev/null
  [ "$(cat "${TWS_SETTINGS_PATH}/jts.ini")" == "$(printf '%s\n' '[IBGateway]' 'ApiOnly=true' \
    '[Logon]' 'TimeZone=America/New_York')" ]
}

@test "a [Logon] section as the last section without TimeZone gains it at the end of the file" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  printf '%s\n' '[IBGateway]' 'ApiOnly=true' '[Logon]' 'Locale=en' >"${TWS_SETTINGS_PATH}/jts.ini"
  render 'true' >/dev/null
  [ "$(cat "${TWS_SETTINGS_PATH}/jts.ini")" == "$(printf '%s\n' '[IBGateway]' 'ApiOnly=true' \
    '[Logon]' 'Locale=en' 'TimeZone=America/New_York')" ]
}

@test "a second TimeZone line in [Logon] is dropped, so the Gateway cannot read the old zone" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  printf '%s\n' '[Logon]' 'TimeZone=Europe/Zurich' 'Locale=en' 'TimeZone=Asia/Tokyo' \
    >"${TWS_SETTINGS_PATH}/jts.ini"
  render 'true' >/dev/null
  [ "$(cat "${TWS_SETTINGS_PATH}/jts.ini")" == "$(printf '%s\n' '[Logon]' \
    'TimeZone=America/New_York' 'Locale=en')" ]
}

@test "a jts.ini with CRLF line ends keeps them on the rewritten line" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  printf '%s\r\n' '[Logon]' 'TimeZone=Europe/Zurich' 'Locale=en' >"${TWS_SETTINGS_PATH}/jts.ini"
  render 'true' >/dev/null
  [ "$(od -An -c "${TWS_SETTINGS_PATH}/jts.ini" | tr -s ' \n' ' ')" == \
    "$(printf '%s\r\n' '[Logon]' 'TimeZone=America/New_York' 'Locale=en' | od -An -c | tr -s ' \n' ' ')" ]
}

@test "the rewritten jts.ini keeps its file mode" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  gateway_jts
  chmod 0640 "${TWS_SETTINGS_PATH}/jts.ini"
  render 'true' >/dev/null
  [ "$(stat -c %a "${TWS_SETTINGS_PATH}/jts.ini")" == "640" ]
  [ -z "$(find "${TWS_SETTINGS_PATH}" -name '*.tmp*')" ]
}

@test "a TIME_ZONE that is empty or no zone name never edits an existing jts.ini" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  gateway_jts
  cp -p "${TWS_SETTINGS_PATH}/jts.ini" "${SECRETS}/want"
  for zone in '' $'America/New_York\nApiOnly=false' 'Europe/Zurich ' 'Mars/Olympus=1'; do
    TIME_ZONE="${zone}" run render 'true'
    [ "$status" -eq 0 ]
    cmp "${SECRETS}/want" "${TWS_SETTINGS_PATH}/jts.ini"
    [[ "$output" == *'"level":"warn","event":"jts_ini_time_zone_skipped"'* ]]
  done
}

@test "a TIME_ZONE that is no zone name is never written into a new jts.ini" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  TIME_ZONE=$'America/New_York\nApiOnly=false' run render 'true'
  [ "$status" -eq 0 ]
  grep -q '^TimeZone=$' "${TWS_SETTINGS_PATH}/jts.ini"
  grep -q '^ApiOnly=true$' "${TWS_SETTINGS_PATH}/jts.ini"
  ! grep -q 'ApiOnly=false' "${TWS_SETTINGS_PATH}/jts.ini" || false
  [[ "$output" == *'"event":"jts_ini_time_zone_skipped"'* ]]
}

@test "zone names the Gateway accepts are written, including UTC and a GMT offset" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  for zone in UTC Etc/GMT+5 GMT+05:00 America/Argentina/Buenos_Aires America/Port-au-Prince; do
    gateway_jts
    TIME_ZONE="${zone}" render 'true' >/dev/null
    grep -qx "TimeZone=${zone}" "${TWS_SETTINGS_PATH}/jts.ini"
  done
}

@test "an old TimeZone value that is no zone name is reported as unrecognised, never repeated" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  printf '%s\n' '[Logon]' 'TimeZone=Europe/Zurich "x":"y"' >"${TWS_SETTINGS_PATH}/jts.ini"
  run render 'true'
  [ "$status" -eq 0 ]
  [[ "$output" == *'"data":{"from":"unrecognised","to":"America/New_York"}'* ]]
  [[ "$output" != *'"x"'* ]]
  [[ "$output" != *'Zurich'* ]]
}

@test "a replacement that fails leaves jts.ini and no copy behind, and the start goes on" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  gateway_jts
  cp -p "${TWS_SETTINGS_PATH}/jts.ini" "${SECRETS}/want"
  mkdir "${SECRETS}/bin"
  # A rename onto a bind-mounted file fails (EBUSY); this mv fails for jts.ini only.
  printf '%s\n' '#!/usr/bin/env bash' 'case "${@: -1}" in *jts.ini) exit 1 ;; esac' 'exec /bin/mv "$@"' \
    >"${SECRETS}/bin/mv"
  chmod +x "${SECRETS}/bin/mv"
  PATH="${SECRETS}/bin:${PATH}" run render 'echo after-render'
  [ "$status" -eq 0 ]
  [[ "$output" == *after-render* ]]
  cmp "${SECRETS}/want" "${TWS_SETTINGS_PATH}/jts.ini"
  [ -z "$(find "${TWS_SETTINGS_PATH}" -name '*.tmp*')" ]
  [[ "$output" == *'"level":"warn","event":"jts_ini_time_zone_skipped"'* ]]
}

@test "a jts.ini that is a symbolic link stays a link, and its target takes the zone" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  mkdir "${TWS_SETTINGS_PATH}/real"
  printf '%s\n' '[Logon]' 'TimeZone=Europe/Zurich' >"${TWS_SETTINGS_PATH}/real/jts.ini"
  ln -s real/jts.ini "${TWS_SETTINGS_PATH}/jts.ini"
  render 'true' >/dev/null
  [ -L "${TWS_SETTINGS_PATH}/jts.ini" ]
  [ "$(cat "${TWS_SETTINGS_PATH}/real/jts.ini")" == "$(printf '%s\n' '[Logon]' 'TimeZone=America/New_York')" ]
}

# fake_tool NAME CONDITION: put a NAME on PATH that writes "partial" and fails when CONDITION
# (a bash test on its arguments and environment) holds, and runs the real NAME otherwise.
fake_tool() {
  mkdir -p "${SECRETS}/bin"
  printf '%s\n' '#!/usr/bin/env bash' "if $2; then printf partial; exit 2; fi" \
    "exec /usr/bin/$1 \"\$@\"" >"${SECRETS}/bin/$1"
  chmod +x "${SECRETS}/bin/$1"
}

@test "a new jts.ini that cannot be written fully is not left behind, and the start goes on" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  # A full settings volume: the template is cut short. The jts.ini call is the one whose
  # variable list is $TIME_ZONE.
  fake_tool envsubst '[ "${1:-}" = "\$TIME_ZONE" ]'
  PATH="${SECRETS}/bin:${PATH}" run render 'echo after-render'
  [ "$status" -eq 0 ]
  [[ "$output" == *after-render* ]]
  [ ! -e "${TWS_SETTINGS_PATH}/jts.ini" ]
  [ -z "$(find "${TWS_SETTINGS_PATH}" -name '*.tmp*')" ]
  [[ "$output" == *'"level":"warn","event":"jts_ini_time_zone_skipped"'* ]]
  [[ "$output" != *'jts_ini_written'* ]]
}

@test "a rewrite cut short leaves jts.ini and no copy behind, and the start goes on" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  gateway_jts
  cp -p "${TWS_SETTINGS_PATH}/jts.ini" "${SECRETS}/want"
  # awk writes part of the copy, then fails (a full volume).
  fake_tool awk '[ -n "${JTS_OUT:-}" ] && printf partial >"${JTS_OUT}"'
  PATH="${SECRETS}/bin:${PATH}" run render 'echo after-render'
  [ "$status" -eq 0 ]
  [[ "$output" == *after-render* ]]
  cmp "${SECRETS}/want" "${TWS_SETTINGS_PATH}/jts.ini"
  [ -z "$(find "${TWS_SETTINGS_PATH}" -name '*.tmp*')" ]
  [[ "$output" == *'"level":"warn","event":"jts_ini_time_zone_skipped"'* ]]
}

@test "a jts.ini link to a file not yet there is created through the link" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  mkdir "${TWS_SETTINGS_PATH}/real"
  ln -s real/jts.ini "${TWS_SETTINGS_PATH}/jts.ini"
  run render 'true'
  [ "$status" -eq 0 ]
  [ -L "${TWS_SETTINGS_PATH}/jts.ini" ]
  grep -qx 'TimeZone=America/New_York' "${TWS_SETTINGS_PATH}/real/jts.ini"
  grep -qx 'ApiOnly=true' "${TWS_SETTINGS_PATH}/real/jts.ini"
  [[ "$output" == *'"event":"jts_ini_written"'* ]]
}

@test "a jts.ini link that leads nowhere is reported, and the start goes on" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  for case in missing-dir loop; do
    rm -f "${TWS_SETTINGS_PATH}/jts.ini" "${TWS_SETTINGS_PATH}/other.ini"
    if [ "${case}" = missing-dir ]; then
      ln -s no/such/dir/jts.ini "${TWS_SETTINGS_PATH}/jts.ini"
    else
      ln -s other.ini "${TWS_SETTINGS_PATH}/jts.ini"
      ln -s jts.ini "${TWS_SETTINGS_PATH}/other.ini"
    fi
    run render 'echo after-render'
    [ "$status" -eq 0 ]
    [[ "$output" == *after-render* ]]
    [[ "$output" == *'"level":"warn","event":"jts_ini_time_zone_skipped"'* ]]
    [ -z "$(find "${TWS_SETTINGS_PATH}" -name '*.tmp*')" ]
  done
}

@test "lines added at the end of a CRLF jts.ini end in CRLF too" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  printf '%s\r\n' '[IBGateway]' 'ApiOnly=true' >"${TWS_SETTINGS_PATH}/jts.ini"
  render 'true' >/dev/null
  [ "$(od -An -c "${TWS_SETTINGS_PATH}/jts.ini" | tr -s ' \n' ' ')" == \
    "$(printf '%s\r\n' '[IBGateway]' 'ApiOnly=true' '[Logon]' 'TimeZone=America/New_York' | od -An -c | tr -s ' \n' ' ')" ]
}

@test "a jts.ini that cannot be replaced is reported and the start goes on" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  [ "$(id -u)" -ne 0 ] || skip "root writes into a read-only directory"
  gateway_jts
  cp -p "${TWS_SETTINGS_PATH}/jts.ini" "${SECRETS}/want"
  chmod 0555 "${TWS_SETTINGS_PATH}"
  run render 'echo after-render'
  chmod 0755 "${TWS_SETTINGS_PATH}"
  [ "$status" -eq 0 ]
  [[ "$output" == *after-render* ]]
  cmp "${SECRETS}/want" "${TWS_SETTINGS_PATH}/jts.ini"
  [[ "$output" == *'"level":"warn","event":"jts_ini_time_zone_skipped"'* ]]
}

@test "setting both TWS_PASSWORD and TWS_PASSWORD_FILE is refused" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p" TWS_PASSWORD=x
  run render 'true'
  [ "$status" -ne 0 ]
  [[ "$output" == *"config_conflict"* ]]
}

@test "missing credentials fail fast with a structured error" {
  run render 'true'
  [ "$status" -ne 0 ]
  echo "$output" | tail -1 | jq -e '.event == "config_missing" and .level == "error"' >/dev/null
}

@test "CUSTOM_CONFIG=yes uses the operator file and renders nothing" {
  export CUSTOM_CONFIG=yes
  printf 'IbLoginId=custom\n' > "${RUN_DIR}/config.ini"
  run render 'true'
  [ "$status" -eq 0 ]
  grep -q '^IbLoginId=custom$' "${RUN_DIR}/config.ini"
}

# IBC reads config.ini with java.util.Properties.load(InputStream): ISO-8859-1 bytes, backslash
# as the escape character, leading whitespace of a value dropped. A credential must therefore be
# written in .properties escaping or IBC types a different password than the user set.
@test "a backslash in the password is escaped for IBC's .properties parser" {
  printf 'dummyuser' > "${SECRETS}/u"
  printf 'hunter2\\x\\\\y' > "${SECRETS}/p"
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  run render 'true'
  [ "$status" -eq 0 ]
  grep -q -F -x 'IbPassword=hunter2\\x\\\\y' "${RUN_DIR}/config.ini"
}

@test "leading whitespace of a credential survives the .properties parser" {
  printf 'dummyuser' > "${SECRETS}/u"
  printf ' hunter2 lead' > "${SECRETS}/p"
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  run render 'true'
  [ "$status" -eq 0 ]
  grep -q -F -x 'IbPassword=\ hunter2 lead' "${RUN_DIR}/config.ini"
}

@test "non-ASCII credential characters are written as \\uXXXX escapes (incl. surrogate pairs)" {
  printf 'dummyuser' > "${SECRETS}/u"
  # a-umlaut (U+00E4), euro sign (U+20AC), an emoji (U+1F600 = surrogates D83D DE00)
  printf 'hunter2\xc3\xa4\xe2\x82\xac\xf0\x9f\x98\x80' > "${SECRETS}/p"
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  run render 'true'
  [ "$status" -eq 0 ]
  # The expected escapes are assembled from parts so that no editor or tool turns a literal
  # backslash-u sequence back into the character it stands for.
  bs='\'
  grep -q -F -x "IbPassword=hunter2${bs}u00e4${bs}u20ac${bs}ud83d${bs}ude00" "${RUN_DIR}/config.ini"
  # The rendered file is pure ASCII, so the parser's ISO-8859-1 decoding cannot corrupt it.
  ! LC_ALL=C grep -q '[^ -~]' "${RUN_DIR}/config.ini" || false
}

@test "the username gets the same escaping as the password" {
  printf 'dummy\\user' > "${SECRETS}/u"
  printf 'hunter2hunter2' > "${SECRETS}/p"
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  run render 'true'
  [ "$status" -eq 0 ]
  grep -q -F -x 'IbLoginId=dummy\\user' "${RUN_DIR}/config.ini"
}

@test "TRADING_MODE other than live or paper is rejected (one session per container)" {
  run bash -c "source '${BROKERSRE_LIB}/common.sh'; TRADING_MODE=both set_ports"
  [ "$status" -ne 0 ]
  run bash -c "source '${BROKERSRE_LIB}/common.sh'; TRADING_MODE=live set_ports; echo \$API_PORT \$SOCAT_PORT"
  [ "$output" == "4001 4003" ]
  run bash -c "source '${BROKERSRE_LIB}/common.sh'; TRADING_MODE=paper set_ports; echo \$API_PORT \$SOCAT_PORT"
  [ "$output" == "4002 4004" ]
}

# config_hash: a fingerprint of the non-secret configuration, carried by the config_rendered
# event, so a reader can tell that the configuration changed between two starts. It must not
# depend on the credentials: a hash that included the password would let anyone who sees the
# events test password guesses offline.
config_hash() {
  render 'true' | jq -r 'select(.event == "config_rendered") | .data.config_hash'
}

@test "config_rendered carries a 16-hex config_hash that is stable for the same settings" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  a="$(config_hash)"
  b="$(config_hash)"
  [[ "${a}" =~ ^[0-9a-f]{16}$ ]]
  [ "${a}" == "${b}" ]
}

@test "config_hash changes when a setting changes" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  a="$(config_hash)"
  export READ_ONLY_API=no
  b="$(config_hash)"
  [ "${a}" != "${b}" ]
}

@test "config_hash does not depend on the username or the password" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  a="$(config_hash)"
  printf 'anotheruser' > "${SECRETS}/u"
  printf 'hunter2-a-different-password' > "${SECRETS}/p"
  b="$(config_hash)"
  [ "${a}" == "${b}" ]
}

@test "no event of the rendering step contains the username or the password" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  run render 'true'
  [[ "$output" != *"dummyuser"* ]]
  [[ "$output" != *"hunter2hunter2"* ]]
}

# twofa_max_prompts (reviews Y3 and F1): the second-factor prompt cap the classifier of this
# start begins with. The entrypoint sets EFFECTIVE_PROMPT_CAP (a shell variable, never exported)
# before render_config: TWOFA_MAX_PROMPTS when it sets a cap, 3 within 24 h after an expiry with
# no requested stop since, else 0; the implicit 3 lasts until the start's first completed login
# (classify.bats). Without it the key is left out rather than guessed.
rendered_prompt_cap() {
  bash -c "set -euo pipefail; source '${BROKERSRE_LIB}/common.sh'; source '${BROKERSRE_LIB}/render-config.sh'; $1 render_config" \
    | jq -r 'select(.event == "config_rendered") | .data | if has("twofa_max_prompts") then .twofa_max_prompts else "absent" end'
}

@test "config_rendered carries the start's effective second-factor prompt cap, and no guess without one" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  [ "$(rendered_prompt_cap 'EFFECTIVE_PROMPT_CAP=3;')" == "3" ]
  [ "$(rendered_prompt_cap 'EFFECTIVE_PROMPT_CAP=0;')" == "0" ]
  [ "$(rendered_prompt_cap '')" == "absent" ]
  [ "$(rendered_prompt_cap 'EFFECTIVE_PROMPT_CAP=three;')" == "absent" ]
}

@test "config_hash does not depend on the effective prompt cap, only on the operator's setting" {
  export TWS_USERID_FILE="${SECRETS}/u" TWS_PASSWORD_FILE="${SECRETS}/p"
  a="$(config_hash)"
  b="$(bash -c "set -euo pipefail; source '${BROKERSRE_LIB}/common.sh'; source '${BROKERSRE_LIB}/render-config.sh'; EFFECTIVE_PROMPT_CAP=3 render_config" \
    | jq -r 'select(.event == "config_rendered") | .data.config_hash')"
  [ "${a}" == "${b}" ]
}
