#!/usr/bin/env bash
# apply-config.sh [--initial] [--restart-gateway]   (installed to /usr/local/sbin by install.sh)
#
# Purpose   Bring this VM in line with its userData. The template (azure/bicep/vm.bicep) keeps
#           every setting an operator may want to change later in the VM's userData, which
#           can be changed in place and read from the instance metadata service; customData
#           cannot change after the VM was created. After redeploying the template with new
#           values, run this script (az vm run-command invoke ... --scripts
#           "/usr/local/sbin/apply-config.sh"):
#             1. read and validate the userData (nothing is touched when it is invalid);
#             2. render .env, docker-compose.vm.yml and config.json into a staging directory
#                and fetch the pinned commit of the repository;
#             3. decide whether applying would re-create the gateway container (its compose
#                configuration hash changes: image digest, a setting that reaches it, or its
#                definition in the new commit);
#             4. apply: install the staged files, check out the commit, install that commit's
#                scripts, docker compose up (only changed services are re-created).
# Gateway   A re-created gateway container means a restarted IB Gateway: a new IBKR login
#           with second-factor approval. The script therefore SAYS SO and stops (exit 3)
#           unless --restart-gateway is given. With the flag it first pulls every image of the
#           new configuration that the VM does not have yet (so that docker compose up pulls
#           nothing and only re-creates, seconds after the checks), then refuses (exit 4) while
#           a human may be approving a second factor:
#             - the gateway's phase is 2fa-pending;
#             - or its events show that the newest prompt is younger than 15 minutes and has no
#               completed login, rejected login or session end after it (outstanding_prompt:
#               between two prompts of an unanswered second factor the phase reads `login`);
#             - or the gateway container is not known to be stopped (running, paused,
#               restarting, being removed, or docker ps failed) and its phase or events cannot
#               be read: the phase file is missing, a read fails, exceeds IBGW_READ_TIMEOUT_S
#               or meets a rotation, or jq fails on them.
#           Each refusal names the way out when nobody will approve: stop the gateway container.
#           When the events cannot tell (no event of this container start, no events file, no
#           boot id or one that is not 16 hex characters), the phase decides alone and the
#           script says so. A container that is not running (stopped, or never started) shows
#           no prompt, so it is re-created.
#           A change that only concerns the shipper is applied without the flag, and leaves the
#           gateway container as it is: docker compose up brings up the other services only, so
#           a stopped container (the way out of a prompt nobody approves) or a missing one is
#           not started, and the script says how to start it.
# --initial First boot (install.sh): render and check out only; the stack unit starts it.
# Env       IBGW_ROOT (default /opt/ibgateway), IBGW_USERDATA_URL (sovereign clouds, tests),
#           IBGW_READ_TIMEOUT_S (default 30, a whole number from 1: the limit of each read
#           inside the gateway).
# Exit      0 applied or nothing to apply; 2 invalid userData; 3 the gateway would restart and
#           --restart-gateway was not given; 4 refused, a second factor may be outstanding;
#           5 the userData, the commit or an image of the userData could not be fetched;
#           1 docker compose could not list the new configuration's services, or it lists
#           none besides the gateway (nothing was changed), or docker compose up failed (the
#           files are in place);
#           64 an unknown argument or an invalid IBGW_READ_TIMEOUT_S. The decisive lines are
#           printed last, because az vm run-command keeps only the end of the output.
set -euo pipefail
umask 022

root="${IBGW_ROOT:-/opt/ibgateway}"
staging="${root}/staging"
read_timeout_s="${IBGW_READ_TIMEOUT_S:-30}"
# A prompt times out after 180 s (SecondFactorAuthenticationTimeout, fixed in the image's
# ibc.config.ini.tmpl) and an answered one ends in a completed login or an IBC exit within
# TWOFA_EXIT_INTERVAL (60 s by default), so the newest prompt of a second factor that someone
# can still approve is never this old. An older prompt with nothing after it was abandoned
# (for example: IBKR unreachable on the re-login), and refusing for it would block every
# restart until the container starts again.
prompt_fresh_s=900
userdata_url="${IBGW_USERDATA_URL:-http://169.254.169.254/metadata/instance/compute/userData?api-version=2021-01-01&format=text}"
# The keys of the userData document; vm.bicep writes exactly these (azure/tests/run.sh
# compares the two lists).
required_keys='schemaVersion gatewayImage vectorImage packRepository packCommit instanceLabel hostLabel shipRawLogs tradingMode readOnlyApi timeZone autoRestartTime dcrLogsEndpoint dcrImmutableId keyVaultName'

