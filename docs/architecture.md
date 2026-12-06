# Architecture

## Build pipeline

```mermaid
flowchart LR
  vj["versions.json\n(base digest, Gateway versions + SHA-256, IBC tag + SHA-256)"] --> env["scripts/bake-env.sh"]
  env --> bake["docker buildx bake (docker-bake.hcl)"]
  bake --> df["Dockerfile stage 1: fetch-installer.sh verifies SHA-256, installs Gateway, checks its build stamp (--check-stamp); downloads IBC from RocketEdge/ibc, verifies SHA-256"]
  df --> rt["Dockerfile stage 2: ubuntu:26.04@digest + tini, Xvfb, socat, x11vnc, Java libs; uid 1000; rootfs/"]
  vj --> plan["plan: channel list (publish-channels.sh), no tag in both channels (check-bake-tags.sh)"]
  gate["job private-package: placeholder FROM scratch pushed; ghcr.io must refuse an anonymous token (check-package-private.sh); checked again right before the push"] --> push
  rt --> push["multi-arch build, no cache, pushed BY DIGEST (no tag) to the NON-PUBLIC package: private or internal (ADR 0018, L40)"]
  push --> scan["Trivy v0.76.2 gate on linux/amd64 and linux/arm64 of that digest; each report checked for its platform"]
  scan --> sbom["one SBOM per platform, attested to that platform's manifest"]
  sbom --> sign["cosign sign + VEX attestation + build provenance on the index"]
  sign --> tags["scripts/promote-tags.sh: tags -> the scanned digest"]
  tags --> rel["git tag v<version>-<channel>, release with digests-<channel>.json, two SBOMs, VEX"]
  daily["rebuild.yml (daily): scan the published images"] -. "fixable CRITICAL/HIGH -> issue, rebuild request" .-> plan
  ibkr["IBKR version.json (hourly; installers hashed daily and at the first sight of a version)"] -. "detect-releases.yml -> PR" .-> vj
  ibc["RocketEdge/ibc releases (daily)"] -. "detect-ibc-release.yml -> PR" .-> vj
```

## Building the image yourself (and in CI)

`scripts/build-image.sh` and `scripts/build-image.ps1` build one platform of the image on any
host with Docker (ADR 0018). The decision, the download, the verification and the cache are
one bash script, `scripts/resolve-installer.sh`, run in a helper container; the wrappers only
pass arguments, run the build and the smoke test with the host's Docker, and print the
result. CI's `build-test` job and the sidecar's end-to-end job build with `build-image.sh` and
test the result as `brokersre-ib-gateway:stable`: no job started by a push or a pull request
pulls RocketEdge's image, which ghcr.io does not serve to anonymous users (ADR 0018). Only
`publish.yml`, the daily scan of `rebuild.yml` and `qualify-paper.yml` read the package, each
after a registry login with the workflow's token, which reaches the package only through its
"Manage Actions access" list: the package is not linked to this repository.

