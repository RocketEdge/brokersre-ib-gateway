"""Alert rules: turn the gateway and probe snapshots into one verdict per alert class.

Each verdict is three-valued. ``ACTIVE``: the condition holds. ``INACTIVE``: it provably
does not. ``UNKNOWN``: it cannot be decided right now (the input is not measured, the
condition has not lasted long enough yet, or a reset window makes it meaningless). An
``UNKNOWN`` verdict changes nothing: it neither raises an alert nor resolves one. That is
"absence is never healthy" applied to alerting, and it is also what stops a restart of the
sidecar from sending a false "resolved".

Who decides what:

* Conditions the gateway reports as an event pair (a stalled login, low disk space, memory
  pressure) are the gateway's call alone. The rule is "the pair is open"; the sidecar keeps
  no threshold and no timer for them, so the two can never disagree and nothing "resolves"
  because a timer ran out.
* Durations the sidecar does measure (API unhealthy, silence) run on the monotonic clock.

The ``detail`` of a verdict is built from numbers and fixed words only.
"""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timedelta
from enum import Enum

from brokersre_sidecar.model.events import GatewayEvent
from brokersre_sidecar.model.health import ProbeSnapshot
from brokersre_sidecar.model.state import GatewaySnapshot
from brokersre_sidecar.vocab import UNKNOWN_PHASE, AlertClass, Phase, ProbeStatus

_UNHEALTHY = frozenset({ProbeStatus.DOWN, ProbeStatus.DEGRADED, ProbeStatus.CLIENT_ID_IN_USE})
_NOT_RUNNING = frozenset({Phase.STOPPING, Phase.STOPPED, Phase.EXITED})
# Phases the gateway passes through between two second-factor prompts.
_BETWEEN_PROMPTS = frozenset({Phase.LOGIN, Phase.RESTARTING, Phase.STARTING})
_TWOFA_EVENTS = ("twofa_initiated", "twofa_dialog", "twofa_timeout")
# Phases in which another alert takes over from a pending second factor or a stalled login:
# the gateway did not recover, it moved on to something a different alert describes. For
# `stopping` and `stopped` that is the stop alert unless the image's watchdog is ending the
# Gateway (`_successor`).
_SUCCESSORS: dict[str, AlertClass] = {
    Phase.NEEDS_HUMAN: AlertClass.NEEDS_HUMAN,
    Phase.EXITED: AlertClass.GATEWAY_EXITED,
    Phase.STOPPING: AlertClass.GATEWAY_STOPPED,
    Phase.STOPPED: AlertClass.GATEWAY_STOPPED,
}
_STOP_PHASES = frozenset({Phase.STOPPING, Phase.STOPPED})
_WATCHDOG_DETAIL = (
    "the image's liveness watchdog ended a Gateway whose API stopped answering; "
    "the container exits 75 and the restart policy logs in again"
)
_RELOGIN_DETAIL = (
    "IBKR expired the Gateway's session and the image's liveness watchdog ended the Gateway; "
    "the container exits 75 and the restart policy logs in again with full authentication "
    "(a live account is asked for its second factor)"
)
# The events by which the image's liveness watchdog announces that it is ending this boot's
# Gateway, with the detail each gives gateway_exited: a hung API (H3, ADR 0019) and a session
# IBKR expired (H4, ADR 0020).
_WATCHDOG_TRIPS: dict[str, str] = {
    "api_unresponsive": _WATCHDOG_DETAIL,
    "session_expired_relogin": _RELOGIN_DETAIL,
}
# The same hand-over told by the event that ended the gateway's attempt (PairState.ended_with):
# the phase file and the event feed are read separately, so the event can be seen first.
_ENDING_SUCCESSORS: dict[str, AlertClass] = {
    "shutdown_requested": AlertClass.GATEWAY_STOPPED,
    "ibc_exited": AlertClass.GATEWAY_EXITED,
    "needs_human": AlertClass.NEEDS_HUMAN,
    "login_failed_dialog": AlertClass.NEEDS_HUMAN,
    "login_rejected_latched": AlertClass.NEEDS_HUMAN,
}