initial=no
restart_gateway=no
for argument in "$@"; do
  case "${argument}" in
    --initial) initial=yes ;;
    --restart-gateway) restart_gateway=yes ;;
    *)
      echo "apply-config: unknown argument ${argument}" >&2
      exit 64
      ;;
  esac
done
# A whole number of seconds from 1: `timeout 0` would never time out.
if [[ ! "${read_timeout_s}" =~ ^[1-9][0-9]*$ ]]; then
  echo "apply-config: IBGW_READ_TIMEOUT_S must be a whole number of seconds from 1; nothing was changed" >&2
  exit 64
fi

say() { printf 'apply-config: %s\n' "$1"; }

# compose_command <configuration root>: sets the array compose_cmd to the docker compose
# command of that root (an array, not a function, so that `timeout` can run it).
compose_command() {
  compose_cmd=(docker compose --project-name ibgw --env-file "$1/.env"
    --file "$1/pack/compose/docker-compose.example.yml"
    --file "$1/pack/compose/docker-compose.azure.yml"
    --file "$1/docker-compose.vm.yml"
    --profile azure)
}

# compose_at <configuration root> <docker compose arguments...>
compose_at() {
  local at="$1"
  shift
  compose_command "${at}"
  "${compose_cmd[@]}" "$@"
}

# read_gateway <path under /var/log/ibgateway>: print a file of the running gateway's log
# volume. Status: 0 printed; 3 the file does not exist (the shell in the container checks
# first, so a missing file is told apart from a failed read; docker's own failures are 1 and
# 125 to 127); 124, or 137 when the exec also ignored SIGTERM for 5 s and was killed, the read
# took longer than IBGW_READ_TIMEOUT_S; anything else the read failed (the container cannot be
# reached, the file vanished between the check and cat). The limit keeps a hung exec from
# holding the script until az vm run-command gives up. Standard input is /dev/null: timeout
# runs the exec in a background process group and docker compose exec reads standard input even
# with -T, so from a terminal (sudo in an SSH session) that read stopped the group with SIGTTIN,
# and the uutils timeout of Ubuntu 26.04 stopped with it: the limit never fired (review 3 of
# brokersre-ib-gateway PR #72).
read_gateway() {
  compose_command "${root}"
  # shellcheck disable=SC2016 # $1 belongs to the shell in the container
  timeout --kill-after=5 "${read_timeout_s}" "${compose_cmd[@]}" exec -T ib-gateway \
    sh -c '[ -e "$1" ] || exit 3; exec cat "$1"' sh "/var/log/ibgateway/$1" </dev/null 2>/dev/null
}

# gateway_active: fails only when docker reports no gateway container of the running
# configuration that is running, paused, restarting or being removed. A paused container keeps
# the prompt it showed and a restarting one comes back with a new login, and docker compose exec
# fails on both, so they count as running; so does a docker ps that fails. Created, exited and
# dead containers run no process that could show a prompt.
gateway_active() {
  local ids
  ids="$(docker ps --all --quiet --filter label=com.docker.compose.project=ibgw \
    --filter label=com.docker.compose.service=ib-gateway --filter status=running \
    --filter status=paused --filter status=restarting --filter status=removing)" || return 0
  [[ -n "${ids}" ]]
}

