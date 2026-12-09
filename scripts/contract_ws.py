#!/usr/bin/env python3
"""Phase 0c WebSocket contract transcripts for the Python oracle.

Drives each ``WS`` rule with an **in-process fake transport** and records the
ordered frame sequence (direction, type, normalized frame).  No socket is
opened and no server is started:

* ``WS /ws/run``       -- the inner handler behind flask-sock's wrapper
  (``app.view_functions["ws_run"].__wrapped__``) is called with a fake object
  exposing ``receive``/``send``.
* ``WS /ws/live``      -- :func:`backend.api.live_ws.serve_live_ws` is the
  socket-free protocol loop; it is called with a fake socket and a fresh
  :class:`LiveRegistry`.  The history ensurer, store window and feed attach are
  replaced with fixed-bar fakes; auth uses a temp SQLite key minted through
  the oracle.
* ``WS /datafeed/watch`` -- the inner handler is called with a fake socket and
  ``run_watch_producer`` is replaced by a fixed three-bar stream.

The same driver is used at capture and replay time, so the corpus is the
normalized transcript of one deterministic drive.  Transcripts live under
``tests/contract/ws/``; ``contract_check.py`` replays and compares them.
"""
from __future__ import annotations

import json
import os
import sys
import time

from collections import deque
from pathlib import Path
from typing import Any
from unittest.mock import patch

sys.dont_write_bytecode = True

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import contract_capture as cc  # noqa: E402

WS_DIR = cc.CONTRACT_DIR / "ws"
WS_NORMALIZATION = "rules-v3-ws"

ROUTE_FILES = {
    "WS /ws/run": "run.json",
    "WS /ws/live": "live.json",
    "WS /datafeed/watch": "datafeed_watch.json",
}
SCHEMA_REFS = {
    "WS /ws/run": "ws/run_frames.schema.json",
    "WS /ws/live": "ws/live_frames.schema.json",
    "WS /datafeed/watch": "ws/datafeed_watch_frames.schema.json",
}
OWNERS = {
    "WS /ws/run": "zig",
    "WS /ws/live": "zig",
    "WS /datafeed/watch": "python-sidecar",
}

# Keys normalized only inside WS frames (rules-v3-ws).  The HTTP corpus keeps
# rules-v2: these fields either do not occur there or are stable data there.
WS_KEY_RULES = {
    "id": "<id>",
    "sessionId": "<session_id>",
    "seq": "<seq>",
    "ts": "<timestamp>",
}


# ---------------------------------------------------------------------------
# Normalization
# ---------------------------------------------------------------------------


def _apply_ws_keys(value: Any) -> Any:
    if isinstance(value, dict):
        out: dict[str, Any] = {}
        for key, item in value.items():
            item = _apply_ws_keys(item)
            rule = WS_KEY_RULES.get(key)
            if rule is not None:
                out[key] = None if item is None else rule
            else:
                out[key] = item
        return out
    if isinstance(value, list):
        return [_apply_ws_keys(item) for item in value]
    return value


def normalize_ws_frame(value: Any, tmp_root: Path) -> Any:
    """Rules-v2 plus the WS keys above (ids, sessionId, seq, ts)."""
    return _apply_ws_keys(cc.normalize(value, tmp_root))


# ---------------------------------------------------------------------------
# Fixed fixtures and session specs
# ---------------------------------------------------------------------------

RUN_SCRIPT = "plot(close)"


def _subscribe(sub_id: str, history_bars: int = 5) -> dict[str, Any]:
    return {
        "type": "subscribe",
        "id": sub_id,
        "payload": {
            "kind": "series",
            "meta": {
                "exchange": "contractex",
                "market": "spot",
                "symbol": "CONTRACT/USDT",
                "interval": "1h",
                "history_bars": history_bars,
            },
        },
    }


def _status_is(frame: dict[str, Any], req_id: str, code: str) -> bool:
    return (
        frame.get("type") == "status"
        and frame.get("id") == req_id
        and (frame.get("payload") or {}).get("code") == code
    )


def _error_is(frame: dict[str, Any], req_id: str, code: str) -> bool:
    return frame.get("type") == "error" and frame.get("id") == req_id and frame.get("code") == code