class Condition(Enum):
    """Verdict of one rule (see the module docstring)."""

    ACTIVE = "active"
    INACTIVE = "inactive"
    UNKNOWN = "unknown"


@dataclass(frozen=True, slots=True)
class Evaluation:
    """Verdict plus a short factual detail for the notification.

    Attributes:
        state: The verdict.
        detail: Numbers and fixed words describing an ``ACTIVE`` verdict; empty otherwise.
        superseded_by: For an ``INACTIVE`` verdict that is a hand-over rather than a
            recovery: the alert class that describes the gateway now.
    """

    state: Condition
    detail: str = ""
    superseded_by: AlertClass | None = None


@dataclass(frozen=True, slots=True)
class RuleConfig:
    """Thresholds of the rules the sidecar itself measures.

    Attributes:
        api_unhealthy_after_s: The API must be unhealthy this long before it alerts.
        storm_boots: Gateway starts within 30 minutes that make a restart storm.
        event_hold_s: A point event (failed login, unknown dialog, OOM kill) keeps its
            condition active this long.
        clock_skew_max_s: Tolerated clock difference in seconds (half the round-trip time
            of the measuring probe is added to it).
        clock_skew_samples: Consecutive probes that must show the skew before it alerts.
        silent_after_s: Seconds without an observed feed line that count as silence.
        volume_missing_after_s: Seconds without a readable, known phase before the
            sidecar says that it cannot see the gateway.
    """

    api_unhealthy_after_s: float = 300.0
    storm_boots: int = 3
    event_hold_s: float = 900.0
    clock_skew_max_s: float = 1.0
    clock_skew_samples: int = 2
    silent_after_s: float = 300.0
    volume_missing_after_s: float = 300.0


_ACTIVE = Condition.ACTIVE
_INACTIVE = Evaluation(Condition.INACTIVE)
_UNKNOWN = Evaluation(Condition.UNKNOWN)


def _budget_cause(event: GatewayEvent) -> str:
    """Name a start that the gateway's restart budget held (ADR 0019), from its event.

    Args:
        event: The ``needs_human`` event whose ``data.reason`` is ``restart_budget_exhausted``.
            Its ``quick_failures`` and ``budget`` are ASCII digits when present (the parser
            keeps nothing else), so the text stays numbers and fixed words.

    Returns:
        The cause for the ``needs_human`` detail: the two counts when the event carries both,
        that no login is attempted, and the way out (fix the cause, then a requested stop,
        which gives the next start a fresh budget).
    """
    failures = event.data.get("quick_failures")
    budget = event.data.get("budget")
    counts = (
        f" ({failures} quick failures, budget {budget})"
        if failures is not None and budget is not None
        else ""
    )
    return (
        f"the restart budget is exhausted{counts}, so this start does not log in; "
        "fix the cause, then a docker restart releases it with a fresh budget"
    )


def _relogin_cause(event: GatewayEvent) -> str:
    """Name a start that the gateway's cap on re-logins after an expired session held (ADR 0020).

    Args:
        event: The ``needs_human`` event whose ``data.reason`` is ``relogin_budget_exhausted``.
            Its ``relogins`` (the session_expired ends the gateway counted within 24 h) and
            ``budget`` (the re-logins ``RESTART_BUDGET_RELOGINS`` allows) are ASCII digits when
            present (the parser keeps nothing else), so the text stays numbers and fixed words.

    Returns:
        The cause for the ``needs_human`` detail: that IBKR expired the session again after the
        image's re-login (the gateway holds only after more expiries than re-logins allowed,
        so at least one re-login came before; the two counts when the event carries both),
        that no login is attempted, what to look at (each of those starts lived long, so the
        restart budget's crash-loop advice would mislead; the watchdog ended each of those
        Gateways, so their dialogs are gone and the screenshot taken at the expiry is what is
        left), and the way out (a requested stop).
    """
    relogins = event.data.get("relogins")
    budget = event.data.get("budget")
    counts = (
        f" ({relogins} expiries within 24 h, {budget} re-logins allowed)"
        if relogins is not None and budget is not None
        else ""
    )
    return (
        f"IBKR expired the session again after the image's re-login{counts}, "
        "so this start does not log in; "
        "look at the session_expired events and, with SCREENSHOTS=yes, the screenshot taken "
        "when the session expired (the watchdog has ended that Gateway), "
        "then a docker restart releases it with a fresh budget"
    )


