"""Generate docs/api/API_COVERAGE.md, a per-call table of every Moonraker API
endpoint / JSON-RPC method / notification / remote method, with phobos's
implementation status and any difference from Moonraker.

Driven by:
  * the Moonraker baseline (api/api_surface.json): the authoritative call list,
  * phobos --dump-api output: registered names,
  * the curated DELTAS below: known behavioural differences.

Regenerate with:  PYTHONPATH=tools uv run --locked python -m api_scanner table \\
                    --phobos <dump.json>
"""

from __future__ import annotations

import re
from collections import Counter

# Baselines and runtime dumps contain heterogeneous JSON records.
from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    from pathlib import Path

# Status legend.
S_FULL = "✅ Full"
S_NOOP = "🚫 No-op"
S_PARTIAL = "⚠️ Partial"
S_MISSING = "❌ Missing"

# Curated differences from Moonraker. Keyed by exact JSON-RPC method name, by
# endpoint path ("path:/..."), notification ("notify:..."), remote ("remote:..."),
# or component ("component:<name>") as a fallback for a whole component.
# Value: (status, note). Anything not listed defaults to (S_FULL, MATCHES).
MATCHES = "No recorded behavior difference."
DATABASE_ITEM_KEYS = (
    S_PARTIAL,
    "Accepts dotted strings and string-array keys, preserving literal dots in array segments and the request key in responses. Paths are limited to 16 non-empty segments; Moonraker has no explicit segment-count limit.",
)

USER_NOTIFICATION = (
    S_FULL,
    "Sent before the answer to the request; Moonraker sends it 5 ms after.",
)