RUN_SESSIONS: list[dict[str, Any]] = [
    {
        "id": "run_ping_result_errors",
        "handshake": {},
        "client": [
            {"kind": "json", "frame": {"type": "ping", "id": "p1"}},
            {
                "kind": "json",
                "frame": {
                    "type": "run",
                    "id": "r1",
                    "script": RUN_SCRIPT,
                    "data": cc.BARS,
                    "mode": "interpret",
                },
            },
            {"kind": "json", "frame": {"type": "bogus", "id": "e1"}},
            {"kind": "raw", "text": "not json"},
        ],
        "expected_server_types": ["pong", "result", "error", "error"],
    }
]

LIVE_SESSIONS: list[dict[str, Any]] = [
    {
        "id": "handshake_bearer_multiplex",
        "handshake": {"headers": {"Authorization": "Bearer $API_KEY"}},
        "client": [
            {"kind": "json", "frame": {"type": "ping", "id": "p1"}},
            {"kind": "json", "frame": _subscribe("sub-1")},
            {
                "kind": "json",
                "frame": _subscribe("sub-2"),
                "wait": lambda frame: _status_is(frame, "sub-1", "live"),
            },
        ],
        "done": lambda frame: _status_is(frame, "sub-2", "live"),
        "expected_server_types": [
            "auth.ok",
            "pong",
            "status",
            "status",
            "full",
            "status",
            "status",
            "status",
            "full",
            "status",
        ],
    },
    {
        "id": "handshake_query_ping",
        "handshake": {"query": {"api_key": "$API_KEY"}},
        "client": [{"kind": "json", "frame": {"type": "ping", "id": "p1"}}],
        "done": lambda frame: frame.get("type") == "pong" and frame.get("id") == "p1",
        "expected_server_types": ["auth.ok", "pong"],
    },
    {
        "id": "auth_frame_unsubscribe",
        "handshake": {},
        "client": [
            {"kind": "json", "frame": _subscribe("sub-1")},
            {
                "kind": "json",
                "frame": {"type": "auth", "id": "a0", "payload": {"token": "pyn_v2_contract_invalid_key"}},
                "wait": lambda frame: _error_is(frame, "sub-1", "UNAUTHORIZED"),
            },
            {
                "kind": "json",
                "frame": {"type": "auth", "id": "a1", "payload": {"token": "$API_KEY"}},
                "wait": lambda frame: _error_is(frame, "a0", "UNAUTHORIZED"),
            },
            {
                "kind": "json",
                "frame": _subscribe("sub-1"),
                "wait": lambda frame: frame.get("type") == "auth.ok" and frame.get("id") == "a1",
            },
            {
                "kind": "json",
                "frame": {"type": "unsubscribe", "id": "sub-1"},
                "wait": lambda frame: _status_is(frame, "sub-1", "live"),
            },
        ],
        "done": lambda frame: _status_is(frame, "sub-1", "idle"),
        "expected_server_types": [
            "error",
            "error",
            "auth.ok",
            "status",
            "status",
            "full",
            "status",
            "status",
        ],
    },
]

WATCH_SESSION: dict[str, Any] = {
    "id": "fixed_bar_stream",
    "handshake": {
        "query": {
            "exchange": "contractex",
            "symbol": "CONTRACT/USDT",
            "timeframe": "1h",
        }
    },
    "client": [],
    "expected_server_types": ["bar", "bar", "bar"],
}


# ---------------------------------------------------------------------------
# Fake transports
# ---------------------------------------------------------------------------


class _ScriptedWS:
    """Fake flask-sock object for the synchronous ``/ws/run`` loop."""

    def __init__(self, items: list[dict[str, Any]], tmp_root: Path, session_id: str) -> None:
        self._items = deque(items)
        self._tmp_root = tmp_root
        self._session_id = session_id
        self._client_ids: set[Any] = set()
        self.events: list[dict[str, Any]] = []
        self.closed = False

    def receive(self):  # noqa: ANN201 - fake transport
        if not self._items:
            return None
        item = self._items.popleft()
        if item["kind"] == "json" and "id" in item["frame"]:
            self._client_ids.add(item["frame"]["id"])
        self.events.append(_client_frame_record(item, self._tmp_root))
        return item["data"]

    def send(self, data: str) -> None:
        self.events.append(
            _server_frame_record(data, self._tmp_root, self._client_ids, self._session_id)
        )

    def close(self) -> None:
        self.closed = True


