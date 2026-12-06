"""Parse the gateway's JSON lines (log contract v2) into small, safe records.

Only fields from closed vocabularies or of numeric type are kept. The ``msg`` text of an
event and every unknown key are dropped at this boundary: the gateway may put the IBKR
username or an account id there, and what the model never holds it can never leak. The
same holds for an event's ``data`` object: only the keys in ``EVENT_DATA_WORDS`` (with a
value from that key's vocabulary) and ``EVENT_DATA_COUNTS`` (with a count) are kept.
"""

from __future__ import annotations

import json
import math
import re
from collections.abc import Mapping
from dataclasses import dataclass, field
from datetime import datetime
from types import MappingProxyType

from brokersre_sidecar.clock import parse_utc
from brokersre_sidecar.vocab import KNOWN_PHASES

_EVENT_NAME_RE = re.compile(r"^[a-z][a-z0-9_]{0,63}$")
_SOURCE_RE = re.compile(r"^[a-z]{1,16}$")
_BOOT_ID_RE = re.compile(r"^[0-9a-f]{16}$")
_LEVELS = frozenset({"info", "warn", "error"})
# A count as the gateway writes it: ASCII digits only (``\d`` would take any script's
# digits), at most six of them.
_COUNT_RE = re.compile(r"^[0-9]{1,6}$")
_MAX_COUNT = 999_999

EVENT_DATA_WORDS: Mapping[str, frozenset[str]] = MappingProxyType(
    {"reason": frozenset({"restart_budget_exhausted", "relogin_budget_exhausted"})}
)
"""``data`` keys kept with a word value, and the words each may hold (log contract v2).

``reason`` of ``needs_human``: ``restart_budget_exhausted`` when the gateway's restart budget
holds a start (ADR 0019), ``relogin_budget_exhausted`` when its cap on re-logins after an
expired session does (ADR 0020). A value outside the set is dropped with its key."""

EVENT_DATA_COUNTS: frozenset[str] = frozenset({"quick_failures", "relogins", "budget"})
"""``data`` keys kept with a count (a non-negative integer, stored as its ASCII digits).

``quick_failures`` (restart budget) or ``relogins`` (re-login cap), and ``budget``, of a
``needs_human`` that held a start: how many quick failures held it and the budget they
reached, or how many expired sessions (session_expired ends within 24 h) held it and the
re-logins allowed, which they exceed by one. The gateway writes them as strings; a JSON
integer is accepted too."""


def _no_data() -> Mapping[str, str]:
    """Return the empty, read-only ``data`` of an event that carries none."""
    return MappingProxyType({})


METRIC_KEYS: tuple[str, ...] = (
    "mem_working_set_bytes",
    "mem_limit_bytes",
    "oom_kills",
    "cpu_usage_usec",
    "cpu_throttled_usec",
    "pids",
    "java_rss_bytes",
    "java_threads",
    "open_fds",
    "api_close_wait_sockets",
    "disk_free_bytes_logs",
    "disk_free_bytes_settings",
    "disk_total_bytes_logs",
    "disk_total_bytes_settings",
)
"""Numeric keys of a metrics sample; a key that could not be measured is absent."""


@dataclass(frozen=True, slots=True)
class GatewayEvent:
    """One line of ``events/events.jsonl`` reduced to its vocabulary fields.

    Attributes:
        ts: When the gateway emitted the event (UTC).
        event: snake_case event name (validated shape; unknown names are allowed).
        src: Emitting component, or ``"unknown"`` when missing or malformed.
        level: ``info``, ``warn`` or ``error`` (``info`` when missing or malformed).
        boot_id: 16 hex characters identifying one start of the gateway container, or None.
        seq: Monotonic counter within ``boot_id``, or None.
        data: The vocabulary fields of the event's ``data`` object (``EVENT_DATA_WORDS``,
            ``EVENT_DATA_COUNTS``), every value a fixed word or ASCII digits; read-only and
            empty when the event has no such field.
    """

    ts: datetime
    event: str
    src: str
    level: str
    boot_id: str | None
    seq: int | None
    data: Mapping[str, str] = field(default_factory=_no_data)


@dataclass(frozen=True, slots=True)
class MetricsSample:
    """One line of ``metrics/metrics.jsonl``.

    Attributes:
        ts: Sample time (UTC).
        boot_id: Gateway boot the sample belongs to, or None.
        seq: Sample counter within the boot, or None.
        phase: Phase token recorded by the sampler, or None when missing or not a known token.
        values: Measured values by key (subset of ``METRIC_KEYS``); read-only. A key that is
            absent was not measured and must never be reported as 0.
    """

    ts: datetime
    boot_id: str | None
    seq: int | None
    phase: str | None
    values: Mapping[str, float]


