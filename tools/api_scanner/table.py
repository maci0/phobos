"""Generate docs/api/API_COVERAGE.md, a per-call table of every Moonraker API
endpoint / JSON-RPC method / notification / remote method, with phobos's
implementation status and any difference from Moonraker.

Driven by:
  * the Moonraker baseline (api/api_surface.json): the authoritative call list,
  * phobos --dump-api output: registered names,
  * the curated DELTAS below: known behavioral differences.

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
#
# The website prints each note under the call's name (tools/site/build.py). It
# capitalizes the first letter, drops a backquote at the start or the end, and
# links method names and docs/<NAME>.md. Start a note with an ordinary word.
MATCHES = "No recorded behavior difference."
DATABASE_ITEM_KEYS = (
    S_PARTIAL,
    "The key may be a string with dots or an array of strings. A dot inside an array element stays part of the name, and the answer repeats the key as it was sent. A key has at most 16 parts, none of them empty. Moonraker sets no limit on the number of parts.",
)

DEBUG_DATABASE = "This call works only with `enable_database_debug: true` in `[database]`, and it needs the API key or a trusted address. The namespace `authorized_users` stays closed. Moonraker has this call only when it runs in debug mode, and then for every user."
DEBUG_DATABASE_ITEM = (S_PARTIAL, f"{DEBUG_DATABASE} {DATABASE_ITEM_KEYS[1]}")

# These calls need no login, so Moonraker ignores what it cannot check.
NO_LOGIN_NEEDED = "An expired token in the request, or a proxy that is not trusted, gets 401. Moonraker ignores both here, because this call needs no login."

USER_NOTIFICATION = (
    S_PARTIAL,
    "Sent before the answer to the request. Moonraker sends it 5 ms after.",
)

# Refused for a user who logged in with a password (authorization.isPrivilegedUser).
ADMIN_ONLY = "This call needs the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it."

DELTAS: dict[str, tuple[str, str]] = {
    "server.database.get_item": DATABASE_ITEM_KEYS,
    "server.database.post_item": DATABASE_ITEM_KEYS,
    "server.database.delete_item": DATABASE_ITEM_KEYS,
    "debug.database.get_item": DEBUG_DATABASE_ITEM,
    "debug.database.post_item": DEBUG_DATABASE_ITEM,
    "debug.database.delete_item": DEBUG_DATABASE_ITEM,
    "path:/server/database/item": DATABASE_ITEM_KEYS,
    "path:/debug/database/item": DEBUG_DATABASE_ITEM,
    "debug.database.list": (S_PARTIAL, DEBUG_DATABASE),
    "debug.database.table": (S_PARTIAL, DEBUG_DATABASE),
    # Backups hold every secret of the database.
    "server.database.post_backup": (
        S_PARTIAL,
        f"{ADMIN_ONLY} The name of an existing backup is refused, where Moonraker overwrites the file. After each backup only the 10 newest files are kept, and the answer names the deleted ones. See docs/BACKUP_RESTORE.md.",
    ),
    "server.database.delete_backup": (S_PARTIAL, ADMIN_ONLY),
    "server.database.restore": (
        S_PARTIAL,
        f"{ADMIN_ONLY} The current database is saved as a backup first. Moonraker restarts itself after a restore. phobos does not, so restart it before you use the restored users, webcams and job queue. See docs/BACKUP_RESTORE.md.",
    ),
    "server.database.compact": (S_PARTIAL, ADMIN_ONLY),
    # Agent sessions and bidirectional requests.
    "component:extensions": (
        S_PARTIAL,
        "At most 256 agents, 256 methods and 32 waiting calls. Moonraker sets no limits. Agents register over a WebSocket or the local socket, and calls run in both directions. An agent can offer methods to Klipper and send events. When it disconnects, its methods are removed and callers that still wait for it get an error.",
    ),
    "notify:notify_agent_event": (
        S_FULL,
        "Sent to the other connections when an agent connects, disconnects or sends an event of its own.",
    ),
    "server.temperature_store": (
        S_PARTIAL,
        "The store gets one sample per second. The samples that are due are added when a reading changes or the store is read. After the process was suspended for N seconds, N samples are added, where Moonraker's timer adds one.",
    ),
    # Files use checked roots and publish completed replacements atomically.
    "server.files.thumbnails": (
        S_PARTIAL,
        "The PNG and JPG images in a G-code file are stored in a `.thumbs` folder next to it. The metadata and `thumbnail_path` name files under the `gcodes` root that clients can download. As in server.files.metadata, QOI thumbnails are skipped and no 32x32 thumbnail is generated.",
    ),
    "path:/server/files/thumbnails": (S_PARTIAL, "See server.files.thumbnails."),
    "server.files.zip": (
        S_PARTIAL,
        "The archive is a ZIP32 file with DEFLATE or stored entries, and it appears only when it is complete. ZIP64 is refused. An archive can have at most 4096 files and 1 MiB of path names, and phobos examines at most 65536 directory entries for it. See docs/FILE_MANAGEMENT.md.",
    ),
    "server.announcements.update": (
        S_FULL,
        "Loads the RSS feeds again. The requests are conditional, so an unchanged feed is not sent a second time. In development mode a feed is read from `<data_path>/development/announcements/<feed>.xml`.",
    ),
    "notify:notify_announcement_update": (
        S_FULL,
        "Sent 50 ms after a request that updated the announcements.",
    ),
    "notify:notify_announcement_dismissed": (
        S_FULL,
        "Sent 50 ms after an announcement was dismissed.",
    ),
    "component:paneldue": (
        S_FULL,
        "The serial connection, the command queues with a fixed length, the state of Klippy and the answers to the panel are implemented. The protocol tests use pseudo-terminals.",
    ),
    "remote:paneldue_beep": (
        S_FULL,
        "Passes the beep on to the PanelDue at the configured serial port.",
    ),
    # Deliberate host-safety and optional-runner behavior.
    "machine.reboot": (
        S_NOOP,
        "This is deliberate. The answer is `ok`, but the host does not reboot.",
    ),
    "machine.shutdown": (
        S_NOOP,
        "This is deliberate. The answer is `ok`, but the host does not shut down.",
    ),
    "remote:reboot_machine": (
        S_NOOP,
        "This is deliberate. Klipper can call the method, but the host does not reboot.",
    ),
    "remote:shutdown_machine": (
        S_NOOP,
        "This is deliberate. Klipper can call the method, but the host does not shut down.",
    ),
    "server.restart": (
        S_PARTIAL,
        "Refused with 409 during a print, also while it is paused, and with 503 while an update runs. Moonraker restarts in these cases. The process id stays the same after a restart.",
    ),
    "server.logs.rollover": (
        S_PARTIAL,
        "Reports a failure for both applications, because phobos writes no log file and detects no Klipper service unit.",
    ),
    "path:/server/zeroconf/ssdp": (
        S_PARTIAL,
        "Always answers 404, because phobos does not advertise itself over SSDP or mDNS.",
    ),
    "machine.proc_stats": (
        S_PARTIAL,
        "The field `throttled_state` is always null, because phobos does not read the Raspberry Pi firmware flags.",
    ),
    "machine.sudo.info": (
        S_PARTIAL,
        "The field `sudo_requested` is always false and `request_messages` is always empty, because no phobos component asks for the password. With `check_access`, the call needs the API key or a trusted address. A user who only logged in gets 403.",
    ),
    "machine.sudo.password": (S_PARTIAL, ADMIN_ONLY),
    "notify:notify_sudo_alert": (
        S_MISSING,
        "Never sent. Moonraker sends it when the check of its systemd installation needs the sudo password. phobos has no such check.",
    ),
    "notify:notify_cpu_throttled": (
        S_MISSING,
        "Never sent, because phobos does not read the Raspberry Pi firmware flags. See machine.proc_stats.",
    ),
    "notify:notify_user_created": USER_NOTIFICATION,
    "notify:notify_user_deleted": USER_NOTIFICATION,
    "notify:notify_user_logged_out": USER_NOTIFICATION,
    "machine.update.recover": (
        S_PARTIAL,
        "With `hard`, phobos resets and cleans the existing repository. Moonraker clones it again. The parameter `update_deps` is accepted and ignored.",
    ),
    "machine.update.refresh": (S_PARTIAL, "See machine.update.status."),
    "machine.update.system": (
        S_PARTIAL,
        "Refused with the error `NoPackageProvider`, because the phobos daemon does not run a package manager. Only a program that embeds phobos can add the runner that this call needs.",
    ),
    "machine.update.full": (
        S_PARTIAL,
        "Updates the configured Git, web and ZIP sources and restarts their services. The daemon cannot install packages. If a source needs that, the whole call is refused before it starts. The system packages are such a source, unless `[update_manager]` has `enable_system_updates: false`. See docs/UPDATES.md.",
    ),
    "machine.update.status": (
        S_PARTIAL,
        "Combines what is installed with the cached state of the Git and release sources. The GitHub limits come from the last answer to a request for release data, and are null until there was one. For Git sources, `git_messages` and `corrupt` come from the record that Moonraker cached, never from the repository. So does `rollback_version`, until phobos has updated the source itself.",
    ),
    "server.files.metadata": (
        S_PARTIAL,
        "Gives every slicer field that Moonraker gives, the start and end bytes, and the PNG or JPG thumbnails. phobos reads the first and the last 256 KiB of the file, and up to 1 MiB at the start if a thumbnail needs it. Moonraker reads 1 MiB at each end. QOI thumbnails are skipped, no 32x32 thumbnail is generated, and `file_processors` is always empty. See docs/FILE_MANAGEMENT.md.",
    ),
    "server.files.metascan": (S_PARTIAL, "See server.files.metadata."),
    "component:analysis": (
        S_PARTIAL,
        "The estimator is off until the configuration enables it. phobos can then download a pinned version, write its configuration when Klipper is ready, and process files on upload or rescan. See docs/ANALYSIS.md for the setup and the limits.",
    ),
    "component:notifier": (
        S_PARTIAL,
        "Lists the configured notifiers, but cannot send. A test fails with `AppriseNotAvailable`. Apprise and full Jinja2 templates are out of scope.",
    ),
    "remote:notify": (
        S_PARTIAL,
        "Finds the configured notifier by its name and then fails with `AppriseNotAvailable`. Sending through Apprise is out of scope.",
    ),
    # Authentication and implementation identity.
    "component:authorization": (
        S_PARTIAL,
        "Tokens from a login, one-time tokens, the API key and trusted addresses are checked. LDAP is not supported. A host name in `trusted_clients` is compared with the result of a reverse lookup through `getent`, which has a time limit.",
    ),
    "access.login": (
        S_PARTIAL,
        f"LDAP is not supported. An unknown user gets the same error as a wrong password. Ten failures within five minutes block the user name or the address for that time with 429, also without `max_login_attempts`. {NO_LOGIN_NEEDED}",
    ),
    "access.info": (S_PARTIAL, f"{NO_LOGIN_NEEDED} LDAP is not supported."),
    "access.refresh_jwt": (S_PARTIAL, f"{NO_LOGIN_NEEDED} LDAP is not supported."),
    # The bare path comes before the methods: GET has no restriction.
    "/access/user": (
        S_PARTIAL,
        "POST and DELETE need the API key or a trusted address. A user who only logged in gets 403, where Moonraker allows it. The name of a new user must not be empty or contain a dot. A name with a dot gets 400, because dots separate nested keys in phobos's database. Moonraker can store such names. phobos never changes a name.",
    ),
    "access.post_user": (
        S_PARTIAL,
        f"{ADMIN_ONLY} The name must not be empty or contain a dot. A name with a dot gets 400, because dots separate nested keys in phobos's database. Moonraker can store such names. phobos never changes a name.",
    ),
    "access.delete_user": (S_PARTIAL, ADMIN_ONLY),
    "access.users.list": (S_PARTIAL, ADMIN_ONLY),
    "access.get_api_key": (S_PARTIAL, ADMIN_ONLY),
    "access.post_api_key": (S_PARTIAL, ADMIN_ONLY),
    "server.info": (
        S_PARTIAL,
        "By default the answer names phobos as the software and 1.5.0 as the API version. Forge-X reports older values. A section for `ldap`, `simplyprint` or `zeroconf`, which phobos does not implement, or of an unknown type is listed in `failed_components` and `warnings`. So is an optional component with a bad option, and its endpoints answer 404. `warnings` holds the first 32 problems of the configuration and a broker that refuses the MQTT connection, and nothing else.",
    ),
    "server.config": (
        S_PARTIAL,
        "Passwords, tokens and keys are shown as `********`, also in `orig`. phobos finds them by the name of the option, and in URLs by their place. Moonraker shows the plain values. In a list with one entry per line, phobos also accepts commas between the entries.",
    ),
    "server.connection.identify": (
        S_PARTIAL,
        "A connection that lost its user through a logout may identify again. Moonraker refuses that. In every other case both refuse a second call on the same connection.",
    ),
    "machine.system_info": (
        S_PARTIAL,
        "Describes the host. The Python version fields are placeholders, because phobos does not run on Python.",
    ),
    "server.spoolman.proxy": (
        S_FULL,
        "A request to Spoolman ends after ten seconds. The first response format passes on Spoolman's status and reason text. With `use_v2_response`, the text comes from the `message` field of its JSON. The text and the nesting depth of an answer are checked. A WebSocket to Spoolman shows whether it can be reached and whether a spool was deleted.",
    ),
    "server.spoolman.status": (
        S_FULL,
        "Gives the connection state, the active spool and the filament use that is not reported yet. A failed report is kept and sent again at `sync_rate`, unless Spoolman may have counted it. After a reconnect, phobos checks that the active spool still exists.",
    ),
    # Machine providers and peripherals.
    "machine.services.start": (
        S_FULL,
        "Works only for allowed services and uses the configured provider. With systemd and supervisord, phobos polls the state of the services. The providers `simple` and `none` know only fixed names. See docs/MACHINE.md.",
    ),
    "machine.services.stop": (S_FULL, "See machine.services.start."),
    "machine.services.restart": (S_FULL, "See machine.services.start."),
    "machine.peripherals.usb": (
        S_FULL,
        "Takes the names of vendors, products and classes from a cached `usb.ids` file, with built-in entries for OpenMoko and Klipper devices. The daemon downloads the file with a time and size limit, and uses it only when it is complete.",
    ),
    "machine.peripherals.video": (
        S_PARTIAL,
        "Lists the formats and the fixed resolutions of V4L2 devices, and the libcamera pipeline nodes. The libcamera nodes have no modes.",
    ),
    "machine.peripherals.canbus": (
        S_PARTIAL,
        "Asks for Klipper and Katapult nodes without an id for two seconds. If the interface is not available, the answer is an empty list. Moonraker answers 500 then.",
    ),
    "notify:notify_service_state_changed": (
        S_FULL,
        "Sent after a service call succeeded, and when phobos finds a change while it polls the provider.",
    ),
    # Native device backends and the bounded template subset.
    "component:power": (
        S_PARTIAL,
        "All 14 device types of Moonraker work. Ten of them, which older versions only simulated, switch nothing until their section has `enable_native_driver: true`. See docs/POWER_BUTTONS.md for these types, for how the state is read, and for the limits of each device.",
    ),
    "remote:set_device_power": (
        S_FULL,
        "Accepts `force`, which also switches a device that is locked during a print. The public calls cannot do that. If a call fails, the error names the state it tried to set, also for `toggle`.",
    ),
    "notify:notify_button_event": (
        S_FULL,
        "Sent when the template of a GPIO button asks for it, at most once per run. It has the button's name, the fields of the event and the extra value.",
    ),
    "component:td1": (
        S_FULL,
        "Each device keeps its connection. phobos reads `errors.txt` from it, gives null until the first reading and scan times in UTC, and runs the exchange that changes the device's settings and restarts it. The timing was not checked on a real device.",
    ),
    "component:sensor": (
        S_PARTIAL,
        "Loads the settings for parameters and history, replaces the readings with each message, samples and notifies every second, and records an error when MQTT disconnects. The templates support a part of Jinja2, with limits.",
    ),
    "component:mqtt": (
        S_PARTIAL,
        "Supports MQTT 3.1, 3.1.1 and 5, TLS, reconnects, QoS acknowledgements, temporary subscriptions that are cleaned up, and Klippy status messages. An API request over MQTT runs only if the call needs no login. The templates for the credentials support a part of Jinja2, with limits. See docs/MQTT.md.",
    ),
    "server.webcams.test": (
        S_FULL,
        "Completes a relative URL with the public address of the host. A local web server that listens on all interfaces is asked over loopback. Only the snapshot URL is tested. The DNS lookup and the snapshot request may take two seconds each, and other requests do not wait for them.",
    ),
    "server.webcams.post_item": (
        S_PARTIAL,
        "The rotation must be 0, 90, 180 or 270. Moonraker checks this only for a new webcam. phobos also checks it when an existing webcam is changed.",
    ),
    # Reading the state of a strip has no recorded difference.
    **dict.fromkeys(
        (
            "machine.wled.on",
            "machine.wled.off",
            "machine.wled.toggle",
            "machine.wled.post_strip",
        ),
        (
            S_PARTIAL,
            "If a strip with an HTTP address does not take the command, the answer is an error with the reason. Moonraker answers as if the strip had switched.",
        ),
    ),
    "component:printer": (
        S_FULL,
        "Passes requests on to Klippy while it is connected, and gives the error for a missing connection otherwise.",
    ),
}


# Registered with the INTERNAL transport only (src/app.zig, src/components/power.zig).
_KLIPPER_ONLY = frozenset({"paneldue_beep", "set_device_power"})


def classify_extra(name: str, remote_names: set[str]) -> str:
    """Classify a phobos JSON-RPC method that isn't in the static baseline list."""
    if name.startswith("machine.timelapse."):
        return "Forge-X timelapse extension"
    last = name.rsplit(".", 1)[-1]
    if name in _KLIPPER_ONLY:
        return "Klipper remote method (clients cannot call it)"
    if name in remote_names or last in remote_names:
        return "Klipper remote method (also exposed as JSON-RPC)"
    if name == "printer.emergency_stop":
        return "Klipper-proxied (is_remote) endpoint. Over HTTP it accepts only POST, where Moonraker also accepts GET."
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
TEST_BLOCK = re.compile(r"^test\b(?:[^\n]*\}$|.*?^\}$)", re.MULTILINE | re.DOTALL)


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
        if name not in sent and DELTAS.get(f"notify:{wire}", (S_FULL, ""))[0] == S_FULL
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
        "What phobos implements of each call in Moonraker's API, and where the two "
        "behave differently. This file is generated from the Moonraker baseline "
        "(`api/api_surface.json`), the output of `phobos --dump-api` and the reviewed "
        "notes. Do not edit it by hand. Change the notes in "
        "`tools/api_scanner/table.py` and run "
        "`PYTHONPATH=tools uv run --locked python -m api_scanner table`."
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
    lines.append(f"- {S_FULL}: no difference is recorded.")
    lines.append(f"- {S_PARTIAL}: phobos behaves differently, as the note says.")
    lines.append(f"- {S_NOOP}: phobos accepts the call and deliberately does nothing.")
    lines.append(f"- {S_MISSING}: phobos does not have the call or never sends it.")
    lines.append("")
    lines.append(
        "The statuses summarize the reviewed differences. That a name is registered "
        "does not prove that the call behaves as in Moonraker."
    )
    lines.append("")
    lines.append(
        "One difference applies to every call and has no note of its own: phobos refuses a "
        "number or a list as the value of a text parameter, where Moonraker turns it into "
        "text."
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
            # Places where Moonraker registers a path that only exists at run
            # time: for each endpoint that Klipper names (is_remote), and in the
            # general function that its own components call.
            status, note = (
                (
                    S_PARTIAL,
                    "Dynamic endpoint registration: Moonraker adds a route for each endpoint that Klipper names when it connects. phobos does the same for at most 128 of them, and has fixed routes for the usual ones, such as `/printer/info` and `/printer/objects/query`. Before Klipper connects, these answer 503, where Moonraker answers 404. `/printer/emergency_stop` accepts only POST, where Moonraker also accepts GET.",
                )
                if e.get("is_remote")
                else (
                    S_FULL,
                    "Dynamic endpoint registration: the function that Moonraker's components call to add a route. It is no endpoint of its own.",
                )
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
    lines.append(
        "Some routes are not in Moonraker's list of endpoints. They differ as follows:"
    )
    lines.append("")
    lines.append(
        "- `/server/redirect` always answers 400. Moonraker redirects to the given URL "
        "if it matches `cors_domains`, or if that option is set and the URL has the "
        "address of a trusted client."
    )
    lines.append(
        "- PNG and JPG images below `/server/files/` need the same login as other files. "
        "Moonraker sends them without one."
    )
    lines.append(
        "- An uploaded `.ufp` file is stored as it is. Moonraker unpacks its G-code."
    )
    lines.append(
        "- `OPTIONS` answers 204 on every path. Moonraker does so only for known paths "
        "and allowed origins."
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
            "phobos registers these names, and the lists of the static baseline do not "
            "have them. Most belong to Moonraker functions that are registered as remote "
            "methods, or that Klipper registers at run time (is_remote). Names that "
            'exist only in phobos are marked "phobos-internal shim".'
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