class _TranscriptClosed(Exception):
    """Raised by the live fake when the scripted transcript is complete."""


class _LiveWS:
    """Fake flask-sock object for ``serve_live_ws``.

    ``items`` are client frames with an optional ``wait`` predicate.  A frame is
    only released once its predicate is true for an already-sent server frame,
    which keeps the otherwise-threaded ensure replies in a fixed order.  Once
    ``done`` is true the fake raises, which is how the real loop learns the
    peer is gone.
    """

    def __init__(self, items: list[dict[str, Any]], done, tmp_root: Path, session_id: str) -> None:  # noqa: ANN001
        self._items = deque(items)
        self._done = done
        self._tmp_root = tmp_root
        self._session_id = session_id
        self._client_ids: set[Any] = set()
        self.sent: list[str] = []
        self.events: list[dict[str, Any]] = []
        self.connected = True
        self.deadline = time.monotonic() + 30.0

    def _seen(self, predicate) -> bool:  # noqa: ANN001
        for raw in self.sent:
            try:
                frame = json.loads(raw)
            except Exception:
                continue
            if isinstance(frame, dict) and predicate(frame):
                return True
        return False

    def receive(self, timeout: float | None = None):  # noqa: ANN201 - fake transport
        if self._items:
            item = self._items[0]
            wait = item.get("wait")
            if wait is None or self._seen(wait):
                self._items.popleft()
                if item["kind"] == "json" and "id" in item["frame"]:
                    self._client_ids.add(item["frame"]["id"])
                self.events.append(_client_frame_record(item, self._tmp_root))
                return item["data"]
        elif self._seen(self._done):
            raise _TranscriptClosed("transcript complete")
        if time.monotonic() > self.deadline:
            raise _TranscriptClosed("transcript deadline")
        # Return a timeout (None) so the real loop drains its outbound queue.
        time.sleep(0.005)
        return None

    def send(self, data: str) -> None:
        self.sent.append(data)
        self.events.append(
            _server_frame_record(data, self._tmp_root, self._client_ids, self._session_id)
        )

    def close(self) -> None:
        self.connected = False


class _WatchWS:
    """Fake flask-sock object for ``/datafeed/watch`` (server-push only)."""

    def __init__(self, tmp_root: Path, session_id: str) -> None:
        self._tmp_root = tmp_root
        self._session_id = session_id
        self.events: list[dict[str, Any]] = []
        self.closed = False

    def send(self, data: str) -> None:
        self.events.append(_server_frame_record(data, self._tmp_root, set(), self._session_id))

    def close(self) -> None:
        self.closed = True


# ---------------------------------------------------------------------------
# Transcript building
# ---------------------------------------------------------------------------


def _client_frame_record(item: dict[str, Any], tmp_root: Path) -> dict[str, Any]:
    if item["kind"] == "raw":
        return {"dir": "c2s", "type": "raw", "frame": {"raw": item["text"]}}
    frame = item["frame"]
    return {
        "dir": "c2s",
        "type": str(frame.get("type") or "raw"),
        "frame": normalize_ws_frame(frame, tmp_root),
    }


def _server_frame_record(
    raw: str,
    tmp_root: Path,
    client_ids: set[Any],
    session_id: str,
) -> dict[str, Any]:
    try:
        frame = json.loads(raw)
    except Exception as exc:  # pragma: no cover - oracle bug guard
        raise SystemExit(f"{session_id}: oracle sent non-JSON frame: {exc}") from exc
    if not isinstance(frame, dict):
        raise SystemExit(f"{session_id}: oracle sent a non-object frame")
    req_id = frame.get("id")
    if req_id is not None and req_id not in client_ids:
        raise SystemExit(f"{session_id}: server frame id {req_id!r} does not echo a client id")
    frame_type = str(frame.get("type") or "bar")
    return {"dir": "s2c", "type": frame_type, "frame": normalize_ws_frame(frame, tmp_root)}