# outstanding_prompt: prints exactly one word.
#   yes         the running gateway's events show an open second-factor prompt;
#   stale       they show one, but it is older than prompt_fresh_s (abandoned, see above);
#   no          they show none;
#   unknown     they cannot tell: no state/boot_id, or neither events file (an image older
#               than log contract v2), a boot id that is not 16 hex characters, or no event of
#               the current container start;
#   unreadable  a read failed or took longer than IBGW_READ_TIMEOUT_S, events.jsonl was missing
#               while events.jsonl.1 exists, a copy could not be written to staging, or jq
#               failed: a prompt may be open.
# The rule is that of azure/kql/alert-human-needed.kql (events of docs/log-contract.md), plus
# login_failed_dialog: within the current container start (boot_id), the newest prompt
# (twofa_initiated, twofa_dialog) with no login_completed, shutdown_requested, ibc_exited or
# login_failed_dialog after it (IBKR rejected the login and IBC does not retry, so no approval
# follows).
# Why the events and not only the phase: an unanswered prompt times out after about three
# minutes, the phase reads `login` for a few seconds and then `2fa-pending` again with a new
# prompt, so a phase read at the wrong second misses an approval in progress. That repetition
# also keeps an open prompt in the newest generations, and its newest `ts` fresh.
# Rotation: the image moves events.jsonl to events.jsonl.1 under its own lock and the next line
# creates events.jsonl again (log.sh, log_event_persist). This reader takes no lock (holding it
# would block the writers), so it reads events.jsonl first: a rotation between the two reads
# then repeats lines instead of losing them. A repeat is the same line again, byte for byte: a
# line identical to one already taken is skipped, so an older copy can never close a newer
# prompt, and skipping a true duplicate loses nothing. Never by `seq`: the writer of an image
# built before the fix of 2026-12-06 (docs/changes.md) starts `seq` at 1 again when its counter
# file is empty or unreadable, and reuses one for every later line when the counter write fails
# (log.sh), and a VM can run such an image (pinned by digest), so neither a `seq` at or below
# the highest taken nor a `seq` and `ts` equal to a taken line's mark a repeat (reviews 4 and 5
# of brokersre-ib-gateway PR #72: each let a newer prompt go unseen). The current writer never
# repeats a `seq` within a boot, but this reader must not rely on it while older images run.
# events.jsonl missing beside an events.jsonl.1 is
# that moment of a rotation, not "no events". A prompt whose `ts` cannot be read counts as
# fresh. Lines that are not JSON objects (a partial last line) are skipped. jq reads the files
# as a stream but keeps every line it took: about 53 MB for two files at their 10 MiB cap
# (measured with jq 1.8.1, 0.8 s).
outstanding_prompt() {
  local boot verdict boot_status=0 current_status=0 rotated_status=0
  boot="$(read_gateway state/boot_id)" || boot_status=$?
  if [[ ${boot_status} -eq 3 ]]; then
    echo unknown
    return 0
  fi
  if [[ ${boot_status} -ne 0 ]]; then
    echo unreadable
    return 0
  fi
  if [[ ! "${boot}" =~ ^[0-9a-f]{16}$ ]]; then
    echo unknown
    return 0
  fi
  read_gateway events/events.jsonl >"${staging}/events.current" || current_status=$?
  if [[ ${current_status} -ne 0 && ${current_status} -ne 3 ]]; then
    echo unreadable
    return 0
  fi
  # events.jsonl.1 is absent until the first rotation (status 3).
  read_gateway events/events.jsonl.1 >"${staging}/events.rotated" || rotated_status=$?
  if [[ ${rotated_status} -ne 0 && ${rotated_status} -ne 3 ]]; then
    echo unreadable
    return 0
  fi
  if [[ ${current_status} -eq 3 ]]; then
    if [[ ${rotated_status} -eq 3 ]]; then echo unknown; else echo unreadable; fi
    return 0
  fi
  if ! verdict="$(jq --null-input --raw-input --raw-output --arg boot "${boot}" --argjson fresh "${prompt_fresh_s}" '
    reduce (inputs as $raw | ($raw | try fromjson catch null) | objects | select(.boot_id == $boot) | [$raw, .]) as [$raw, $line]
      ({seen: false, open: false, at: null, taken: {}};
        if .taken[$raw] then .
        else
          .taken[$raw] = true
          | .seen = true
          | if ($line.event | IN("login_completed", "login_failed_dialog", "shutdown_requested", "ibc_exited")) then .open = false
            elif ($line.event | IN("twofa_initiated", "twofa_dialog")) then .open = true | .at = $line.ts
            else . end
        end)
    | if .open then
        ((.at | tostring | sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch null) as $epoch
          | if $epoch == null or now - $epoch < $fresh then "yes" else "stale" end)
      elif .seen then "no"
      else "unknown" end' "${staging}/events.rotated" "${staging}/events.current" 2>/dev/null)"; then
    echo unreadable
    return 0
  fi
  case "${verdict}" in
    yes | stale | no | unknown) echo "${verdict}" ;;
    *) echo unreadable ;;
  esac
}

