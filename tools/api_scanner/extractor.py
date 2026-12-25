"""Find the API registrations in Moonraker's Python source with tree-sitter.

This module collects the registrations of endpoints, JSON-RPC methods, remote
methods, static and upload handlers, and notifications. It uses tree-sitter
(tree-sitter-python), so the layout of the source does not matter and Moonraker
is not imported. The TypeScript scanner next to it also uses tree-sitter; for
that reason this one does not use :mod:`ast` from the standard library.

An argument that is not a literal is recorded as ``"<dynamic>"``. It does not
raise an error, so the scan also works on source whose values are known only at
run time.
"""

from __future__ import annotations

import os
from dataclasses import dataclass, field
from typing import Any

import tree_sitter as ts
import tree_sitter_python as tspy

_LANGUAGE = ts.Language(tspy.language())
_PARSER = ts.Parser(_LANGUAGE)

DYNAMIC = "<dynamic>"


@dataclass
class Endpoint:
    path: str
    request_types: list[str]
    transports: list[str]
    wrap_result: bool | str | None
    content_type: str | None
    # A bool, None (from _bool_kw), or DYNAMIC when there is an `auth=` argument
    # that is not a literal bool (see _handle_register_endpoint).
    auth_required: bool | str | None
    is_remote: bool
    debug_only: bool
    component: str
    source: str
    jsonrpc_methods: list[str] = field(default_factory=list)
    multi_verb: bool = False

    def to_dict(self) -> dict[str, Any]:
        return {
            "path": self.path,
            "request_types": self.request_types,
            "transports": self.transports,
            "wrap_result": self.wrap_result,
            "content_type": self.content_type,
            "auth_required": self.auth_required,
            "is_remote": self.is_remote,
            "debug_only": self.debug_only,
            "component": self.component,
            "source": self.source,
            "jsonrpc_methods": self.jsonrpc_methods,
            "multi_verb": self.multi_verb,
        }


@dataclass
class RemoteMethod:
    name: str
    component: str
    source: str

    def to_dict(self) -> dict[str, Any]:
        return {"name": self.name, "component": self.component,
                "source": self.source}


@dataclass
class StaticHandler:
    kind: str  # "static" | "upload"
    pattern: str
    component: str
    source: str

    def to_dict(self) -> dict[str, Any]:
        return {"kind": self.kind, "pattern": self.pattern,
                "component": self.component, "source": self.source}


@dataclass
class Notification:
    name: str  # the wire name, e.g. "notify_status_update"
    event_name: str | None
    component: str
    source: str

    def to_dict(self) -> dict[str, Any]:
        return {"name": self.name, "event_name": self.event_name,
                "component": self.component, "source": self.source}


@dataclass
class RouterRoute:
    kind: str   # "router_route" | "websocket_route"
    path: str
    handler: str
    component: str
    source: str

    def to_dict(self) -> dict[str, Any]:
        return {"kind": self.kind, "path": self.path, "handler": self.handler,
                "component": self.component, "source": self.source}


def component_from_path(path: str, source_root: str) -> str:
    """Derive a component name from a file path.

    ``components/file_manager/file_manager.py`` -> ``file_manager``
    ``components/machine.py``                   -> ``machine``
    ``server.py``                               -> ``server``
    """
    rel = os.path.relpath(path, source_root)
    # Split at both separators. A path with '/' on Windows, or with '\\' on a
    # POSIX host, must not end up as one single component.
    parts = [p for p in rel.replace("\\", "/").split("/") if p not in ("", ".")]
    if parts and parts[0] == "components":
        parts = parts[1:]
    if not parts:
        return os.path.splitext(os.path.basename(path))[0]
    # A component in its own directory (file_manager/file_manager.py) has the name
    # of the directory. A single module has the name of its file.
    if len(parts) >= 2:
        return parts[0]
    return os.path.splitext(parts[0])[0]