DELTAS: dict[str, tuple[str, str]] = {
    "server.database.get_item": DATABASE_ITEM_KEYS,
    "server.database.post_item": DATABASE_ITEM_KEYS,
    "server.database.delete_item": DATABASE_ITEM_KEYS,
    "debug.database.get_item": DATABASE_ITEM_KEYS,
    "debug.database.post_item": DATABASE_ITEM_KEYS,
    "debug.database.delete_item": DATABASE_ITEM_KEYS,
    "path:/server/database/item": DATABASE_ITEM_KEYS,
    "path:/debug/database/item": DATABASE_ITEM_KEYS,
    # Agent sessions and bidirectional requests.
    "component:extensions": (
        S_FULL,
        "WebSocket agent registration, bounded bidirectional RPC, owned Klippy methods and agent events are implemented. Disconnect removes registrations and wakes pending callers.",
    ),
    "notify:notify_agent_event": (
        S_FULL,
        "Agent connection, disconnection and custom events are emitted to other connections.",
    ),
    "server.temperature_store": (
        S_FULL,
        "Adds one sample per second when a reading changes or the store is read. If the process is stopped for N seconds, N samples are added where Moonraker's timer adds one.",
    ),
    # Files use checked roots and publish completed replacements atomically.
    "server.files.thumbnails": (
        S_FULL,
        "Extracts embedded PNGs to .thumbs files; metadata and thumbnail_path name downloadable files under the gcodes root.",
    ),
    "path:/server/files/thumbnails": (S_FULL, "See server.files.thumbnails."),
    "server.files.zip": (
        S_PARTIAL,
        "Writes atomic ZIP32 archives with DEFLATE or stored entries. ZIP64 is rejected; source lists are bounded to 4096 files, 1 MiB of retained paths and 65536 examined directory entries. See docs/FILE_MANAGEMENT.md.",
    ),
    "server.announcements.update": (
        S_FULL,
        "Refreshes RSS with conditional requests. Development mode reads <data_path>/development/announcements/<feed>.xml.",
    ),
    "notify:notify_announcement_update": (
        S_FULL,
        "Handler updates schedule an owned notification after 50 ms.",
    ),
    "notify:notify_announcement_dismissed": (
        S_FULL,
        "Dismissal schedules an owned notification after 50 ms.",
    ),
    "component:paneldue": (
        S_FULL,
        "Configured serial I/O, bounded command queues, Klippy state and panel responses are implemented; protocol tests use pseudo-terminals.",
    ),
    "remote:paneldue_beep": (
        S_FULL,
        "Forwards the beep to the configured PanelDue serial worker.",
    ),
    # Deliberate host-safety and optional-runner behavior.
    "machine.reboot": (
        S_NOOP,
        "Deliberate no-op: returns ok without rebooting the host.",
    ),
    "machine.shutdown": (
        S_NOOP,
        "Deliberate no-op: returns ok without shutting down the host.",
    ),
    "remote:reboot_machine": (
        S_NOOP,
        "Host reboot is deliberately disabled; the remote call executes no host action.",
    ),
    "remote:shutdown_machine": (
        S_NOOP,
        "Host shutdown is deliberately disabled; the remote call executes no host action.",
    ),
    "server.restart": (
        S_PARTIAL,
        "Refused with 409 during a print, also a paused one, and with 503 while an update runs; Moonraker restarts then. The process id stays the same.",
    ),
    "server.logs.rollover": (
        S_PARTIAL,
        "Reports a failure for both applications: phobos writes no log file and detects no Klipper service unit.",
    ),
    "path:/server/zeroconf/ssdp": (
        S_PARTIAL,
        "Always 404. phobos does not advertise itself over SSDP or mDNS.",
    ),
    "machine.proc_stats": (
        S_PARTIAL,
        "throttled_state is always null: phobos does not read the Raspberry Pi firmware flags.",
    ),
    "machine.sudo.info": (
        S_PARTIAL,
        "sudo_requested is always false and request_messages is empty: no phobos component asks for the password.",
    ),
    "notify:notify_sudo_alert": (
        S_MISSING,
        "Never sent. Moonraker sends it when its systemd installation check needs the sudo password; phobos has no such check.",
    ),
    "notify:notify_cpu_throttled": (
        S_MISSING,
        "Never sent. Needs the Raspberry Pi firmware flags, see machine.proc_stats.",
    ),
    "notify:notify_user_created": USER_NOTIFICATION,
    "notify:notify_user_deleted": USER_NOTIFICATION,
    "notify:notify_user_logged_out": USER_NOTIFICATION,
    "machine.update.recover": (
        S_PARTIAL,
        "hard resets and cleans the existing repository, where Moonraker clones it again. update_deps is accepted and ignored.",
    ),
    "machine.update.refresh": (S_PARTIAL, "See machine.update.status."),
    "machine.update.system": (
        S_PARTIAL,
        "Package commands require an injected runner. The daemon installs none and refuses them with NoPackageProvider before execution.",
    ),
    "machine.update.full": (
        S_PARTIAL,
        "Runs configured Git and Web/ZIP updates, including managed-service restarts. Package steps require an injected runner and are refused before starting when it is absent. See docs/UPDATES.md.",
    ),
    "machine.update.status": (
        S_PARTIAL,
        "Reads Git and release caches and installed state. GitHub rate-limit fields carry the last release-metadata response headers, null until one runs. Git rollback_version, git_messages and corrupt come from the cached Moonraker record, never from the live repository.",
    ),
    "server.files.metadata": (
        S_PARTIAL,
        "Extracts every Moonraker slicer field, start and end bytes and PNG or JPG thumbnails from the first and last 256 KiB. print_start_time and job_id stay null, file_processors stays empty, QOI thumbnails are skipped and no 32x32 thumbnail is generated. See docs/FILE_MANAGEMENT.md.",
    ),
    "server.files.metascan": (S_PARTIAL, "See server.files.metadata."),
    "component:analysis": (
        S_PARTIAL,
        "The optional daemon runner supports pinned downloads, ready-time configuration and processing on upload or rescan. See docs/ANALYSIS.md for activation and limits.",
    ),
    "component:notifier": (
        S_PARTIAL,
        "Lists configured notifier records. Sending fails with AppriseNotAvailable; Apprise and full Jinja2 are outside scope.",
    ),
    "remote:notify": (
        S_PARTIAL,
        "Resolves configured notifier names, then returns AppriseNotAvailable. Apprise delivery is outside scope.",
    ),
    # Authentication and implementation identity.
    "component:authorization": (
        S_PARTIAL,
        "JWT, oneshot tokens, API keys and trusted IP/CIDR clients are enforced. Configured hostnames use bounded reverse lookup via getent. LDAP is unsupported.",
    ),
    "access.post_user": (
        S_PARTIAL,
        "Creates users with non-empty, dot-free names. Dotted usernames return 400 because dots denote nested DataStore keys; Moonraker can store those names. Names are not rewritten.",
    ),
    "server.info": (
        S_FULL,
        "Reports compatibility API 1.5.0 and phobos software identity by default. These are implementation identity fields, rather than Forge-X's older API/version values. A section for `ldap`, `simplyprint` or `zeroconf`, which phobos does not implement, or of an unknown type is listed in `failed_components` and `warnings`. So is an optional component with a bad option; its endpoints then answer 404. `warnings` holds the first 32 problems of the configuration and a broker that refuses the MQTT connection, and no others.",
    ),
    "machine.system_info": (
        S_PARTIAL,
        "Collects native host information. Python version fields remain a stub; phobos does not claim to run CPython.",
    ),
    "server.spoolman.proxy": (
        S_FULL,
        "HTTP forwarding has a ten-second deadline. V1 preserves upstream status and reason text; v2 uses the JSON message field. Text and depth are validated. WebSocket state tracks connectivity and spool deletion.",
    ),
    "server.spoolman.status": (
        S_FULL,
        "Reports connection state, active spool and pending filament use. Extrusion accounting retains failed reports and retries at sync_rate; the active spool is checked on reconnect.",
    ),
    # Machine providers and peripherals.
    "machine.services.start": (
        S_FULL,
        "Dispatches through the configured provider and allowed-service validation. Systemd/supervisord polling refreshes state; simple/none preserve their fixed-name behavior. See docs/MACHINE.md.",
    ),
    "machine.services.stop": (S_FULL, "See machine.services.start."),
    "machine.services.restart": (S_FULL, "See machine.services.start."),
    "machine.peripherals.usb": (
        S_FULL,
        "Streams vendor, product and class names from the owned usb.ids cache, with built-in OpenMoko/Klipper fallback entries. The daemon starts a bounded, atomic cache download.",
    ),
    "machine.peripherals.video": (
        S_PARTIAL,
        "Enumerates V4L2 formats, discrete resolutions and libcamera pipeline nodes. Libcamera nodes carry no enumerated modes.",
    ),
    "machine.peripherals.canbus": (
        S_PARTIAL,
        "Queries unassigned Klipper/Katapult CAN nodes with a two-second deadline. Unavailable interfaces deliberately return an empty list instead of a missing-device 500.",
    ),
    "notify:notify_service_state_changed": (
        S_FULL,
        "Emitted for successful API actions and changes found by periodic provider polling.",
    ),
    # Native device backends and the bounded template subset.
    "component:power": (
        S_PARTIAL,
        "All 14 upstream device types have adapters. Previously simulated types require explicit activation. Status refresh and device-specific limitations are documented in docs/POWER_BUTTONS.md.",
    ),
    "remote:set_device_power": (
        S_FULL,
        "The internal-only remote method accepts force. Public endpoints cannot bypass the printing lock; failed calls name the resolved state.",
    ),
    "notify:notify_button_event": (
        S_FULL,
        "GPIO button templates emit the configured button name, event fields and auxiliary value, at most once per rendered template.",
    ),
    "component:td1": (
        S_FULL,
        "Owned persistent readers retrieve errors.txt, expose nullable initial readings and UTC scan times, and perform the device settings/reboot handshake. Physical device timing remains unverified.",
    ),
    "component:sensor": (
        S_PARTIAL,
        "Loads parameter/history metadata, replaces readings per message, samples and notifies every second, and records MQTT disconnect errors. Templates implement a bounded subset rather than full Jinja2.",
    ),
    "component:mqtt": (
        S_PARTIAL,
        "Supports MQTT 3.1/3.1.1/5, TLS, reconnect, QoS acknowledgements, temporary subscription cleanup and Klippy status publishing. Credential templates use a bounded subset rather than full Jinja2. See docs/MQTT.md.",
    ),
    "server.webcams.test": (
        S_FULL,
        "Resolves relative URLs against the routed public address, rewrites local wildcard listeners to loopback, and probes only the snapshot URL. DNS and snapshot requests use joined two-second deadlines outside Core.",
    ),
    "component:printer": (
        S_FULL,
        "Proxies requests to Klippy when connected and returns the disconnected error shape otherwise.",
    ),
}