# The way out of a prompt nobody will answer, for every refusal (exit 4): IBC asks again until
# someone approves (TWOFA_MAX_PROMPTS, off by default, caps it), so "run this again later" alone
# could wait forever. A stopped container stays stopped (restart: unless-stopped; a later apply
# without a gateway change leaves it out of docker compose up) until this script re-creates it
# for a gateway change, someone starts it, or the VM boots (ibgw-stack.service runs
# up --force-recreate). The command
# is one line without quotes, so it also works as an az vm run-command script.
say_way_out() {
  say "If nobody will approve it, stop the gateway container, then run this again:"
  say "  /usr/local/sbin/ibgw-compose.sh stop ib-gateway"
}

# refuse_unreadable <what could not be read> <why, a phrase>: the refusal (exit 4) for a gateway
# container that is not known to be stopped and did not answer: an exec that hangs may be one
# stuck behind a busy gateway mid-login, and a paused container may hold a prompt.
refuse_unreadable() {
  rm -rf "${staging}"
  say "NOT applied. The gateway container is not known to be stopped, and"
  say "$1 could not be read: $2."
  say "A second-factor approval may be in progress. Nothing was changed. Run this again."
  say_way_out
  exit 4
}

rm -rf "${staging}"
mkdir -p "${staging}/pack"

# 1. The userData document.
if ! curl --silent --show-error --fail --retry 5 --retry-delay 2 --max-time 20 \
  --header 'Metadata: true' "${userdata_url}" --output "${staging}/userdata.b64"; then
  say "the instance metadata service did not return the VM's userData; nothing was changed"
  exit 5
fi
if ! base64 --decode "${staging}/userdata.b64" >"${staging}/userdata.json" 2>/dev/null \
  || ! jq --exit-status 'type == "object"' "${staging}/userdata.json" >/dev/null 2>&1; then
  say "the VM's userData is not a JSON object; nothing was changed"
  exit 2