# --- node helpers ----------------------------------------------------------
# The syntax tree of tree-sitter also contains commas, parentheses and ``=``. The
# helpers below skip these and look at the ``type`` of the nodes.

def _text(node: ts.Node) -> str:
    text = node.text
    assert text is not None
    return text.decode("utf-8")


def _decode_string(node: ts.Node) -> str | None:
    """Return the value of a ``string`` node, or None if it is not a plain ``str``.

    That is the case for bytes and for strings with a substitution. In a raw
    string (prefix ``r``) escapes stay as they are.
    """
    prefix = ""
    out = ""
    for child in node.children:
        if child.type == "string_start":
            prefix = _text(child).rstrip("'\"").lower()
        elif child.type == "string_content":
            out += _text(child) if "r" in prefix else _content_text(child)
        elif child.type == "interpolation":
            # An f-string with a substitution is not a plain literal.
            return None
    if "b" in prefix:
        return None
    return out


def _content_text(node: ts.Node) -> str:
    """Return the text of a ``string_content`` node with its escapes decoded."""
    raw = node.text
    assert raw is not None
    out = ""
    pos = 0
    for child in node.children:
        if child.type == "escape_sequence":
            start = child.start_byte - node.start_byte
            out += raw[pos:start].decode("utf-8") + _unescape(_text(child))
            pos = child.end_byte - node.start_byte
    return out + raw[pos:].decode("utf-8")


def _unescape(escape: str) -> str:
    """Decode one ``escape_sequence`` token (such as ``\\n``) as Python does.

    An unknown escape stays as it is.
    """
    try:
        return escape.encode("ascii").decode("unicode_escape")
    except UnicodeError:
        return escape


def _string_value(node: ts.Node) -> str:
    """Return the text of a string node as far as the source shows it.

    A plain ``str`` literal gives its value. An f-string gives the literal text
    after its last substitution, so ``f"{prefix}/server/redirect"`` becomes
    ``/server/redirect``. Without such text the result is DYNAMIC. Literals next
    to each other are joined.
    """
    if node.type == "string":
        if _has_interpolation(node):
            return _fstring_suffix(node)
        val = _decode_string(node)
        return val if val is not None else DYNAMIC
    if node.type == "concatenated_string":
        out = ""
        for child in node.named_children:
            part = _string_value(child)
            if part == DYNAMIC:
                return DYNAMIC
            out += part
        return out
    return DYNAMIC


def _has_interpolation(node: ts.Node) -> bool:
    return any(c.type == "interpolation" for c in node.children)


def _fstring_suffix(node: ts.Node) -> str:
    """Return the literal text after the last substitution of an f-string."""
    suffix = ""
    for child in node.children:
        if child.type == "string_content":
            suffix += _content_text(child)
        elif child.type == "interpolation":
            suffix = ""  # start again after a substitution
    return suffix or DYNAMIC


def _flag_names(node: ts.Node) -> list[str]:
    """Return the names of flags, given as an enum or as a list of strings.

    ``RequestType.GET | RequestType.POST`` gives ``["GET", "POST"]``. Older
    Moonraker versions use the list. An unknown operand is recorded as DYNAMIC.
    """
    names: list[str] = []

    def visit(n: ts.Node) -> None:
        if n.type == "binary_operator":
            op = n.child_by_field_name("operator")
            left = n.child_by_field_name("left")
            right = n.child_by_field_name("right")
            if op is not None and _text(op) == "|" and left and right:
                visit(left)
                visit(right)
            else:
                names.append(DYNAMIC)
        elif n.type == "attribute":
            attr = n.child_by_field_name("attribute")
            # X.NAME gives NAME. X is not checked, because it can be an alias.
            names.append(_text(attr) if attr is not None else DYNAMIC)
        elif n.type == "list":
            for child in n.named_children:
                if child.type == "comment":
                    continue
                value = _decode_string(child) if child.type == "string" else None
                names.append(value.upper() if value else DYNAMIC)
        elif n.type == "parenthesized_expression":
            inner = list(n.named_children)
            if len(inner) == 1:
                visit(inner[0])
            else:
                names.append(DYNAMIC)
        elif n.type == "call":
            # RequestType.all() means all HTTP verbs. Such an endpoint has more
            # than one, so the last part of its JSON-RPC names starts with get_,
            # post_ or delete_. RequestType in Moonraker has exactly GET, POST and
            # DELETE.
            fn = n.child_by_field_name("function")
            meth = fn.child_by_field_name("attribute") if fn is not None and fn.type == "attribute" else None
            if meth is not None and _text(meth) == "all":
                names.extend(["GET", "POST", "DELETE"])
            else:
                names.append(DYNAMIC)
        else:
            names.append(DYNAMIC)

    visit(node)
    return list(dict.fromkeys(names))