def _load_object(line: str) -> dict[str, object] | None:
    """Return the JSON object in ``line`` or None when it is not one."""
    try:
        parsed = json.loads(line)
    except ValueError, RecursionError:
        return None
    return parsed if isinstance(parsed, dict) else None


def _boot_id(value: object) -> str | None:
    """Return a well-formed boot id or None."""
    return value if isinstance(value, str) and _BOOT_ID_RE.fullmatch(value) else None


def _sequence(value: object) -> int | None:
    """Return a non-negative integer sequence number or None."""
    return value if isinstance(value, int) and not isinstance(value, bool) and value >= 0 else None


def _count(value: object) -> str | None:
    """Return a count as its ASCII digits, or None when ``value`` is not one.

    Args:
        value: A ``data`` value: a string of one to six ASCII digits, or a JSON integer
            from 0 to 999999 (booleans are not integers here).
    """
    if isinstance(value, str):
        return value if _COUNT_RE.fullmatch(value) else None
    if isinstance(value, int) and not isinstance(value, bool) and 0 <= value <= _MAX_COUNT:
        return str(value)
    return None


def _event_data(value: object) -> Mapping[str, str]:
    """Return the vocabulary fields of an event's ``data`` object.

    Args:
        value: The ``data`` member of the line; anything but a JSON object yields no field.

    Returns:
        A read-only mapping with the keys of ``EVENT_DATA_WORDS`` whose value is one of that
        key's words and the keys of ``EVENT_DATA_COUNTS`` whose value is a count. Every
        other key and every value outside its vocabulary is dropped.
    """
    if not isinstance(value, dict):
        return _no_data()
    kept: dict[str, str] = {}
    for key, words in EVENT_DATA_WORDS.items():
        word = value.get(key)
        if isinstance(word, str) and word in words:
            kept[key] = word
    for key in EVENT_DATA_COUNTS:
        count = _count(value.get(key))
        if count is not None:
            kept[key] = count
    return MappingProxyType(kept)


def parse_event(line: str) -> GatewayEvent | None:
    """Parse one events line.

    Args:
        line: One complete line as returned by ``LineFollower.poll``.

    Returns:
        The event, or None when the line is not a JSON object with a zone-qualified ``ts``
        and a snake_case ``event`` name. Unknown keys are ignored; ``msg`` is dropped; of
        ``data`` only the vocabulary fields are kept (``_event_data``).
    """
    body = _load_object(line)
    if body is None:
        return None
    ts = parse_utc(body.get("ts"))
    name = body.get("event")
    if ts is None or not isinstance(name, str) or not _EVENT_NAME_RE.fullmatch(name):
        return None
    src = body.get("src")
    level = body.get("level")
    return GatewayEvent(
        ts=ts,
        event=name,
        src=src if isinstance(src, str) and _SOURCE_RE.fullmatch(src) else "unknown",
        level=level if isinstance(level, str) and level in _LEVELS else "info",
        boot_id=_boot_id(body.get("boot_id")),
        seq=_sequence(body.get("seq")),
        data=_event_data(body.get("data")),
    )


def parse_metrics(line: str) -> MetricsSample | None:
    """Parse one metrics line.

    Args:
        line: One complete line as returned by ``LineFollower.poll``.

    Returns:
        The sample, or None when the line is not a JSON object with a zone-qualified ``ts``.
        A value is kept only when its key is known and it is a finite, non-negative number
        (booleans and numeric strings are not numbers).
    """
    body = _load_object(line)
    if body is None:
        return None
    ts = parse_utc(body.get("ts"))
    if ts is None:
        return None
    values: dict[str, float] = {}
    for key in METRIC_KEYS:
        value = body.get(key)
        if isinstance(value, bool) or not isinstance(value, int | float):
            continue
        number = float(value)
        if math.isfinite(number) and number >= 0:
            values[key] = number
    phase = body.get("phase")
    return MetricsSample(
        ts=ts,
        boot_id=_boot_id(body.get("boot_id")),
        seq=_sequence(body.get("seq")),
        phase=phase if isinstance(phase, str) and phase in KNOWN_PHASES else None,
        values=MappingProxyType(values),
    )