def classify_extra(name: str, remote_names: set[str]) -> str:
    """Classify a phobos JSON-RPC method that isn't in the static baseline list."""
    if name.startswith("machine.timelapse."):
        return "Forge-X timelapse extension"
    last = name.rsplit(".", 1)[-1]
    if name in remote_names or last in remote_names:
        return "Klipper remote method (also exposed as JSON-RPC)"
    if name.startswith("printer."):
        return "Klipper-proxied (is_remote) endpoint"
    return "phobos-internal shim"


def _status_for(keys: list[str], implemented: bool) -> tuple[str, str]:
    if not implemented:
        return (S_MISSING, "Not yet implemented in phobos.")
    for k in keys:
        if k in DELTAS:
            return DELTAS[k]
    return (S_FULL, MATCHES)


# A top-level Zig test as `zig fmt` leaves it: one line, or up to the next `}`
# in the first column.
TEST_BLOCK = re.compile(
    r"^test\b(?:[^\n]*\}$|.*?^\}$)", re.MULTILINE | re.DOTALL
)


def undocumented_unsent(source: Path) -> list[str]:
    """Wire names of notifications that no shipped code sends and DELTAS does
    not mark as different. `source` is phobos's `src` directory.

    The API dump lists every name of `server/notify.zig`, sent or not. A name
    counts as sent when `names.<name>` occurs in another file outside its test
    blocks; `testutil` does not count.
    """
    registry = source / "server" / "notify.zig"
    declared = dict(
        re.findall(
            r'^    pub const (\w+) = "(notify_\w+)";',
            registry.read_text(encoding="utf-8"),
            re.MULTILINE,
        )
    )
    if not declared:
        raise ValueError(f"{registry} declares no notification")
    sent: set[str] = set()
    for path in source.rglob("*.zig"):
        if path == registry or path.is_relative_to(source / "testutil"):
            continue
        shipped = TEST_BLOCK.sub("", path.read_text(encoding="utf-8"))
        sent.update(re.findall(r"\bnames\.(\w+)", shipped))
    return sorted(
        wire
        for name, wire in declared.items()
        if name not in sent
        and DELTAS.get(f"notify:{wire}", (S_FULL, ""))[0] == S_FULL
    )