def _session_record(
    session_id: str,
    handshake: dict[str, Any],
    events: list[dict[str, Any]],
    expected_types: list[str],
) -> dict[str, Any]:
    server_types = [event["type"] for event in events if event["dir"] == "s2c"]
    if server_types != expected_types:
        raise SystemExit(
            f"{session_id}: server frame types {server_types} != expected {expected_types}"
        )
    return {"id": session_id, "handshake": handshake, "frames": events}


def _record(route: str, sessions: list[dict[str, Any]]) -> dict[str, Any]:
    return {
        "contract": "pyne-zig backend phase 0c ws transcript",
        "version": 3,
        "normalization": WS_NORMALIZATION,
        "route": route,
        "owner": OWNERS[route],
        "transport": "in-process fake ws (no socket)",
        "sessions": sessions,
    }


# ---------------------------------------------------------------------------
# Route drivers
# ---------------------------------------------------------------------------


def _drive_ws_run(app, ctx: dict[str, Any], tmp_root: Path) -> dict[str, Any]:
    handler = app.view_functions["ws_run"].__wrapped__
    sessions = []
    for spec in RUN_SESSIONS:
        items: list[dict[str, Any]] = []
        for item in spec["client"]:
            if item["kind"] == "raw":
                data = item["text"]
            else:
                data = json.dumps(cc.substitute(item["frame"], ctx))
            items.append({**item, "data": data})
        fake = _ScriptedWS(items, tmp_root, spec["id"])
        handler(fake)
        sessions.append(
            _session_record(
                spec["id"],
                spec["handshake"],
                fake.events,
                spec["expected_server_types"],
            )
        )
    return _record("WS /ws/run", sessions)


def _drive_ws_live(app, ctx: dict[str, Any], tmp_root: Path) -> dict[str, Any]:
    from backend.api import live_ensure
    from backend.api.live_ws import LiveConnection, LiveRegistry, serve_live_ws

    def fixed_ensure(kind, series_key, history_bars, **kwargs):  # noqa: ANN001, ANN202
        return {"outcome": "ready", "session_id": None, "count": len(cc.BARS)}

    def fixed_window(self, series_key, limit):  # noqa: ANN001, ANN202
        return list(cc.BARS)

    def no_attach(self, *args, **kwargs):  # noqa: ANN001, ANN202
        return None

    sessions = []
    with patch.object(live_ensure, "ensure_live_session", fixed_ensure), patch.object(
        LiveConnection, "_store_window", fixed_window
    ), patch.object(LiveConnection, "_attach", no_attach):
        for spec in LIVE_SESSIONS:
            items: list[dict[str, Any]] = []
            for item in spec["client"]:
                data = json.dumps(cc.substitute(item["frame"], ctx))
                items.append({**item, "data": data, "wait": item.get("wait")})
            fake = _LiveWS(items, spec["done"], tmp_root, spec["id"])
            handshake = spec["handshake"]
            headers = {
                key: cc.substitute(value, ctx)
                for key, value in (handshake.get("headers") or {}).items()
            }
            query = {
                key: cc.substitute(value, ctx)
                for key, value in (handshake.get("query") or {}).items()
            }
            with app.test_request_context("/ws/live", headers=headers, query_string=query):
                serve_live_ws(fake, LiveRegistry())
            sessions.append(
                _session_record(
                    spec["id"],
                    handshake,
                    fake.events,
                    spec["expected_server_types"],
                )
            )
    return _record("WS /ws/live", sessions)


def _drive_datafeed_watch(app, ctx: dict[str, Any], tmp_root: Path) -> dict[str, Any]:
    from backend.api import datafeed

    handler = app.view_functions["datafeed_watch"].__wrapped__

    def fixed_producer(exchange, creds, symbol, timeframe, out_q, stop):  # noqa: ANN001
        for bar in cc.BARS[:3]:
            out_q.put(bar)
            # Let the handler observe a live worker before the queue drains.
            time.sleep(0.005)

    spec = WATCH_SESSION
    query = {
        key: cc.substitute(value, ctx)
        for key, value in (spec["handshake"].get("query") or {}).items()
    }
    with patch.object(datafeed, "run_watch_producer", fixed_producer):
        with app.test_request_context("/datafeed/watch", query_string=query):
            fake = _WatchWS(tmp_root, spec["id"])
            handler(fake)
    sessions = [
        _session_record(
            spec["id"],
            spec["handshake"],
            fake.events,
            spec["expected_server_types"],
        )
    ]
    return _record("WS /datafeed/watch", sessions)