fi
# One line per problem; the patterns keep every value safe to write into the files below
# (no quote, no line break) and refuse what the stack would refuse later.
problems="$(jq --raw-output --arg keys "${required_keys}" '
  # The same rule and the same pattern as account_like in azure/vector/entrypoint.sh: a label
  # the redaction would rewrite is refused (the shape of an account id: an optional D, then
  # U, F or I, up to two further letters, 5 to 9 digits; azure/vector/redact.vrl explains it).
  def good_label: type == "string" and test("^[A-Za-z0-9._-]{1,64}$")
    and (test("((^|[^A-Za-z0-9])[Dd]?[UuFfIi][A-Za-z]{0,2}|[a-z]D?[UFI][A-Z]{0,2})[0-9]{5,9}([^A-Za-z0-9]|$)") | not);
  # The shape in words for the two refusals; the value itself is never printed.
  def account_shape: "the shape of an IBKR account id (an optional D, then U, F or I, up to two more letters, then 5 to 9 digits, in any case on its own or next to a dot, underscore or hyphen, or in capitals right after a lower-case letter)";
  . as $d
  | (($keys | split(" ")) - ($d | keys) | map("\(.) is missing")[]),
    (if ($d.schemaVersion == 1) then empty else "schemaVersion must be 1" end),
    (if ($d.gatewayImage | type == "string" and test("^[a-z0-9./_-]+@sha256:[0-9a-f]{64}$")) then empty else "gatewayImage must be pinned by digest (name@sha256:<64 hex>)" end),
    (if ($d.vectorImage | type == "string" and test("^[a-z0-9./_-]+(:[A-Za-z0-9._-]+)?@sha256:[0-9a-f]{64}$")) then empty else "vectorImage must be pinned by digest (name:tag@sha256:<64 hex>)" end),
    (if ($d.packRepository | type == "string" and test("^https://[A-Za-z0-9./_-]+$")) then empty else "packRepository must be an https URL" end),
    (if ($d.packCommit | type == "string" and test("^[0-9a-f]{40}$")) then empty else "packCommit must be a full 40-character commit id" end),
    (if ($d.instanceLabel | good_label) then empty else "instanceLabel must be 1 to 64 letters, digits, dots, underscores or hyphens without \(account_shape) (change instanceLabel and redeploy vm.bicep)" end),
    (if ($d.hostLabel | good_label) then empty else "hostLabel must be 1 to 64 letters, digits, dots, underscores or hyphens without \(account_shape); vm.bicep sets it to <namePrefix>-vm, which cannot change on an existing VM: deploy a new VM with another namePrefix" end),
    (if ($d.shipRawLogs | type == "boolean") then empty else "shipRawLogs must be true or false" end),
    (if ($d.tradingMode | IN("paper", "live")) then empty else "tradingMode must be paper or live" end),
    (if ($d.readOnlyApi | IN("yes", "no")) then empty else "readOnlyApi must be yes or no" end),
    (if ($d.timeZone | type == "string" and test("^[A-Za-z0-9_+/-]{1,64}$")) then empty else "timeZone must be an IANA time zone name" end),
    (if ($d.autoRestartTime | type == "string" and test("^[0-9]{1,2}:[0-9]{2}( (AM|PM))?$")) then empty else "autoRestartTime must look like 11:45 PM or 23:45" end),
    (if ($d.dcrLogsEndpoint | type == "string" and test("^https://[A-Za-z0-9.-]+$")) then empty else "dcrLogsEndpoint must be the https logs ingestion endpoint" end),
    (if ($d.dcrImmutableId | type == "string" and test("^dcr-[0-9a-f]{32}$")) then empty else "dcrImmutableId must be dcr- and 32 hex characters" end),
    (if ($d.keyVaultName | type == "string" and test("^[A-Za-z0-9-]{3,24}$")) then empty else "keyVaultName must be a Key Vault name" end)
' "${staging}/userdata.json")"
if [[ -n "${problems}" ]]; then
  say "the VM's userData is not valid; nothing was changed:"
  printf '  %s\n' "${problems}"
  exit 2
fi

# 2. Render into the staging directory.
jq --arg keys "${required_keys}" '. as $d | reduce ($keys | split(" "))[] as $k ({}; .[$k] = $d[$k])' \
  "${staging}/userdata.json" >"${staging}/config.json"
jq --raw-output '
  "# Rendered by apply-config.sh from the VM userData (azure/bicep/vm.bicep). No secret here.",
  "TRADING_MODE=\(.tradingMode)",
  "READ_ONLY_API=\(.readOnlyApi)",
  "TIME_ZONE=\(.timeZone)",
  "AUTO_RESTART_TIME=\(.autoRestartTime)",
  "IBGW_INSTANCE=\(.instanceLabel)",
  "HOST_LABEL=\(.hostLabel)",
  "DCR_LOGS_ENDPOINT=\(.dcrLogsEndpoint)",
  "DCR_IMMUTABLE_ID=\(.dcrImmutableId)",
  "IBGW_REDACT_USERNAME_FILE=\(if .shipRawLogs then "/run/secrets/ib-username" else "" end)",
  "SHIP_RAW_LOGS=no"
' "${staging}/config.json" >"${staging}/.env"
# pull_policy missing: the reference compose never pulls the gateway image (it names a tag
# built on the host, ADR 0018); this VM pulls the digest its userData names, from the
# operator's own registry.
jq --raw-output '
  "# Rendered by apply-config.sh from the VM userData; merged over the reference compose and",
  "# the Azure override of the pinned checkout (ibgw-compose.sh).",
  "services:",
  "  ib-gateway:",
  "    image: \"\(.gatewayImage)\"",
  "    pull_policy: missing",
  "  vector:",
  "    image: \"\(.vectorImage)\"",
  "secrets:",
  "  ib-username:",
  "    file: /run/ibgateway-secrets/ib-username",
  "  ib-password:",
  "    file: /run/ibgateway-secrets/ib-password"
