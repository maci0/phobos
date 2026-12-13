"""Diff two API-surface scans and render a human-readable drift report."""

from __future__ import annotations

from typing import TYPE_CHECKING, Any

if TYPE_CHECKING:
    from collections.abc import Callable

# Fields compared when deciding whether an endpoint "changed".  Source location
# is intentionally excluded so that moving a registration does not register as
# behavioural drift.
_ENDPOINT_CMP_FIELDS = (
    "request_types", "transports", "wrap_result", "content_type",
    "auth_required", "is_remote", "debug_only", "jsonrpc_methods", "multi_verb",
)


def _index(items: list[dict[str, Any]], key: Callable[[dict[str, Any]], str]) \
        -> dict[str, dict[str, Any]]:
    out: dict[str, dict[str, Any]] = {}
    for it in items:
        out[key(it)] = it
    return out


def _endpoint_key(e: dict[str, Any]) -> str:
    return f"{e['path']} [{','.join(e['request_types'])}]"


def _diff_section(
    old_items: list[dict[str, Any]],
    new_items: list[dict[str, Any]],
    key: Callable[[dict[str, Any]], str],
    cmp_fields: tuple[str, ...] = (),
) -> dict[str, list[Any]]:
    old = _index(old_items, key)
    new = _index(new_items, key)
    added = sorted(k for k in new if k not in old)
    removed = sorted(k for k in old if k not in new)
    changed: list[dict[str, Any]] = []
    for k in sorted(set(old) & set(new)):
        if not cmp_fields:
            continue
        diffs = {}
        for f in cmp_fields:
            if old[k].get(f) != new[k].get(f):
                diffs[f] = {"old": old[k].get(f), "new": new[k].get(f)}
        if diffs:
            changed.append({"key": k, "fields": diffs})
    return {"added": added, "removed": removed, "changed": changed}


def diff(baseline: dict[str, Any], current: dict[str, Any]) -> dict[str, Any]:
    """Return a structured diff of two scan objects."""
    return {
        "endpoints": _diff_section(
            baseline["endpoints"], current["endpoints"],
            _endpoint_key, _ENDPOINT_CMP_FIELDS),
        "jsonrpc_methods": _diff_section(
            baseline["jsonrpc_methods"], current["jsonrpc_methods"],
            lambda m: m["method"]),
        "remote_methods": _diff_section(
            baseline["remote_methods"], current["remote_methods"],
            lambda m: m["name"]),
        "notifications": _diff_section(
            baseline["notifications"], current["notifications"],
            lambda n: n["name"]),
        "router_routes": _diff_section(
            baseline.get("router_routes", []), current.get("router_routes", []),
            lambda r: f"{r['kind']}:{r['path']}"),
        "static_handlers": _diff_section(
            baseline["static_handlers"], current["static_handlers"],
            lambda s: f"{s['kind']}:{s['pattern']}"),
    }


def has_drift(d: dict[str, Any]) -> bool:
    for section in d.values():
        if section["added"] or section["removed"] or section["changed"]:
            return True
    return False


def render(d: dict[str, Any]) -> str:
    lines: list[str] = []
    titles = {
        "endpoints": "HTTP/RPC ENDPOINTS",
        "jsonrpc_methods": "JSON-RPC METHODS",
        "remote_methods": "REMOTE METHODS",
        "notifications": "NOTIFICATIONS",
        "router_routes": "ROUTER ROUTES",
        "static_handlers": "STATIC HANDLERS",
    }
    any_drift = False
    for section_key, title in titles.items():
        sec = d[section_key]
        if not (sec["added"] or sec["removed"] or sec["changed"]):
            continue
        any_drift = True
        lines.append(f"== {title} ==")
        lines.extend(f"  ADDED    {k}" for k in sec["added"])
        lines.extend(f"  REMOVED  {k}" for k in sec["removed"])
        for ch in sec["changed"]:
            lines.append(f"  CHANGED  {ch['key']}")
            for fname, fv in ch["fields"].items():
                lines.append(f"             {fname}: {fv['old']!r} -> {fv['new']!r}")
        lines.append("")
    if not any_drift:
        lines.append("No API drift: scan matches baseline.")
    return "\n".join(lines).rstrip() + "\n"