def _of_this_boot(gateway: GatewaySnapshot, name: str) -> GatewayEvent | None:
    """Return the newest event ``name`` when it belongs to the gateway's current boot.

    An event without a boot id counts as this boot's, as in the second-factor rule.

    Args:
        gateway: The snapshot whose ``last_events`` and ``boot_id`` are read.
        name: The event name.
    """
    event = gateway.last_events.get(name)
    if event is None or (event.boot_id is not None and event.boot_id != gateway.boot_id):
        return None
    return event


def _order(event: GatewayEvent) -> tuple[datetime, int]:
    """Sort key of an event within one boot: its time, then its sequence number."""
    return (event.ts, event.seq if event.seq is not None else -1)


def _watchdog_trip(gateway: GatewaySnapshot) -> GatewayEvent | None:
    """Return the event by which the image's watchdog is ending this boot's Gateway, if any.

    The watchdog always ends the container when it trips: it writes the phase ``stopping``
    (for up to about 95 s), then emits ``api_unresponsive`` (a logged-in Gateway whose API
    stopped answering, ADR 0019) or ``session_expired_relogin`` (a Gateway whose session IBKR
    expired, from ``logged-in``, ``login`` or ``restarting``, ADR 0020); the phase then
    becomes ``exited`` and the container exits 75. So the newest of those events of the
    current boot means this boot is being ended without a request, unless a
    ``shutdown_requested`` came after it (a person stopped the container during the trip: that
    is a requested stop). A trip of an earlier boot says nothing about this one. Only the
    newest trip counts: a stop requested after an older one does not cancel a newer one.

    Args:
        gateway: The snapshot to judge.

    Returns:
        The trip event (its ``event`` names which kind), or None when none is in progress.
    """
    trips = [
        event
        for event in (_of_this_boot(gateway, name) for name in _WATCHDOG_TRIPS)
        if event is not None
    ]
    if not trips:
        return None
    trip = max(trips, key=_order)
    stop = _of_this_boot(gateway, "shutdown_requested")
    return trip if stop is None or _order(stop) < _order(trip) else None


def _successor(gateway: GatewaySnapshot) -> AlertClass | None:
    """Return the alert that takes over in the current phase, or None when none does.

    ``_SUCCESSORS`` by phase, except that ``stopping`` and ``stopped`` hand over to
    ``gateway_exited`` while the watchdog is ending the Gateway (``_watchdog_trip``):
    that stop was not requested, and ``gateway_stopped`` is not active then.

    Args:
        gateway: The snapshot whose phase is read.
    """
    successor = _SUCCESSORS.get(gateway.phase) if gateway.phase is not None else None
    if successor is AlertClass.GATEWAY_STOPPED and _watchdog_trip(gateway) is not None:
        return AlertClass.GATEWAY_EXITED
    return successor


def skew_exceeds(skew_s: float, limit_s: float) -> bool:
    """Report whether a measured clock skew is PROVABLY beyond ``limit_s``.

    IBKR answers the time request in whole seconds. The measured value (IBKR time minus the
    local time at the middle of the round trip) therefore understates the true difference
    by up to one second if IBKR truncates, or misstates it by half a second either way if
    it rounds. The alert fires only when every reading consistent with both behaviours is
    beyond the limit; a perfectly synchronised clock (which reads between -1 and +0.5)
    never alerts.

    Args:
        skew_s: IBKR time minus local time, in seconds.
        limit_s: Tolerated absolute difference.
    """
    return skew_s - 0.5 > limit_s or skew_s + 1.0 < -limit_s