' "${staging}/config.json" >"${staging}/docker-compose.vm.yml"

repository="$(jq --raw-output .packRepository "${staging}/config.json")"
commit="$(jq --raw-output .packCommit "${staging}/config.json")"
git -C "${root}/pack" init --quiet
if ! git -C "${root}/pack" cat-file -e "${commit}^{commit}" 2>/dev/null \
  && ! git -C "${root}/pack" fetch --quiet --depth 1 "${repository}" "${commit}"; then
  say "commit ${commit} could not be fetched from ${repository}; nothing was changed"
  exit 5
fi
# The files of that commit that the stack and this host use, without touching the checkout.
git -C "${root}/pack" archive "${commit}" compose azure/vector azure/vm | tar --extract --directory "${staging}/pack"
current_commit="$(git -C "${root}/pack" rev-parse HEAD 2>/dev/null || true)"

# install_staged: put the staged configuration in place and switch the checkout.
install_staged() {
  install -m 0644 "${staging}/config.json" "${root}/config.json"
  install -m 0644 "${staging}/.env" "${root}/.env"
  install -m 0644 "${staging}/docker-compose.vm.yml" "${root}/docker-compose.vm.yml"
  git -C "${root}/pack" checkout --quiet --detach "${commit}"
  # The scripts and units of the commit that is now checked out (this script included).
  "${root}/pack/azure/vm/install.sh" files
  rm -rf "${staging}"
}

if [[ "${initial}" == yes ]]; then
  install_staged
  say "configuration rendered and commit ${commit} checked out; ibgw-stack.service starts the stack"
  exit 0
fi

# 3. What would change?
if [[ "${current_commit}" == "${commit}" ]] \
  && cmp --silent "${staging}/.env" "${root}/.env" \
  && cmp --silent "${staging}/docker-compose.vm.yml" "${root}/docker-compose.vm.yml" \
  && cmp --silent "${staging}/config.json" "${root}/config.json"; then
  rm -rf "${staging}"
  say "nothing to apply: the VM already runs its userData"
  exit 0
fi

gateway_restarts=no
gateway_container="$(docker ps --all --quiet --filter label=com.docker.compose.project=ibgw \
  --filter label=com.docker.compose.service=ib-gateway)"
if [[ -n "${gateway_container}" ]]; then
  # The hash docker compose itself uses to decide whether a service must be re-created.
  running_hash="$(compose_at "${root}" config --hash ib-gateway)"
  staged_hash="$(compose_at "${staging}" config --hash ib-gateway)"
  if [[ "${running_hash}" != "${staged_hash}" ]]; then gateway_restarts=yes; fi
fi

