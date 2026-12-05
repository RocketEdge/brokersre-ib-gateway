"""The gateway's bounded self-healing (ADR 0019), replayed as the gateway writes it.

The liveness watchdog ends a logged-in Gateway whose API stopped answering: it emits
``api_unresponsive``, writes the phase ``stopping`` for up to about 95 s, then the entrypoint
emits ``ibc_exited`` with cause ``liveness``, writes ``exited`` and the container exits 75; the
restart policy starts a new boot. The sidecar reads the event feed before the phase file, so
a phase can be one read ahead of the event that explains it. Through all of that the person
must get exactly one alert, ``gateway_exited``, and never "a shutdown was requested".
"""

from __future__ import annotations

import json

from brokersre_sidecar.model import GatewayState, parse_event
from brokersre_sidecar.model.health import ProbeSnapshot
from brokersre_sidecar.notify import LadderConfig, LadderEngine, RuleConfig, RuleEngine
from brokersre_sidecar.tail import PhaseReading
from brokersre_sidecar.vocab import ProbeStatus
from testkit import FakeClock, iso, probe_snapshot

BOOT_A = "00000000000000aa"
BOOT_B = "00000000000000bb"


class Timeline:
    """Model, rules and ladder driven second by second through lines the gateway writes."""

    def __init__(self) -> None:
        self.clock = FakeClock()
        self.state = GatewayState(self.clock)
        self.rules = RuleEngine(RuleConfig())
        self.ladder = LadderEngine(
            LadderConfig(
                primary_channels=("teams",),
                escalation_channels=("pagerduty",),
                escalate_after_s=600.0,
                escalate_again_after_s=1800.0,
            )
        )
        self.sent: list[tuple[int, str, str, str]] = []
        self.second = 0
        self.seq = 0

    def phase(self, token: str) -> None:
        """The sidecar reads the phase file (one read of the volume)."""
        self.state.observe_phase(PhaseReading(token, True, self.clock.now()))

    def event(self, name: str, boot: str, src: str = "entrypoint", **data: str) -> None:
        """The sidecar reads one event line, written the way the gateway's log.sh writes it."""
        self.seq += 1
        body: dict[str, object] = {
            "ts": iso(self.clock.now()),
            "src": src,
            "level": "error",
            "event": name,
            "msg": "CANARY_USER DU1234567",
            "boot_id": boot,
            "seq": self.seq,
        }
        if data:
            body["data"] = data
        event = parse_event(json.dumps(body))
        assert event is not None
        self.state.observe_event(event)

    def tick(self, seconds: int = 1) -> None:
        """Evaluate and step the ladder once per second, recording what it would send."""
        for _ in range(seconds):
            verdicts = self.rules.evaluate(
                self.state.snapshot(),
                _not_measured(),
                now=self.clock.now(),
                mono=self.clock.monotonic(),
            )
            for due in self.ladder.step(verdicts, self.clock.now()):
                detail = verdicts[due.alert_class].detail
                self.sent.append((self.second, due.kind.value, due.alert_class.value, detail))
                self.ladder.record_result(due, delivered=True, now=self.clock.now())
            self.clock.advance(1.0)
            self.second += 1

    def logged_in(self, boot: str) -> None:
        """A start that logs in: container_start, login, login_completed, logged-in."""
        self.phase("starting")
        self.event("container_start", boot)
        self.tick()
        self.phase("login")
        self.tick(20)
        self.event("login_completed", boot, src="ibc")
        self.phase("logged-in")
        self.tick()


def _not_measured() -> ProbeSnapshot:
    """A probe that measures nothing: these tests are about the gateway's own reports."""
    return probe_snapshot(status=ProbeStatus.NOT_MEASURED, clock_skew_s=None)


def test_a_watchdog_trip_is_one_gateway_exited_episode_and_never_a_requested_stop() -> None:
    t = Timeline()
    t.logged_in(BOOT_A)
    t.tick(3600)
    assert t.sent == []
    # The watchdog trips. This read of the volume finds the new phase but not yet the
    # event written just before it.
    t.phase("stopping")
    t.tick()
    t.event("api_unresponsive", BOOT_A, src="healthcheck", failures="6", interval_s="30")
    t.tick(95)
    t.event("ibc_exited", BOOT_A, src="ibc", cause="liveness", exit_code="75")
    t.phase("exited")
    t.tick(10)
    # The restart policy starts the container again; the new boot's phase is read first.
    t.phase("starting")
    t.tick()
    t.logged_in(BOOT_B)
    t.tick(1200)
    announced = [entry for entry in t.sent if entry[1] == "firing"]
    assert [entry[2] for entry in announced] == ["gateway_exited"]
    assert announced[0][3] == (
        "the image's liveness watchdog ended a Gateway whose API stopped answering; "
        "the container exits 75 and the restart policy logs in again"
    )
    assert [(kind, alert) for _, kind, alert, _ in t.sent] == [
        ("firing", "gateway_exited"),
        ("resolved", "gateway_exited"),
    ]
    # It is announced at the read that finds api_unresponsive, and it holds through
    # `stopping`, `exited` and the restart until 15 minutes after the new boot began.
    fired_at, resolved_at = t.sent[0][0], t.sent[1][0]
    assert resolved_at - fired_at > 95 + 10 + 900


def test_a_requested_stop_read_before_its_event_is_announced_once_as_a_stop() -> None:
    t = Timeline()
    t.logged_in(BOOT_A)
    t.tick(600)
    t.phase("stopping")
    t.tick()
    t.event("shutdown_requested", BOOT_A, src="entrypoint")
    t.tick(5)
    t.phase("stopped")
    t.tick(600)
    assert [(kind, alert) for _, kind, alert, _ in t.sent] == [("firing", "gateway_stopped")]


def test_a_start_the_restart_budget_holds_is_announced_with_its_counts() -> None:
    t = Timeline()
    t.logged_in(BOOT_A)
    t.tick(60)
    t.phase("starting")
    t.event("container_start", BOOT_B)
    t.event(
        "needs_human",
        BOOT_B,
        reason="restart_budget_exhausted",
        quick_failures="5",
        budget="5",
        window_s="1800",
        min_uptime_s="600",
    )
    t.phase("needs-human")
    t.tick()
    needs_human = [entry for entry in t.sent if entry[2] == "needs_human"]
    assert needs_human == [
        (
            needs_human[0][0],
            "firing",
            "needs_human",
            "gateway phase is needs-human: the restart budget is exhausted "
            "(5 quick failures, budget 5), so this start does not log in; "
            "fix the cause, then a docker restart releases it with a fresh budget",
        )
    ]