State on 2026-11-17: the former public package was deleted; the package was created again by
hand with a personal token (internal, not linked to this repository) and holds only a
placeholder without IBKR software; `publish.yml`, `rebuild.yml` and `detect-releases.yml` are
disabled until the owner has set its access. No RocketEdge image is published
([ADR 0018, amendment of 2026-11-17](adr/0018-private-image-public-build-recipe.md#amendment-2026-11-17-how-the-package-was-created-again)).

```mermaid
flowchart TB
  user["build-image.sh / build-image.ps1<br/>--channel --strict --installer --platform --tag --no-smoke --cache-dir --print-plan"]
  user --> helperimg["docker buildx build --load scripts/build-helper<br/>(docker:29.10.0-cli@digest + bash, curl, jq)"]
  helperimg --> resolve["resolve-installer.sh resolve (in the helper container)"]
  vj["versions.json: pin, build_datetime, SHA-256"] --> resolve
  vjson["IBKR channel version.json"] --> resolve
  resolve -->|"IBKR serves the pin"| pin["cache or download; SHA-256 must equal the pin<br/>qualified=yes"]
  resolve -->|"IBKR serves another version"| ff["--strict: exit 4<br/>else cache (same stamp, same origin) or download (HTTPS, redirects too);<br/>version.json equal before and after (one retry);<br/>installer stamp equals it; qualified=no"]
  resolve -->|"--installer FILE"| own["stamp in the installer names version, channel, arch;<br/>SHA-256 recorded; qualified only if both equal the pin"]
  resolve -->|"IBKR unreachable"| off["cached pin (its SHA-256), else newest cached version of the channel<br/>from the same origin (not with --strict), else exit 3"]
  pin & ff & own & off --> ctx["installer -> downloads/ of the build context (a file the user keeps there is never<br/>overwritten or removed); plan + build arguments -> the wrapper"]
  ctx --> build["docker buildx build --load<br/>Dockerfile: SHA-256 check, install, --check-stamp<br/>labels ibkr.version, ibkr.build_stamp, installer.sha256, installer.source, qualified"]
  build --> smoke["tests/container/run.sh --only ibc-smoke<br/>(.ps1: in the helper container via the Docker socket)"]
  smoke --> accept["resolve-installer.sh accept: installer -> cache/installers/&lt;version&gt;/&lt;arch&gt;/&lt;sha256&gt;/ with its source<br/>warning when not qualified; summary lines"]
  accept --> out["last lines: version, channel, qualified_by_project,<br/>installer_sha256, ibkr_build_stamp, image, image_id"]
```

## Runtime process tree

```mermaid
flowchart TB
  tini["tini (PID 1)"] --> ep["entrypoint.sh"]
  ep --> doctor["doctor.sh --startup: preflight; a failed check stops the start before any login"]
  ep --> budget["restart-budget.sh: RESTART_BUDGET quick failures in a row, or one more expired session within 24 h than the RESTART_BUDGET_RELOGINS re-logins allowed, before this start? Then no IBC: phase needs-human, container held (ADR 0019, 0020)"]
  ep --> latch["login-latch.sh: IBKR rejected these secret files before? Then no IBC: phase needs-human, container held"]
  ep --> render["render-config.sh: _FILE secrets -> /run/brokersre/config.ini (0600); jts.ini when absent, its TimeZone = TIME_ZONE on every start"]
  ep --> javaenv["java-env.sh: _JAVA_OPTIONS (writable user.home, heap)"]
  ep --> xvfb["Xvfb :1"]
  ep --> vnc["x11vnc -localhost -noremote, view-only unless VNC_VIEW_ONLY=no (only with VNC_SERVER_PASSWORD)"]
  vnc -- "-afteraccept / -gone" --> vnchook["vnc-hook.sh: vnc_client_connected, vnc_client_disconnected"]
  ep --> relay["relay supervisor: socat 0.0.0.0:4003|4004 -> 127.0.0.1:4001|4002, only while the phase is logged-in"]
  ep --> tail["tail-gateway-logs.sh -> /var/log/ibgateway/jts/ (resumes after a restart)"]
  ep --> sampler["sampler.sh -> /var/log/ibgateway/metrics/metrics.jsonl (cgroup v2, /proc)"]
  ep --> ibc["ibcstart.sh (IBC) -> IB Gateway JVM"]
  ep --> liveness["liveness.sh: logged-in and the API misses LIVENESS_FAILURES handshakes? stopping (only over logged-in), api_unresponsive (ADR 0019). Marker session-expired? stopping (over logged-in, login, restarting), session_expired_relogin (ADR 0020). Then end IBC's script, remove autorestart files, STOP / TERM / KILL the JVM"]
  liveness -. "SIGKILL first, so it cannot relaunch" .-> ibc
  ep -. "IBC ended unasked: exit 75 for the restart policy" .-> tini
  ibc -- "stdout" --> rot["rotating-append.sh -> /var/log/ibgateway/ibc/ibc.log (size-capped)"]
  rot --> classify["classify-ibc-log.sh -> events; /var/log/ibgateway/state/phase"]
  classify -. "session_expired: phase login, marker /run/brokersre/session-expired" .-> liveness
  relay -. "reads" .-> phase["state/phase"]
  classify --> phase
  ibc -- "127.0.0.1:7462" --> cmd["IBC command server (STOP, RESTART, RECONNECTDATA, RECONNECTACCOUNT)"]
  ep -. "SIGTERM: end IBC's script, ibc-cmd STOP, wait, TERM / KILL the JVM, last sample, then stop helpers" .-> cmd
  hc["HEALTHCHECK healthcheck.sh: process alive AND API port open"] -.-> ibc
```

## Events: one writer function, two destinations

Every component emits events through `log_event` (`log.sh`). Under a file lock it gives the
event the next sequence number of this container start and writes the identical line to stdout
and to `events/events.jsonl`.

```mermaid
flowchart LR
  ep["entrypoint"] --> le
  doctor["doctor"] --> le
  classify["classifier"] --> le
  relay["relay supervisor"] --> le
  sampler["sampler"] --> le
  vnchook["console hook"] --> le
  le[["log_event: flock, boot_id, seq"]] --> out["stdout (docker logs)"]
  le --> file["events/events.jsonl (size-capped, two exceptions: log contract)"]
  file --> reader["sidecar or shipper (read-only mount; docs/recipes)"]
```

## Contract with a sidecar

A sidecar shares the network namespace (`network_mode: "service:ib-gateway"`) and mounts
`/var/log/ibgateway` read-only. It reads `state/phase`, `events/events.jsonl` and
`metrics/metrics.jsonl`, and can connect to the Gateway on `127.0.0.1:4001|4002`. The raw logs
(`ibc/ibc.log`, `jts/*.log`) may contain the username and must not leave the host unredacted.
A sidecar never mounts the settings volume (which holds the auto-restart session token).
The IBC command server on `127.0.0.1:7462` is reachable from the shared namespace; a sidecar
that only observes never sends it anything. Specified in [log-contract.md](log-contract.md).
