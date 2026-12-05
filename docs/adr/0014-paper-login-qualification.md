# ADR 0014 — A paper-login qualification that is not a test: one attended login, behind a reviewer

- **Status:** Accepted (2026-11-12)

## Context

Invariant 9 says "tests never log in", and the IBC smoke test runs with `--network none`. That
kept credentials out of CI, and it also meant no release of this image had ever logged in
(`docs/limitations.md` L04). The first operator-run login (2026-11-12, `docs/changes.md`)
found a login that could not complete in the documented configuration and two wrong
classifier patterns. All three were invisible to the offline tests, because the Gateway only
shows that behaviour after it has connected to IBKR.

Other images that gate releases on a login store the credentials for ordinary CI. That exposes
them to every workflow change, and a job that retries can lock the account.

## Decision

1. **Invariant 9 keeps its meaning for CI**: nothing triggered by a push or a pull request
   contacts IBKR's login servers, and no test does.
2. **Qualification is a separate act**, `scripts/qualify-paper.sh`: one login to a PAPER account
   with the read-only API, in the hardened reference configuration, followed by checks (phase,
   health check, API handshake, relay, a complete and gap-free event sequence, no unhandled
   window, graceful stop) and a result document, `brokersre.qualification.v1`.
3. **One attempt, attended**: the container has no restart policy, a second-factor timeout ends
   IBC, and the script starts nothing twice. It never answers, types or bypasses a second
   factor; when IBKR asks for one, a person approves it.
4. **In GitHub it runs only by hand** (`qualify-paper.yml`, `workflow_dispatch`), only from
   `main`, only for an image given by digest, in the environment `paper-qualification`:
   required reviewer, deployments from `main` only, credentials as environment secrets. A pull
   request, including one from a fork, cannot reach them. A concurrency group allows one run at
   a time, because IBKR allows one session per username.
5. **The API check is the protocol handshake only** (`api-handshake.sh`): it proves the API
   answers without taking a client id or making a request, so qualification cannot place,
   change or cancel an order.
6. **A passed qualification can be attached to the image** as a signed attestation of type
   `…/attestations/qualified-paper/v1`. Moving `stable` only after such an attestation exists
   is a later step; it needs a record of passes first.

## Consequences

### Positive

- A Gateway or IBC change that breaks the login can be found before users find it, with a
  record anyone can verify.
- The credentials are used by one workflow that a reviewer approves each time; a wrong password
  costs one failed login, not a lockout.
- The same script runs on a workstation and in GitHub, so a result is reproducible.

### Negative

- It is manual: nobody is told when a new IBKR build has not been qualified yet.
- A GitHub-hosted runner logs in from a changing address; IBKR may ask for a second factor
  there even if it does not on a workstation, and then a person must be at the phone.
- The qualification covers a fresh login only. The daily restart, the weekly re-authentication
  and a competing session need longer observation.
- The result and the collected events are uploaded as a workflow artifact of a public
  repository. They hold no username, password or account id by contract; a defect in that
  contract would be public.

## Revisit trigger

Three consecutive passes exist (then gate `stable` on the attestation); or IBKR objects to
automated paper logins; or a second maintainer needs to run it (then move the credentials to a
store with its own audit trail).

## Amendment 2026-12-05: the verdict comes from the required checks; a failed run keeps its log

A real run on 2026-12-05 logged in and passed the login, health check, handshake and relay
checks; then IBC exited with status 0, 4 s after the login, and the container ended. The script
still said QUALIFIED, with five checks: every later check ran only while the container ran, and
the result was "pass unless a reason was set". The default cleanup deleted the log volume, so
why IBC exited is unknown (`docs/changes.md`, 2026-12-05).

1. **The verdict comes from the required checks.** The result is `pass` only when each required
   check (`login`, `healthcheck`, `api_handshake`, `relay`, `stays_up`, `event_sequence`,
   `unknown_windows`, `expected_events`, `graceful_stop`) was recorded as passed and no check
   failed. After a completed login, a required check that was never recorded is recorded as
   `fail` with a detail that starts `not run:`. A login that did not complete keeps its single
   `login` failure. Information checks (`resources`, `root_filesystem_writes`) never decide.
2. **`stays_up` is a new required check**: at the end of the settle wait after the login the
   container still runs, its phase still reads `logged-in`, and the copied events hold none of
   `ibc_exited`, `needs_human` and `api_unresponsive` (the liveness watchdog's event of the
   self-healing change, ADR 0019, not merged when this was written); the entrypoint can hold
   a container after IBC ended, so "it still runs" alone is no proof. For a container that
   stopped, the check gives the time from Docker's `.State.FinishedAt` minus the `ts` of
   `login_completed` (not when the script noticed), the exit code, `OOMKilled` when true, and
   the last event. A check inside a container that has stopped is recorded as such without a
   reason of its own, and the health-check loop ends at its first failed try on a stopped
   container.
3. **The event checks read the copy of `events.jsonl`** (`docker cp` reads an exited container
   too), with the image's own jq on the host, so a container that stopped is judged on the same
   evidence as one that runs.
4. **A failed run keeps its evidence.** Unless `--keep` (which keeps everything), a run that is
   not qualified removes the container and the settings volume (the Gateway's session token)
   and keeps the log volume `<name>-logs`, and prints how to read its raw IBC log and how to
   remove it. A qualified run removes everything. The raw logs on that volume (`ibc/ibc.log`,
   `jts/launcher.log`) can hold the username, the full account id (in a window title), the
   host name and a session id, so they are never part of the result: the operator keeps the
   volume private and never pastes them into an issue; the workflow uploads `result.json` and
   `events.jsonl` only, and on a GitHub-hosted runner the kept volume ends with the runner.
5. **Every run has a name of its own** (`ibgw-qualify-<epoch seconds>-<random>`, not the
   process id, which repeats on Git Bash) and refuses to start, before it sets its cleanup,
   when a container or volume of that name exists: an earlier run's kept evidence is never
   mounted, judged or removed. The offline container suite removes only the volume the
   script's own output names.

The schema `brokersre.qualification.v1` is unchanged; `stays_up` is the only new check name. The
safety rules of the decision above (one attempt, no restart policy, no answer to a second
factor, paper and the read-only API, no API request) are unchanged.