def _bool_value(node: ts.Node | None) -> Any:
    """Return the value of a ``True`` or ``False`` node, else DYNAMIC or None."""
    if node is None:
        return None
    if node.type == "true":
        return True
    if node.type == "false":
        return False
    return DYNAMIC


def derive_rpc_methods(
    path: str, request_types: list[str], transports: list[str], is_remote: bool
) -> tuple[list[str], bool]:
    """Return the RPC method names of an endpoint, and whether it is multi-verb.

    The names follow the rules of ``APIDefinition.create`` in Moonraker's
    ``common.py``. An endpoint is multi-verb when it has more than one HTTP verb.
    The last part of its method names then starts with the verb.
    """
    if is_remote:
        # Remote endpoints are below /printer and accept GET and POST. The RPC
        # method is the HTTP path with dots.
        if path == DYNAMIC:
            return [DYNAMIC], False
        http_path = "/printer/" + path.strip("/")
        return [http_path[1:].replace("/", ".")], False

    if path == DYNAMIC:
        return [DYNAMIC], len(request_types) > 1

    # An endpoint for HTTP only has no RPC methods.
    norm_transports = [t for t in transports if t != DYNAMIC]
    if norm_transports and all(t == "HTTP" for t in norm_transports):
        return [], False

    name_parts = path.strip("/").split("/")
    concrete_verbs = [r for r in request_types if r != DYNAMIC]
    multi_verb = len(request_types) > 1
    if multi_verb:
        # Put the verbs in the order of Moonraker's enum, so that POST | GET
        # gives the same list as GET | POST.
        verb_order = {"GET": 0, "POST": 1, "DELETE": 2}
        concrete_verbs = sorted(
            concrete_verbs, key=lambda v: verb_order.get(v, 99))
        methods: list[str] = []
        for rtype in concrete_verbs:
            func_name = rtype.lower() + "_" + name_parts[-1]
            methods.append(".".join([*name_parts[:-1], func_name]))
        if not methods:
            return [".".join(name_parts)], True
        return methods, True
    return [".".join(name_parts)], False


def _call_args(call: ts.Node) -> list[ts.Node]:
    """Return the positional arguments of a ``call``."""
    arglist = call.child_by_field_name("arguments")
    if arglist is None:
        return []
    args: list[ts.Node] = []
    for child in arglist.named_children:
        if child.type in ("keyword_argument", "comment"):
            continue
        args.append(child)
    return args


def _kw(call: ts.Node, name: str) -> ts.Node | None:
    arglist = call.child_by_field_name("arguments")
    if arglist is None:
        return None
    for child in arglist.named_children:
        if child.type != "keyword_argument":
            continue
        key = child.child_by_field_name("name")
        if key is not None and _text(key) == name:
            return child.child_by_field_name("value")
    return None


def _bool_kw(call: ts.Node, name: str, default: Any) -> Any:
    node = _kw(call, name)
    if node is None:
        return default
    val = _bool_value(node)
    if isinstance(val, bool):
        return val
    return DYNAMIC