class RuleEngine:
    """Evaluates every condition class.

    Holds two pieces of memory: since when (monotonic) the API has been continuously
    unhealthy (moving between ``down`` and ``degraded`` must not restart that clock),
    and how many consecutive probes showed a clock skew. Single-threaded.
    """

    def __init__(self, config: RuleConfig) -> None:
        """Create the engine with its thresholds."""
        self._config = config
        self._unhealthy_since: float | None = None
        self._skew_sample_at: datetime | None = None
        self._skew_streak = 0

    def evaluate(
        self,
        gateway: GatewaySnapshot,
        probe: ProbeSnapshot,
        *,
        now: datetime,
        mono: float,
    ) -> dict[AlertClass, Evaluation]:
        """Return a verdict for every condition class.

        Args:
            gateway: What the feeds and the phase file say.
            probe: What the API probe says.
            now: Current time (UTC), for the age of point events.
            mono: Current monotonic reading, for durations.

        Returns:
            One ``Evaluation`` per class except ``HEARTBEAT`` (which is not a condition).
        """
        phase = gateway.phase
        known = phase is not None and phase != UNKNOWN_PHASE
        return {
            AlertClass.TWOFA_PENDING: self._twofa_pending(gateway, known),
            AlertClass.NEEDS_HUMAN: self._needs_human(gateway, known),
            AlertClass.LOGIN_FAILED: self._login_failed(gateway, now),
            AlertClass.EXISTING_SESSION: self._existing_session(gateway, known, now),
            AlertClass.LOGIN_STALLED: self._login_stalled(gateway, known),
            AlertClass.UNKNOWN_WINDOW: self._unknown_window(gateway, now),
            AlertClass.GATEWAY_EXITED: self._gateway_exited(gateway, known, now),
            AlertClass.GATEWAY_STOPPED: self._gateway_stopped(gateway, known),
            AlertClass.API_UNHEALTHY: self._api_unhealthy(probe, now, mono),
            AlertClass.RESTART_STORM: self._restart_storm(gateway),
            AlertClass.RESOURCE_ALERT: self._resource_alert(gateway, now),
            AlertClass.DISK_LOW: self._pair(
                gateway, "disk_low", "the gateway reports low disk space"
            ),
            AlertClass.CLOCK_SKEW: self._clock_skew(probe),
            AlertClass.GATEWAY_SILENT: self._silent(gateway),
            AlertClass.VOLUME_MISSING: self._volume_missing(gateway),
        }

    @staticmethod
    def _twofa_pending(gateway: GatewaySnapshot, known: bool) -> Evaluation:
        """Active from the first second-factor prompt until a login completes.

        With the gateway's defaults an unanswered prompt times out after 180 s, the
        gateway logs in again and prompts again, for hours: the phase flips
        ``2fa-pending`` -> ``login`` -> ``2fa-pending``. For a person nothing changed
        in between, so the condition holds across the flip: while the phase is
        ``login``, ``restarting`` or ``starting`` and this boot has prompted for a
        second factor since the last completed login. Only ``logged-in`` resolves it.
        When the gateway gives up (``needs-human``) or goes away (``exited``,
        ``stopped``), the verdict is a hand-over to that alert, not a recovery.
        """
        if not known:
            return _UNKNOWN
        phase = gateway.phase
        if phase == Phase.TWOFA_PENDING:
            return Evaluation(_ACTIVE, "gateway phase is 2fa-pending")
        successor = _successor(gateway)
        if successor is not None:
            return Evaluation(Condition.INACTIVE, superseded_by=successor)
        if phase not in _BETWEEN_PROMPTS:
            return _INACTIVE
        prompts = [
            event.ts
            for name in _TWOFA_EVENTS
            if (event := gateway.last_events.get(name)) is not None
            and (event.boot_id is None or event.boot_id == gateway.boot_id)
        ]
        if not prompts:
            return _INACTIVE
        if gateway.last_login is not None and gateway.last_login >= max(prompts):
            return _INACTIVE
        return Evaluation(
            _ACTIVE, f"second factor not approved yet; gateway phase is {phase} between prompts"
        )

    @staticmethod
    def _pair(gateway: GatewaySnapshot, name: str, detail: str) -> Evaluation:
        """Follow a gateway-reported pair: open is active, closed inactive, unseen unknown."""
        pair = gateway.pairs.get(name)
        if pair is None:
            return _UNKNOWN
        return Evaluation(_ACTIVE, detail) if pair.open else _INACTIVE

    def _gateway_exited(self, gateway: GatewaySnapshot, known: bool, now: datetime) -> Evaluation:
        """Active when the gateway went away without being asked to.

        Three kinds of evidence: the image's liveness watchdog is ending this boot's Gateway
        (``_watchdog_trip``: ``api_unresponsive``, ADR 0019, or ``session_expired_relogin``,
        ADR 0020, of this boot and no later ``shutdown_requested``; active from the event on,
        through ``stopping`` and ``exited``, so the trip is one episode of this class, and the
        detail says which trip), the phase ``exited`` (IBC ended on its own), and a boot id
        that changed although the previous boot never logged ``shutdown_requested`` (the
        container was killed, crashed or exited 75 and is running again). The last is a
        point in time, so it is held for ``event_hold_s``. A requested stop is
        ``gateway_stopped``.
        """
        if not known:
            return _UNKNOWN
        trip = _watchdog_trip(gateway)
        if trip is not None:
            return Evaluation(_ACTIVE, _WATCHDOG_TRIPS[trip.event])
        if gateway.phase == Phase.EXITED:
            return Evaluation(_ACTIVE, "gateway phase is exited: IBC ended on its own")
        hold = timedelta(seconds=self._config.event_hold_s)
        if (
            gateway.last_restart_unexpected
            and gateway.last_restart_at is not None
            and now - gateway.last_restart_at <= hold
        ):
            return Evaluation(
                _ACTIVE, "the gateway container restarted without a requested shutdown"
            )
        return _INACTIVE

    @staticmethod
    def _gateway_stopped(gateway: GatewaySnapshot, known: bool) -> Evaluation:
        """Active while the gateway is down because a shutdown was requested.

        Only a requested stop writes ``stopped``. ``stopping`` is written by a requested stop
        right after ``shutdown_requested`` and by the image's liveness watchdog right before
        ``api_unresponsive`` (ADR 0019) or ``session_expired_relogin`` (ADR 0020), so in
        ``stopping`` the event of this boot decides:
        the watchdog's trip is ``gateway_exited`` (inactive here), a ``shutdown_requested``
        makes this active, and without either the verdict is unknown. The feed is read
        before the phase file, so the phase can be one read ahead of its event; an unknown
        verdict then neither announces a stop nobody requested nor resolves anything. A
        gateway that writes no event feed has no event to wait for, and its phase decides.
        """
        if not known:
            return _UNKNOWN
        if gateway.phase not in _STOP_PHASES:
            return _INACTIVE
        if _watchdog_trip(gateway) is not None:
            return _INACTIVE
        requested = (
            gateway.phase == Phase.STOPPED
            or not gateway.feeds_seen
            or _of_this_boot(gateway, "shutdown_requested") is not None
        )
        if not requested:
            return _UNKNOWN
        return Evaluation(_ACTIVE, f"gateway phase is {gateway.phase}: a shutdown was requested")

    def _existing_session(self, gateway: GatewaySnapshot, known: bool, now: datetime) -> Evaluation:
        """Active while the phase is ``existing-session`` and for a while after the event.

        The phase covers every answer to IBKR's existing-session dialog in which this gateway
        is not logged in or gives its session up. In IBC's scenario 5 it keeps its logged-in
        session and tells the other one to exit: the phase stays ``logged-in`` (the image's
        classifier changes no phase there, so the API relay stays open), and the
        ``existing_session`` event is the only sign that someone else used the username. So a
        recent event is active too, for ``event_hold_s`` like any point event.

        Before any feed line was read the event half is undecidable, so the verdict is
        unknown unless the phase alone makes it active, as for the sibling event rules
        (``_login_failed``, ``_unknown_window``).

        Two paths leave the phase at ``existing-session`` while this gateway's session works,
        because IBC's login state never left logged-in and no ``Login has completed``
        follows (image ``docs/limitations.md``, L09): ``manual`` mode, in which a person kept
        this session (IBC logs scenario 1 in every login state), and scenario 3 after a
        re-login, if IBC is still in its logging-in state then (inferred from IBC's source).
        The alert stays active there until the next login, which is what the runbook asks for.

        Args:
            gateway: The snapshot whose phase and ``last_events`` are read.
            known: Whether the phase file gave a known phase.
            now: Current time (UTC), for the age of the event.
        """
        if known and gateway.phase == Phase.EXISTING_SESSION:
            return Evaluation(_ACTIVE, f"gateway phase is {Phase.EXISTING_SESSION.value}")
        if not gateway.feeds_seen:
            return _UNKNOWN
        if self._fresh(gateway, "existing_session", now):
            return Evaluation(_ACTIVE, "the gateway reported another session of this IBKR username")
        return _INACTIVE if known else _UNKNOWN

    def _fresh(self, gateway: GatewaySnapshot, name: str, now: datetime) -> bool:
        """True when event ``name`` happened within the hold time."""
        event = gateway.last_events.get(name)
        return event is not None and now - event.ts <= timedelta(seconds=self._config.event_hold_s)

    @staticmethod
    def _needs_human(gateway: GatewaySnapshot, known: bool) -> Evaluation:
        """Active while the phase is ``needs-human``; the detail names the cause when known.

        The gateway reaches the phase in five ways, each announced by one event: IBKR rejected
        the login in this start (``login_failed_dialog``), the second factor was not approved
        within the prompt cap in force (``needs_human``; the cap is ``TWOFA_MAX_PROMPTS``, or the
        implicit 3 that holds the first login of a start within 24 h after an expired session
        with no requested stop since, ADR 0020), the gateway did not log in at all because IBKR
        had rejected the same secret files at an earlier start (``login_rejected_latched``, the
        gateway's rejected-login latch), the gateway's restart budget held the start after too
        many quick failures (``needs_human`` whose ``data.reason`` is
        ``restart_budget_exhausted``, ADR 0019; a crash loop, a watchdog that keeps tripping or a
        failing preflight, never a second factor), or its cap on re-logins after an expired
        session held it (``needs_human`` whose ``data.reason`` is ``relogin_budget_exhausted``,
        ADR 0020; IBKR expired the session again within 24 h). The newest of the three events
        names the cause; on a tie the order below decides, so the result is the same on every
        evaluation. Without any of them the detail is the bare phase.
        """
        if not known:
            return _UNKNOWN
        if gateway.phase != Phase.NEEDS_HUMAN:
            return _INACTIVE
        causes = (
            ("login_failed_dialog", "IBKR rejected the login"),
            ("needs_human", "the second factor was not approved"),
            (
                "login_rejected_latched",
                "IBKR rejected these credentials at an earlier start; "
                "the gateway will not log in until the secret files are corrected",
            ),
        )
        detail = "gateway phase is needs-human"
        newest: GatewayEvent | None = None
        cause = ""
        for name, text in causes:
            event = gateway.last_events.get(name)
            if event is not None and (newest is None or event.ts > newest.ts):
                newest = event
                cause = text
        reason = newest.data.get("reason") if newest is not None else None
        if newest is not None and reason == "restart_budget_exhausted":
            cause = _budget_cause(newest)
        elif newest is not None and reason == "relogin_budget_exhausted":
            cause = _relogin_cause(newest)
        if cause:
            detail += f": {cause}"
        return Evaluation(_ACTIVE, detail)

    def _login_failed(self, gateway: GatewaySnapshot, now: datetime) -> Evaluation:
        """Active after a recent failed login that no later login has superseded.

        Silent while the phase is ``needs-human``: a rejected login puts the gateway there,
        and that one alert carries the cause.
        """
        if not gateway.feeds_seen:
            return _UNKNOWN
        if gateway.phase in (Phase.LOGGED_IN, Phase.NEEDS_HUMAN):
            return _INACTIVE
        if not self._fresh(gateway, "login_failed", now):
            return _INACTIVE
        failed_at = gateway.last_events["login_failed"].ts
        if gateway.last_login is not None and gateway.last_login >= failed_at:
            return _INACTIVE
        return Evaluation(_ACTIVE, "the gateway reported a failed login")

    @staticmethod
    def _login_stalled(gateway: GatewaySnapshot, known: bool) -> Evaluation:
        """Active while the gateway's ``login_stalled`` pair is open and it is still logging in.

        A stall that ends because the gateway gave up, exited or was stopped did not
        recover: the verdict is then a hand-over to the alert that describes the gateway
        now, so the closing message does not say "no action needed". The gateway's sampler
        closes the pair itself in that case (the phase left ``login``), so a closed pair is
        a hand-over too when the gateway announced its end before closing it
        (``PairState.ended_with``); the phase file may not have been re-read yet.
        """
        if not known:
            return _UNKNOWN
        pair = gateway.pairs.get("login_stalled")
        if pair is None:
            # The gateway never reported a stall; a login that is merely in progress is
            # not for the sidecar to judge.
            return _UNKNOWN if gateway.phase == Phase.LOGIN else _INACTIVE
        if pair.open and gateway.phase == Phase.LOGIN:
            return Evaluation(_ACTIVE, "the gateway reports a stalled login")
        successor = _successor(gateway)
        if pair.open and successor is not None:
            return Evaluation(Condition.INACTIVE, superseded_by=successor)
        if not pair.open and pair.ended_with in _ENDING_SUCCESSORS:
            return Evaluation(Condition.INACTIVE, superseded_by=_ENDING_SUCCESSORS[pair.ended_with])
        return _INACTIVE

    def _unknown_window(self, gateway: GatewaySnapshot, now: datetime) -> Evaluation:
        """Active after a recent unclassified dialog while the gateway is not logged in."""
        if not gateway.feeds_seen:
            return _UNKNOWN
        if self._fresh(gateway, "unknown_window", now) and gateway.phase != Phase.LOGGED_IN:
            return Evaluation(_ACTIVE, "the gateway reported an unrecognised dialog")
        return _INACTIVE

    def _api_unhealthy(self, probe: ProbeSnapshot, now: datetime, mono: float) -> Evaluation:
        """Active when the API has been unhealthy for long enough.

        Inside a reset window of the operator's IBKR region a lost link to IBKR is
        expected and stays undecided. The window excuses only what IBKR's reset can
        cause: lost connectivity, broken farms, a time request without an answer. It
        never excuses a Gateway that does not complete the API handshake or sits on
        half-closed sockets: those are local faults, at any time of day.
        """
        if probe.status is ProbeStatus.READY:
            self._unhealthy_since = None
            return _INACTIVE
        if probe.status not in _UNHEALTHY:
            return _UNKNOWN
        if self._unhealthy_since is None:
            already = (now - probe.status_since).total_seconds() if probe.status_since else 0.0
            self._unhealthy_since = mono - max(0.0, already)
        elapsed = mono - self._unhealthy_since
        if elapsed <= self._config.api_unhealthy_after_s:
            return _UNKNOWN  # too early to say
        local_fault = probe.last_error == "connect_failed" or probe.zombie
        if probe.in_reset_window and not local_fault:
            return _UNKNOWN  # a disconnect that IBKR's schedule explains
        return Evaluation(
            _ACTIVE, f"API status {probe.status.value} for {elapsed:.0f} s: {probe.reason}"
        )

    def _restart_storm(self, gateway: GatewaySnapshot) -> Evaluation:
        """Active at ``storm_boots`` or more gateway starts within 30 minutes."""
        if gateway.boots_30m is None:
            return _UNKNOWN
        if gateway.boots_30m >= self._config.storm_boots:
            return Evaluation(_ACTIVE, f"{gateway.boots_30m} gateway starts in the last 30 minutes")
        return _INACTIVE

    def _resource_alert(self, gateway: GatewaySnapshot, now: datetime) -> Evaluation:
        """Active on a recent OOM kill or while the gateway's ``memory_high`` pair is open."""
        hold = timedelta(seconds=self._config.event_hold_s)
        if gateway.last_oom_at is not None and now - gateway.last_oom_at <= hold:
            return Evaluation(_ACTIVE, "the gateway reports an out-of-memory kill")
        pair = gateway.pairs.get("memory_high")
        if pair is None:
            return _INACTIVE if gateway.last_oom_at is not None else _UNKNOWN
        if pair.open and gateway.phase not in _NOT_RUNNING:
            return Evaluation(_ACTIVE, "the gateway reports memory pressure")
        return _INACTIVE

    def _clock_skew(self, probe: ProbeSnapshot) -> Evaluation:
        """Active when consecutive probes prove that the host clock differs from IBKR time.

        One reading is not proof: a process that was paused between sending the request
        and reading its own clock measures a skew that does not exist. So the condition
        needs ``clock_skew_samples`` consecutive successful probes beyond the limit, and
        one probe within the limit clears it. A probe that failed is not a sample.

        The skew is taken against the middle of the round trip; if request and answer
        travel unequally long, that is wrong by up to half the round-trip time, which is
        therefore added to the tolerance.
        """
        skew = probe.clock_skew_s
        if skew is None:
            self._skew_sample_at = None
            self._skew_streak = 0
            return _UNKNOWN
        if probe.last_probe_ok and probe.last_probe_at != self._skew_sample_at:
            self._skew_sample_at = probe.last_probe_at
            tolerance = self._config.clock_skew_max_s + (probe.last_rtt_s or 0.0) / 2
            self._skew_streak = self._skew_streak + 1 if skew_exceeds(skew, tolerance) else 0
        if self._skew_streak >= self._config.clock_skew_samples:
            return Evaluation(
                _ACTIVE,
                f"IBKR time minus host time is {skew:.1f} s "
                f"({self._config.clock_skew_samples} consecutive probes)",
            )
        return _INACTIVE if self._skew_streak == 0 else _UNKNOWN

    def _volume_missing(self, gateway: GatewaySnapshot) -> Evaluation:
        """Active when the sidecar has not been able to see the gateway for too long.

        Without a known phase every phase rule is undecidable and nothing else can
        alert, so the blindness itself is the alert. Below the threshold the verdict is
        unknown (a volume that appears a moment after the sidecar started is normal);
        it is inactive exactly while a known phase is read.
        """
        blind_for = gateway.unreadable_for_s
        if blind_for is None:
            return _INACTIVE
        if blind_for < self._config.volume_missing_after_s:
            return _UNKNOWN
        if not gateway.volume_present:
            what = "the gateway's log volume is not mounted"
        elif gateway.phase is None:
            what = "the phase file state/phase is missing or unreadable"
        else:
            what = "the phase file holds a token this sidecar does not know"
        return Evaluation(
            _ACTIVE, f"{what} for {blind_for:.0f} s; nothing about the gateway is measured"
        )

    def _silent(self, gateway: GatewaySnapshot) -> Evaluation:
        """Active when a running gateway wrote nothing the sidecar observed for too long."""
        if (
            not gateway.volume_present
            or not gateway.feeds_seen
            or gateway.quiet_for_s is None
            or gateway.phase in _NOT_RUNNING
        ):
            return _UNKNOWN
        if gateway.quiet_for_s > self._config.silent_after_s:
            return Evaluation(
                _ACTIVE, f"no event and no metrics sample for {gateway.quiet_for_s:.0f} s"
            )
        return _INACTIVE
