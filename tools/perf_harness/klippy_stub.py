"""A small stand-in for Klippy, for benchmarks.

It speaks the protocol of the Klipper API server on a Unix socket: JSON-RPC 2.0
frames that end with \\x03. It answers at once from fixed data, so a benchmark
measures how a Moonraker-compatible server handles its requests, and not Klippy.
phobos and Moonraker connect to it in the same way.

It has data for list_endpoints, info, objects/list, objects/query and
objects/subscribe. gcode/subscribe_output, register_remote_method, gcode/script
and everything else get an empty result. It sends no status updates, because the
benchmarks measure requests and replies.

A number after the socket adds that many macros to the configuration, about
2.4 KiB of reply each. A printer with many macros has a reply of some 350 KiB.

Usage: uv run --locked python klippy_stub.py .scratch/<run>/klippy.sock [MACROS]
"""

from __future__ import annotations

import json
import os
import socket
import sys
import threading
import time

ETX = b"\x03"

OBJECTS = [
    "webhooks",
    "configfile",
    "mcu",
    "gcode_move",
    "toolhead",
    "extruder",
    "heater_bed",
    "fan",
    "print_stats",
    "virtual_sdcard",
    "gcode",
    "gcode_macro M117",
    "idle_timeout",
    "display_status",
    "pause_resume",
    "system_stats",
]


CONFIG: dict[str, dict[str, object]] = {
    "config": {"printer": {"kinematics": "cartesian"}},
    "settings": {"printer": {"kinematics": "cartesian", "max_velocity": 300.0}},
}


def add_macros(count: int) -> None:
    """Fill the configuration as Klipper reports it: once as text, once parsed."""
    lines = (f"G1 X{n} Y{n * 2} F{{speed * 60}} ; step {n}" for n in range(30))
    gcode = "\n" + "\n".join(lines)
    for number in range(count):
        name = f"gcode_macro BENCH_{number}"
        texts = {"gcode": gcode, "variable_speed": "120", "description": "a move"}
        CONFIG["config"][name] = texts
        CONFIG["settings"][name.lower()] = {**texts, "rename_existing": None}


def _status_for(name: str) -> dict[str, object]:
    if name == "webhooks":
        return {"state": "ready", "state_message": "Printer is ready"}
    if name == "configfile":
        return {
            **CONFIG,
            "save_config_pending": False,
            "warnings": [],
            "save_config_pending_items": {},
        }
    if name in ("heater_bed", "extruder"):
        return {"temperature": 24.31, "target": 0.0, "power": 0.0}
    if name == "toolhead":
        return {
            "position": [0.0, 0.0, 0.0, 0.0],
            "homed_axes": "",
            "axis_minimum": [0, 0, 0, 0],
            "axis_maximum": [300, 300, 300, 0],
            "max_velocity": 300.0,
            "max_accel": 3000.0,
            "estimated_print_time": 0.0,
        }
    if name == "print_stats":
        return {
            "filename": "",
            "state": "standby",
            "total_duration": 0.0,
            "print_duration": 0.0,
            "filament_used": 0.0,
            "info": {"total_layer": None, "current_layer": None},
        }
    if name == "virtual_sdcard":
        return {"is_active": False, "progress": 0.0, "file_position": 0}
    if name == "display_status":
        return {"progress": 0.0, "message": None}
    if name == "idle_timeout":
        return {"state": "Idle", "printing_time": 0.0}
    if name == "gcode_move":
        return {
            "speed_factor": 1.0,
            "speed": 1500.0,
            "extrude_factor": 1.0,
            "absolute_coordinates": True,
            "absolute_extrude": True,
            "homing_origin": [0, 0, 0, 0],
            "position": [0, 0, 0, 0],
            "gcode_position": [0, 0, 0, 0],
        }
    return {}


def _handle(method: str, params: dict[str, object]) -> dict[str, object]:
    if method == "list_endpoints":
        return {
            "endpoints": [
                "info",
                "objects/list",
                "objects/query",
                "objects/subscribe",
                "gcode/help",
                "gcode/script",
            ]
        }
    if method == "info":
        return {
            "state": "ready",
            "state_message": "Printer is ready",
            "hostname": "perfbench",
            "klipper_path": "/opt/klipper",
            "python_path": sys.executable,
            "log_file": "/tmp/klippy.log",
            "config_file": "/tmp/printer.cfg",
            "software_version": "v0.12.0-stub",
            "cpu_info": "stub",
            "app": "Klipper",
            "protocol_version": "1",
        }
    if method == "objects/list":
        return {"objects": OBJECTS}
    if method in ("objects/query", "objects/subscribe"):
        req = (params or {}).get("objects") or {}
        names = list(req.keys()) if isinstance(req, dict) else OBJECTS
        return {
            "eventtime": time.monotonic(),
            "status": {n: _status_for(n) for n in names},
        }
    if method == "gcode/help":
        return {}
    # gcode/script, gcode/subscribe_output, register_remote_method and the rest.
    return {}


def serve_conn(conn: socket.socket) -> None:
    buf = bytearray()
    conn.settimeout(None)
    try:
        while True:
            data = conn.recv(65536)
            if not data:
                return
            buf.extend(data)
            while True:
                idx = buf.find(ETX)
                if idx < 0:
                    break
                frame = bytes(buf[:idx])
                del buf[: idx + 1]
                try:
                    msg = json.loads(frame)
                except (json.JSONDecodeError, UnicodeDecodeError) as error:
                    print(f"invalid JSON frame: {error}", file=sys.stderr)
                    continue
                if not isinstance(msg, dict):
                    print("expected a JSON object frame", file=sys.stderr)
                    continue
                mid = msg.get("id")
                method = msg.get("method", "")
                params = msg.get("params") or {}
                if mid is None:
                    continue  # a notification gets no reply
                result = _handle(method, params)
                reply = (
                    json.dumps(
                        {"id": mid, "result": result}, separators=(",", ":")
                    ).encode()
                    + ETX
                )
                conn.sendall(reply)
    except OSError:
        return
    finally:
        conn.close()


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if len(argv) not in {1, 2} or not all(text.isdecimal() for text in argv[1:]):
        print(
            "usage: klippy_stub.py SOCKET [MACROS] "
            "(a new path in a directory of your own)",
            file=sys.stderr,
        )
        return 2
    path = argv[0]
    add_macros(int(argv[1]) if argv[1:] else 0)
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as srv:
        srv.bind(path)
        try:
            srv.listen(128)
            print(f"klippy stub listening on {path}", flush=True)
            while True:
                conn, _ = srv.accept()
                threading.Thread(target=serve_conn, args=(conn,), daemon=True).start()
        except KeyboardInterrupt:
            pass
        finally:
            if os.path.exists(path):
                os.unlink(path)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