def _attr_name(node: ts.Node) -> str | None:
    """Return the last name of a call target: ``c`` for ``a.b.c``."""
    if node.type == "attribute":
        attr = node.child_by_field_name("attribute")
        return _text(attr) if attr is not None else None
    return None


class _Visitor:
    """Go through the syntax tree and collect the API records."""

    def __init__(self, path: str, source_root: str, str_consts: dict[str, str]):
        self.path = path
        self.source_root = source_root
        self.component = component_from_path(path, source_root)
        self.str_consts = str_consts
        self.endpoints: list[Endpoint] = []
        self.remote_methods: list[RemoteMethod] = []
        self.static_handlers: list[StaticHandler] = []
        self.notifications: list[Notification] = []
        self.router_routes: list[RouterRoute] = []
        # The Node.id of every add_handler call that was already handled with its
        # for loop. Without this, visiting the call would add a second entry,
        # <dynamic>. Python's id() does not work here, because each access to a
        # child creates a new object.
        self._handled_call_ids: set[int] = set()

    # -- traversal ----------------------------------------------------------
    def visit(self, node: ts.Node) -> None:
        node_type = node.type
        if node_type == "call":
            self._visit_call(node)
        elif node_type == "for_statement":
            self._try_unpack_router_for_loop(node)
        elif node_type == "string":
            self._visit_string(node)
        for child in node.children:
            self.visit(child)

    def _src(self, node: ts.Node) -> str:
        rel = os.path.relpath(self.path, self.source_root)
        # Always write paths with '/', so that the output is equal on every host.
        rel = rel.replace(os.sep, "/")
        return f"{rel}:{node.start_point[0] + 1}"

    def _resolve_str(self, node: ts.Node) -> str:
        """Return the value of a string or of a string constant of the module."""
        if node.type == "identifier":
            return self.str_consts.get(_text(node), DYNAMIC)
        return _string_value(node)

    def _visit_call(self, node: ts.Node) -> None:
        func = node.child_by_field_name("function")
        attr = _attr_name(func) if func is not None else None

        if attr == "register_endpoint":
            self._handle_register_endpoint(node, debug_only=False)
        elif attr == "register_debug_endpoint":
            self._handle_register_endpoint(node, debug_only=True)
        elif attr == "register_remote_method":
            self._handle_remote_method(node)
        elif attr == "register_static_file_handler":
            self._handle_static(node, "static")
        elif attr == "register_upload_handler":
            self._handle_static(node, "upload")
        elif attr == "register_notification":
            self._handle_notification(node)
        elif attr == "send_notification":
            self._handle_send_notification(node)
        elif attr == "add_handler":
            if node.id not in self._handled_call_ids:
                self._handle_add_handler(node)
        elif attr == "register_websocket_handler":
            self._handle_websocket_handler(node)

    def _try_unpack_router_for_loop(self, node: ts.Node) -> None:
        """Read the routes that Moonraker registers in a loop.

        The loop is ``for (ptrn, hdlr) in (...): router.add_handler(ptrn, hdlr, ...)``.
        Each pair of the tuple becomes one route.
        """
        target = node.child_by_field_name("left")
        iterable = node.child_by_field_name("right")
        body = node.child_by_field_name("body")
        if target is None or iterable is None or body is None:
            return

        # The loop must have two variables.
        if target.type != "tuple_pattern":
            return
        target_names = [c for c in target.named_children if c.type == "identifier"]
        if len(target_names) != 2:
            return
        ptrn_var = _text(target_names[0])
        hdlr_var = _text(target_names[1])

        # It must go over a tuple of pairs.
        if iterable.type != "tuple":
            return
        pairs = [c for c in iterable.named_children if c.type == "tuple"]

        # The body must have exactly one add_handler call with these variables.
        body_calls = [
            c for c in _statement_calls(body)
            if ((function := c.child_by_field_name("function")) is not None and
                _attr_name(function) == "add_handler")
        ]
        if len(body_calls) != 1:
            return
        call = body_calls[0]
        args = _call_args(call)
        if len(args) < 2:
            return
        arg0, arg1 = args[0], args[1]
        if not (arg0.type == "identifier" and _text(arg0) == ptrn_var):
            return
        if not (arg1.type == "identifier" and _text(arg1) == hdlr_var):
            return

        # The visit of this call must skip it.
        self._handled_call_ids.add(call.id)

        # One route for each (path, handler) pair.
        for pair in pairs:
            elts = pair.named_children
            if len(elts) != 2:
                continue
            self._append_router_route("router_route", elts[0], elts[1], call)

    def _visit_string(self, node: ts.Node) -> None:
        # Some notifications are sent without register_notification or
        # send_notification. Their name is written in the source, such as the one
        # for the printer status ('method': "notify_status_update" in common.py).
        if _has_interpolation(node):
            return
        val = _decode_string(node)
        if isinstance(val, str) and val.startswith("notify_") and len(val) > 7:
            self.notifications.append(Notification(
                name=val, event_name=None, component=self.component,
                source=self._src(node)))

    # -- endpoint -----------------------------------------------------------
    def _handle_register_endpoint(self, node: ts.Node, debug_only: bool) -> None:
        args = _call_args(node)
        # The arguments are: endpoint, request_types, callback, [transports].
        path = self._resolve_str(args[0]) if len(args) >= 1 else DYNAMIC

        request_types: list[str] = []
        if len(args) >= 2:
            request_types = _flag_names(args[1])

        transports_node: ts.Node | None = None
        if len(args) >= 4:
            transports_node = args[3]
        kw_transports = _kw(node, "transports")
        if kw_transports is not None:
            transports_node = kw_transports
        if transports_node is not None:
            transports = _flag_names(transports_node)
        else:
            # The default is TransportType.all().
            transports = ["HTTP", "WEBSOCKET", "INTERNAL"]

        wrap_result = _bool_kw(node, "wrap_result", default=True)
        content_type_node = _kw(node, "content_type")
        content_type = (
            self._resolve_str(content_type_node) if content_type_node is not None else None
        )

        auth_required = _bool_kw(node, "auth_required", default=True)
        auth_alt = _kw(node, "auth")
        if auth_alt is not None:
            v = _bool_value(auth_alt)
            auth_required = v if isinstance(v, bool) else DYNAMIC

        is_remote = _bool_kw(node, "is_remote", default=False)
        is_remote_b = bool(is_remote) if is_remote != DYNAMIC else False

        rpc_methods, multi_verb = derive_rpc_methods(
            path, request_types, transports, is_remote_b,
        )

        self.endpoints.append(Endpoint(
            path=path,
            request_types=request_types,
            transports=transports,
            wrap_result=wrap_result,
            content_type=content_type,
            auth_required=auth_required,
            is_remote=is_remote_b,
            debug_only=debug_only,
            component=self.component,
            source=self._src(node),
            jsonrpc_methods=rpc_methods,
            multi_verb=multi_verb,
        ))

    # -- remote method ------------------------------------------------------
    def _handle_remote_method(self, node: ts.Node) -> None:
        args = _call_args(node)
        name = self._resolve_str(args[0]) if args else DYNAMIC
        self.remote_methods.append(RemoteMethod(
            name=name, component=self.component, source=self._src(node)))

    # -- static / upload ----------------------------------------------------
    def _handle_static(self, node: ts.Node, kind: str) -> None:
        args = _call_args(node)
        pattern = self._resolve_str(args[0]) if args else DYNAMIC
        self.static_handlers.append(StaticHandler(
            kind=kind, pattern=pattern, component=self.component,
            source=self._src(node)))

    # -- notification (register_notification) -------------------------------
    def _handle_notification(self, node: ts.Node) -> None:
        args = _call_args(node)
        event = self._resolve_str(args[0]) if args else DYNAMIC
        notify_name = None
        if len(args) >= 2:
            notify_name = self._resolve_str(args[1])
        kw_nn = _kw(node, "notify_name")
        if kw_nn is not None:
            notify_name = self._resolve_str(kw_nn)

        if notify_name is not None and notify_name != DYNAMIC:
            wire = "notify_" + notify_name
        elif event != DYNAMIC:
            wire = "notify_" + event.split(":")[-1]
        else:
            # A call that only passes its arguments on, as in server.py. Skip it.
            return
        self.notifications.append(Notification(
            name=wire,
            event_name=event,
            component=self.component,
            source=self._src(node)))

    # -- send_notification("name", ...) -> notify_name ----------------------
    def _handle_send_notification(self, node: ts.Node) -> None:
        args = _call_args(node)
        name = self._resolve_str(args[0]) if args else DYNAMIC
        if name == DYNAMIC:
            return
        self.notifications.append(Notification(
            name="notify_" + name, event_name=None, component=self.component,
            source=self._src(node)))

    # -- mutable_router.add_handler(path, HandlerClass, ...) ----------------
    def _handle_add_handler(self, node: ts.Node) -> None:
        """Record a route that is registered directly with the Tornado router."""
        args = _call_args(node)
        if len(args) < 2:
            return
        self._append_router_route("router_route", args[0], args[1], node)

    def _handle_websocket_handler(self, node: ts.Node) -> None:
        """Record a WebSocket route."""
        args = _call_args(node)
        if args:
            handler = args[1] if len(args) >= 2 else None
            self._append_router_route("websocket_route", args[0], handler, node)

    def _append_router_route(
        self, kind: str, path_node: ts.Node, handler_node: ts.Node | None, source: ts.Node
    ) -> None:
        path = self._resolve_str(path_node)
        handler = DYNAMIC
        if handler_node is not None:
            if handler_node.type == "identifier":
                handler = _text(handler_node)
            elif handler_node.type == "attribute":
                handler = _attr_name(handler_node) or DYNAMIC
        self.router_routes.append(
            RouterRoute(
                kind=kind,
                path=path,
                handler=handler,
                component=self.component,
                source=self._src(source),
            )
        )