if [[ "${gateway_restarts}" == yes ]]; then
  if [[ "${restart_gateway}" != yes ]]; then
    rm -rf "${staging}"
    say "NOT applied. This change re-creates the gateway container: IB Gateway restarts and"
    say "needs a new IBKR login with second-factor approval. Nothing was changed."
    say "When a human is ready to approve, run: /usr/local/sbin/apply-config.sh --restart-gateway"
    exit 3
  fi
  # Pull before the checks, every image of the new configuration that the VM does not have yet
  # (--policy missing; a present digest is skipped without asking the registry): docker compose
  # up then pulls nothing and only re-creates, seconds after the checks. A pull after them would
  # leave the old gateway running for minutes in which a prompt could start.
  if ! pull_output="$(compose_at "${staging}" pull --quiet --policy missing 2>&1)"; then
    printf '%s\n' "${pull_output}" | tail -n 5
    rm -rf "${staging}"
    say "the images of the userData could not be pulled (see the lines above); nothing was"
    say "changed"
    exit 5
  fi
  gateway_readable=yes
  phase_status=0
  phase="$(read_gateway state/phase)" || phase_status=$?
  if [[ ${phase_status} -ne 0 ]]; then
    if gateway_active; then
      # state/phase has existed since the image's first version: missing, it is unknown.
      if [[ ${phase_status} -eq 3 ]]; then
        refuse_unreadable "its phase" "the file state/phase is missing"
      fi
      refuse_unreadable "its phase" "the read failed or took longer than ${read_timeout_s} s"
    fi
    phase=""
    gateway_readable=no
    say "the gateway container is not running (stopped, or never started): no second-factor"
    say "prompt can be open"
  fi
  if [[ "${phase}" == 2fa-pending ]]; then
    rm -rf "${staging}"
    say "NOT applied. The gateway's phase is 2fa-pending: a second-factor approval is in"
    say "progress. Nothing was changed; run this again after the login completed."
    say_way_out
    exit 4
  fi
  if [[ "${gateway_readable}" == yes ]]; then
    prompt="$(outstanding_prompt)"
    events_failure="a read failed or took longer than ${read_timeout_s} s, met the image rotating"
    events_failure+=" the file, or jq failed on them"
    case "${prompt}" in
      yes)
        rm -rf "${staging}"
        say "NOT applied. A second-factor prompt is outstanding: the gateway's events show a prompt"
        say "of the last $((prompt_fresh_s / 60)) minutes with no completed login after it (between two"
        say "prompts the phase is not 2fa-pending). Nothing was changed; run this again after the"
        say "login completed, or once no prompt has been shown for $((prompt_fresh_s / 60)) minutes."
        say_way_out
        exit 4
        ;;
      unreadable) refuse_unreadable "its events" "${events_failure}" ;;
      stale)
        say "the newest second-factor prompt is older than $((prompt_fresh_s / 60)) minutes and nothing"
        say "followed it: nobody can still approve it"
        ;;
      no) ;;
      unknown)
        say "the gateway's events could not tell whether a second-factor prompt is open:"
        say "the phase alone decided (it is not 2fa-pending)"
        ;;
      *) refuse_unreadable "its events" "${events_failure}" ;;
    esac
  fi
fi

# 4. Apply.
# docker compose up includes the gateway only for a gateway change that passed the checks above.
# Otherwise it brings up every other service (--no-deps: nothing in the azure profile depends on
# the gateway), because up would start a stopped gateway container (the way out of a prompt
# nobody approves, say_way_out) and create a missing one, and either starts a new login with a
# second-factor prompt (review 4 of brokersre-ib-gateway PR #72). The services come from the
# staged configuration, before anything is installed, so a failure changes nothing. An empty
# list must never reach up: `up --no-deps` without services brings up every service, the
# gateway included.
up_args=(up --detach --remove-orphans)
if [[ "${gateway_restarts}" != yes ]]; then
  if ! services="$(compose_at "${staging}" config --services)"; then
    rm -rf "${staging}"
    say "docker compose could not list the services of the new configuration; nothing was changed"
    exit 1
  fi
  other_services=()
  while IFS= read -r service; do
    if [[ -n "${service}" && "${service}" != ib-gateway ]]; then other_services+=("${service}"); fi
  done <<<"${services}"
  if [[ ${#other_services[@]} -eq 0 ]]; then
    rm -rf "${staging}"
    say "the new configuration has no service besides the gateway; nothing was changed"
    exit 1
  fi
  up_args+=(--no-deps "${other_services[@]}")
fi
install_staged
compose_at "${root}" "${up_args[@]}" 2>&1 | tail -n 20 || {
  say "docker compose up failed; the configuration files are in place, see the lines above"
  exit 1
}
if [[ "${gateway_restarts}" == yes ]]; then
  say "applied. The gateway container was re-created: approve the new IBKR login (second factor)."
elif gateway_active; then
  say "applied. The gateway container was not touched."
else
  say "applied. The gateway container was not touched: it is not running (stopped, or never"
  say "created) and was not started."
  if [[ "${restart_gateway}" == yes ]]; then
    say "--restart-gateway does not start it: this change does not re-create the gateway."
  fi
  say "When a human is ready to approve the new IBKR login (second factor), start it with:"
  say "  /usr/local/sbin/ibgw-compose.sh up --detach ib-gateway"
  say "It also starts when the VM boots."
fi