# ---------------------------------------------------------------------------
# Capture / replay entry points
# ---------------------------------------------------------------------------


def capture_ws(out_path: Path, tmp_root: Path, oracle_root: Path) -> dict[str, Any]:
    """Drive all three WS routes in this process and write the raw transcripts."""
    cc.prepare_oracle_env(tmp_root, oracle_root, "ws")
    app = cc.import_oracle(oracle_root)
    ctx = cc._fixture_ctx(cc.load_fixtures(tmp_root))
    if not ctx.get("API_KEY"):
        raise SystemExit("ws capture needs the minted API_KEY fixture; run the admin group first")

    transcripts = {
        "WS /ws/run": _drive_ws_run(app, ctx, tmp_root),
        "WS /ws/live": _drive_ws_live(app, ctx, tmp_root),
        "WS /datafeed/watch": _drive_datafeed_watch(app, ctx, tmp_root),
    }
    for route, record in transcripts.items():
        cc.assert_no_secrets(record, ctx, route)
        for session in record["sessions"]:
            for frame in session["frames"]:
                if frame["dir"] != "s2c":
                    continue
                cc.validate_against_schema(
                    frame["frame"],
                    SCHEMA_REFS[route],
                    f"{route}:{session['id']}",
                )

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(
        json.dumps(transcripts, indent=2, sort_keys=True, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    print(
        "captured ws transcripts: "
        + ", ".join(
            f"{route} ({sum(len(s['frames']) for s in record['sessions'])} frames)"
            for route, record in transcripts.items()
        )
    )
    return transcripts


def run_ws_subprocess(out_path: Path, tmp_root: Path, oracle_root: Path) -> dict[str, Any]:
    """Run :func:`capture_ws` in a fresh oracle process and return the result."""
    import subprocess

    cmd = [
        sys.executable,
        str(cc.REPO_ROOT / "scripts" / "contract_capture.py"),
        "--ws-out",
        str(out_path),
        "--oracle-root",
        str(oracle_root),
        "--tmp-root",
        str(tmp_root),
    ]
    proc = subprocess.run(cmd, env=os.environ.copy(), text=True, capture_output=True, timeout=300)
    if proc.returncode != 0:
        raise SystemExit(f"ws capture failed ({proc.returncode})\n{proc.stdout}\n{proc.stderr}")
    if proc.stdout:
        print(proc.stdout, end="")
    return json.loads(out_path.read_text(encoding="utf-8"))


def replay_ws(tmp_root: Path, oracle_root: Path) -> dict[str, Any]:
    """Re-drive the WS routes in a fresh process (the replay half of the check)."""
    out_path = tmp_root / "ws-replay.json"
    return run_ws_subprocess(out_path, tmp_root, oracle_root)


def write_corpus(transcripts: dict[str, Any], out_dir: Path = WS_DIR) -> None:
    """Write one JSON per route plus the ordered index; drop stale files."""
    out_dir.mkdir(parents=True, exist_ok=True)
    expected = set(ROUTE_FILES.values()) | {"index.json"}
    for path in out_dir.glob("*.json"):
        if path.name not in expected:
            path.unlink()

    entries = []
    for route, filename in ROUTE_FILES.items():
        record = transcripts[route]
        path = out_dir / filename
        path.write_text(
            json.dumps(record, indent=2, sort_keys=True, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )
        entries.append(
            {
                "route": route,
                "owner": record["owner"],
                "file": filename,
                "sessions": len(record["sessions"]),
                "frames": sum(len(session["frames"]) for session in record["sessions"]),
            }
        )

    index = {
        "contract": "pyne-zig backend phase 0c ws transcripts",
        "version": 3,
        "normalization": WS_NORMALIZATION,
        "no_network": True,
        "transport": "in-process fake ws",
        "routes": entries,
    }
    (out_dir / "index.json").write_text(
        json.dumps(index, indent=2, sort_keys=True, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    print(f"wrote {len(entries)} ws transcripts to {out_dir}")