def _statement_calls(block: ts.Node) -> list[ts.Node]:
    """Return the calls in ``block`` that are a statement of their own."""
    calls: list[ts.Node] = []
    for stmt in block.named_children:
        if stmt.type != "expression_statement":
            continue
        exprs = stmt.named_children
        if len(exprs) == 1 and exprs[0].type == "call":
            calls.append(exprs[0])
    return calls


def _collect_str_consts(root: ts.Node) -> dict[str, str]:
    """Return the string constants of the module (``NAME = "literal"``)."""
    consts: dict[str, str] = {}
    for stmt in root.named_children:
        if stmt.type != "expression_statement":
            continue
        for expr in stmt.named_children:
            if expr.type != "assignment":
                continue
            target = expr.child_by_field_name("left")
            value = expr.child_by_field_name("right")
            if target is None or value is None:
                continue
            if target.type != "identifier" or value.type != "string":
                continue
            if _has_interpolation(value):
                continue
            val = _decode_string(value)
            if val is not None:
                consts[_text(target)] = val
    return consts


def extract_from_source(
    source: str, path: str = "<memory>", source_root: str = ""
) -> _Visitor:
    """Parse ``source`` and return a visitor that holds the records.

    Source with syntax errors raises nothing. tree-sitter reads what it can, and
    the visitor holds what was found.
    """
    root_dir = source_root or os.path.dirname(path)
    tree = _PARSER.parse(source.encode("utf-8"))
    root = tree.root_node
    consts = _collect_str_consts(root)
    visitor = _Visitor(path, root_dir, consts)
    visitor.visit(root)
    return visitor