def _md_escape(s: str) -> str:
    return s.replace("|", "\\|")


def _table(headers: list[str], rows: list[list[str]]) -> str:
    out = [
        "| " + " | ".join(headers) + " |",
        "|" + "|".join("---" for _ in headers) + "|",
    ]
    out.extend("| " + " | ".join(_md_escape(c) for c in r) + " |" for r in rows)
    return "\n".join(out)


def generate(baseline: dict[str, Any], phobos: dict[str, Any]) -> str:
    # phobos-implemented sets
    ph_paths: set[str] = {
        e["path"].rstrip("/") or "/" for e in phobos.get("endpoints", [])
    }
    ph_methods: set[str] = set()
    for m in phobos.get("jsonrpc_methods", []):
        ph_methods.add(m if isinstance(m, str) else m.get("method", ""))
    ph_notifs: set[str] = set()
    for n in phobos.get("notifications", []):
        ph_notifs.add(n if isinstance(n, str) else n.get("name", ""))

    s = baseline.get("summary", {})
    lines: list[str] = []
    lines.append("# phobos API Coverage")
    lines.append("")
    lines.append(
        "Per-call implementation status of every Moonraker API surface element, "
        "with any behavioural difference. **Auto-generated** "
        "(`PYTHONPATH=tools uv run --locked python -m api_scanner table`) from the Moonraker baseline "
        "(`api/api_surface.json`) x phobos `--dump-api` x curated deltas. "
        "Do not hand-edit; update the deltas in `tools/api_scanner/table.py`."
    )
    lines.append("")
    lines.append(
        f"- Moonraker baseline: `{s.get('moonraker_version', '?')}` "
        f"(commit `{str(s.get('moonraker_commit', ''))[:12]}`)."
    )
    lines.append(
        f"- Endpoints: {s.get('endpoint_count', '?')} · "
        f"JSON-RPC methods: {s.get('jsonrpc_method_count', '?')} · "
        f"notifications: {s.get('notification_count', '?')} · "
        f"remote methods: {s.get('remote_method_count', '?')}."
    )
    lines.append("")
    lines.append(
        "Status: ✅ Full (no recorded delta) · ⚠️ Partial (known "
        "behavior differences) · 🚫 No-op (deliberate: accepted, but does nothing) · "
        "❌ Missing. These labels summarize curated differences; name coverage does not prove behavioral conformance."
    )
    lines.append("")

    # --- Endpoints ---------------------------------------------------------
    lines.append("## HTTP endpoints")
    lines.append("")
    rows: list[list[str]] = []
    for e in sorted(baseline.get("endpoints", []), key=lambda x: x["path"]):
        path = e["path"]
        comp = e.get("component", "")
        methods = e.get("jsonrpc_methods", [])
        if path == "<dynamic>":
            # Moonraker's runtime endpoint-registration facility (Klipper-
            # registered endpoints). phobos handles these via the is_remote
            # proxy path, not as a fixed --dump-api route.
            status, note = (
                S_FULL,
                "Dynamic endpoint registration: Klipper-registered endpoints are proxied via the is_remote path, not a fixed route.",
            )
        else:
            impl = (path.rstrip("/") or "/") in ph_paths
            keys = [path, *methods, f"path:{path}", f"component:{comp}"]
            status, note = _status_for(keys, impl)
        rows.append(
            [
                f"`{path}`",
                ", ".join(e.get("request_types", [])),
                ", ".join(e.get("transports", [])),
                comp,
                status,
                note,
            ]
        )
    lines.append(
        _table(["Path", "Verbs", "Transports", "Component", "Status", "Notes"], rows)
    )
    lines.append("")
    count = Counter(row[4] for row in rows)
    lines.append(
        f"_Endpoints: {count[S_FULL]} full, {count[S_PARTIAL]} partial, {count[S_NOOP]} no-op, {count[S_MISSING]} missing._"
    )
    lines.append("")

    # --- JSON-RPC methods --------------------------------------------------
    lines.append("## JSON-RPC methods")
    lines.append("")
    rows = []
    for m in sorted(baseline.get("jsonrpc_methods", []), key=lambda x: x["method"]):
        name = m["method"]
        impl = name in ph_methods
        comp = m.get("component", "")
        keys = [name, f"component:{comp}"]
        status, note = _status_for(keys, impl)
        rows.append([f"`{name}`", comp, status, note])
    lines.append(_table(["Method", "Component", "Status", "Notes"], rows))
    lines.append("")

    # --- Notifications -----------------------------------------------------
    lines.append("## Notifications")
    lines.append("")
    rows = []
    for n in sorted(baseline.get("notifications", []), key=lambda x: x["name"]):
        name = n["name"]
        impl = name in ph_notifs
        keys = [f"notify:{name}", name]
        status, note = _status_for(keys, impl)
        rows.append([f"`{name}`", n.get("component", ""), status, note])
    lines.append(_table(["Notification", "Component", "Status", "Notes"], rows))
    lines.append("")

    # --- phobos methods beyond the static JSON-RPC baseline ----------------
    # Most are Moonraker functionality
    # registered through a different mechanism (Klipper remote methods, or the
    # dynamic is_remote printer.* endpoints), which the static jsonrpc_methods
    # list in the baseline doesn't enumerate. Classify each so the comparison is
    # honest about what is genuinely phobos-only.
    base_methods: set[str] = {m["method"] for m in baseline.get("jsonrpc_methods", [])}
    base_notifs: set[str] = {n["name"] for n in baseline.get("notifications", [])}
    remote_names: set[str] = {
        r.get("name", "") for r in baseline.get("remote_methods", [])
    }

    extra_methods = sorted(m for m in ph_methods if m and m not in base_methods)
    extra_notifs = sorted(n for n in ph_notifs if n and n not in base_notifs)
    if extra_methods or extra_notifs:
        lines.append("## phobos methods/notifications beyond the static baseline")
        lines.append("")
        lines.append(
            "Calls phobos registers that the static baseline lists don't enumerate. "
            "Most are Moonraker functionality registered via remote methods or the "
            "dynamic is_remote path; genuine phobos-only items are marked "
            '"phobos-internal shim".'
        )
        lines.append("")
        if extra_methods:
            lines.append(
                _table(
                    ["JSON-RPC method", "Classification"],
                    [
                        [f"`{m}`", classify_extra(m, remote_names)]
                        for m in extra_methods
                    ],
                )
            )
            lines.append("")
        if extra_notifs:
            lines.append(
                _table(
                    ["Notification", "Classification"],
                    [
                        [
                            f"`{n}`",
                            (
                                "Forge-X timelapse extension"
                                if n == "notify_timelapse_event"
                                else "phobos-internal"
                            ),
                        ]
                        for n in extra_notifs
                    ],
                )
            )
            lines.append("")

    # --- Remote methods ----------------------------------------------------
    rems = baseline.get("remote_methods", [])
    if rems:
        lines.append("## Klipper→Moonraker remote methods")
        lines.append("")
        rows = []
        for r in sorted(rems, key=lambda x: x.get("name", "")):
            name = r.get("name", "")
            keys = [f"remote:{name}", name]
            status, note = _status_for(keys, True)
            rows.append([f"`{name}`", r.get("component", ""), status, note])
        lines.append(_table(["Remote method", "Component", "Status", "Notes"], rows))
        lines.append("")

    return "\n".join(lines) + "\n"
