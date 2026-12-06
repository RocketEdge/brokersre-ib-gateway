# ADR 0013 — Log contract v2: events on the volume, a `needs-human` phase and a relay that follows the login

- **Status:** Accepted (2026-11-12)

## Context

The first contact of this image with IBKR's login servers (2026-11-12, `docs/changes.md`)
showed three things the v1 contract (ADR 0006) could not express.

- **A sidecar could not see the events.** Events went to the container's stdout only. A
  companion container shares the log volume and the network namespace, not the Docker socket
  (the socket would give it control of the host), so it had the phase file and nothing else.
- **"Still logging in" and "nothing will happen until a person acts" were the same phase.** A
  login with rejected credentials stays at IBC's dialog forever; the phase stayed `login`. The
  read-only hang looked the same. An operator could not tell waiting from stuck.
- **The relay accepted clients the Gateway could not serve.** It listened from container start,
  so a strategy connecting during login or the daily restart was accepted and then dropped,
  which client code sees as a reset, not as "not ready yet".

Second-factor prompts were also unbounded: with `TWOFA_TIMEOUT_ACTION=restart` IBC asks again
after every timeout, for as long as the container runs.

## Decision

1. **Every event is written twice, as the identical line**: to stdout and to
   `events/events.jsonl` on the log volume. Each line gains `boot_id` (one container start) and
   `seq` (gap-free per boot, handed out under a file lock across all processes), so a reader
   can prove it lost nothing. The stdout line is never lost: without a writable volume the event
   is printed without `seq`. Schema: `schemas/log-event.v2.schema.json`; v1 readers that ignore
   unknown keys keep working.
2. **Phase `needs-human`**: set when only a person can go on. Today that is a rejected login
   (seen in a real log) and, when `TWOFA_MAX_PROMPTS` is set, a second factor left unanswered
   that many times. In the second case the classifier asks IBC to stop and the entrypoint keeps
   the container running and unhealthy, because exiting would hand the next login to the
   restart policy.
3. **`TWOFA_MAX_PROMPTS` is off by default.** Without a notifier, endless prompts are the only
   way a person arriving later can still approve one; with a notifier a cap avoids a night of
   prompts. The image cannot know which case applies, so the operator chooses.
4. **`unknown_window`** is raised for an opened window that neither the pattern table nor the
   list of titles IBC handles knows. The raw title is not put into the event (it is Gateway
   text and may carry a name); it stays in `ibc/ibc.log`.
5. **The relay follows the phase** (`RELAY_MODE=gated`, default): it listens only in phase
   `logged-in`. `RELAY_MODE=always` keeps the v1 behaviour.
6. **A resource sampler** writes `metrics/metrics.jsonl` from the container's own cgroup and
   `/proc`. It needs no Docker socket and no new package.
7. **Rotation everywhere**: the events and metrics files rotate by size like the other logs.

## Consequences

### Positive

- A sidecar needs only a read-only mount of the log volume to follow the gateway.
- "Stuck" is distinguishable from "busy": `needs-human`, `unknown_window` and the sampler's
  `login_stalled` each say why.
- A client that gets "connection refused" retries on its own; nothing is accepted and dropped.
- Still nothing in the image answers, bypasses or automates a second factor, and nothing
  restarts the Gateway: the cap only stops asking (invariant 6 unchanged).

### Negative

- Consumers that validate stdout against the v1 schema (`additionalProperties: false`) reject
  the two new keys and must move to the v2 schema.
- One `flock` process per event. Events are rare (tens per login), so the cost is negligible,
  but the event path now depends on the log volume's lock file being usable; when it is not, the
  event is printed without `seq`.
- A client that relied on the relay port being open as soon as the container starts now gets
  "connection refused" until the login completes.
- The second-factor and re-login patterns are taken from IBC's source code, not yet from a real
  log (`docs/limitations.md` L01): the prompt cap is correct only if IBC logs what its source
  says it logs.

## Revisit trigger

A real log shows different wording for the second-factor lines; or IBC gains a setting that
caps prompts itself; or a consumer needs a field that is neither in the event nor derivable
from the files on the volume.

## Amendment 2026-11-16: `unknown_window` waits for the window to stay open

Decision 4 raised the event the moment a window with an unknown title opened. The first
completed paper logins showed that a title cannot tell a window nobody handles from one
that IBC answers: every paper login opens a dialog titled `Warning`, which IBC accepts
and which is gone 0.3 seconds later. Putting `Warning` on the list of known titles would
have hidden every warning that nobody answers. The event is therefore raised when the
window is still open after `UNKNOWN_WINDOW_GRACE_S` seconds (default 10), and not at all
when IBC reports it closed before that. `0` restores the first behaviour. No key, event
or phase changed, so the contract version stays 2.

Rejected: listing `Warning` (hides the case the event exists for); treating IBC's
`Click button` line as the answer (IBC logs it for windows on the list too, and a click
is not a closed window); a background timer per window (events could then appear after
the classifier, and the Gateway, had ended).

The rules that make the wait correct (found by the independent review, 2026-11-16): the
wait ends without an event when IBC reports the window closed, when a new IBC announces
itself (the Gateway process was replaced inside one classifier run and wrote no "closed"
line), or when IBC's output ends; of several waiting windows with one title the newest
counts as the one that closed, so a window that stays open keeps its time; time is the
kernel's uptime, so a clock step changes nothing; and a due window is reported only once no
further line of IBC is waiting to be read, because after a pause of the process its
"closed" line may already be in the pipe. Lines are read first for at most one second,
counted from the first postponement, so that a stream of lines cannot hide a window. A frame whose title ends with an ellipsis is a
start-up step; a dialog with such a title is not.

## Amendment 2026-12-06: `seq` has gaps, and a gap is not the only sign of a lost event

Decision 1 called `seq` gap-free, so that a reader could prove it lost nothing. The writer
never kept that promise when the volume misbehaves, and the change of 2026-12-06
(`docs/changes.md`) states what it keeps instead:

- an event whose append fails (or is cut short) is printed on stdout without `seq`, and
  while the counter file can be written its `seq` is not given again, which leaves a gap;
- while the counter file cannot be written, the next event takes that `seq`, so a lost
  event leaves no gap;
- a `seq` is not given twice in one boot unless the counter is behind the file (its writes
  failed since the newest `seq` it holds, or it was lost, emptied or damaged) and none of the
  last 8 lines of `events.jsonl` (else `events.jsonl.1`) is a complete line of the boot;
- with `LOG_KEEP=0` the events file is deleted only once the counter is written, so it is not
  size-capped while the counter cannot be written;
- a rotation stops at the first generation it cannot move (or, the oldest, remove) rather than
  overwrite one, and moves nothing into a directory at a generation path; it then costs at most
  the oldest generation, once, as a completed rotation would, and the events file grows past
  `LOG_MAX_BYTES`.

A reader therefore treats a gap as a sign of loss, never its absence as proof of none, and
never deduplicates by `seq` (images before the change could repeat one: brokersre-ib-gateway
PR #72 compares whole lines).
