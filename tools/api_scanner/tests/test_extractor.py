"""Unit tests for the tree-sitter extractor."""

from api_scanner import extractor as ex
from api_scanner.extractor import DYNAMIC, derive_rpc_methods, extract_from_source


def _one_endpoint(src):
    v = extract_from_source(src, "components/sample.py", source_root=".")
    assert len(v.endpoints) == 1
    return v.endpoints[0]


# --- register_endpoint -----------------------------------------------------

def test_simple_get_endpoint_and_method():
    src = (
        "class C:\n"
        "    def init(self):\n"
        "        self.server.register_endpoint(\n"
        "            '/server/info', RequestType.GET, cb, wrap_result=True\n"
        "        )\n"
    )
    e = _one_endpoint(src)
    assert e.path == "/server/info"
    assert e.request_types == ["GET"]
    assert e.wrap_result is True
    assert e.auth_required is True
    assert e.is_remote is False
    assert e.debug_only is False
    assert e.multi_verb is False
    # default transports include WEBSOCKET -> rpc method derived
    assert e.jsonrpc_methods == ["server.info"]


def test_component_derived_from_path():
    e = _one_endpoint(
        "self.server.register_endpoint('/server/info', RequestType.GET, cb)\n"
    )
    assert e.component == "sample"


def test_nested_component_name():
    src = "self.server.register_endpoint('/server/files', RequestType.GET, cb)\n"
    v = extract_from_source(
        src, "components/file_manager/file_manager.py", source_root=".")
    assert v.endpoints[0].component == "file_manager"


def test_component_from_path_separator_independent():
    # '/' and '\\' spellings must derive the same component on any host.
    from api_scanner.extractor import component_from_path

    cases = [
        "components/file_manager/file_manager.py",
        "components\\file_manager\\file_manager.py",
        "root/components/file_manager/file_manager.py",
        "components/machine.py",
        "components\\machine.py",
        "server.py",
    ]
    got = [
        component_from_path(p, "root" if p.startswith("root") else ".")
        for p in cases
    ]
    assert got == ["file_manager"] * 3 + ["machine"] * 2 + ["server"]


def test_multi_verb_endpoint_prefixes_methods():
    src = (
        "self.server.register_endpoint(\n"
        "    '/server/history/job', RequestType.GET | RequestType.DELETE, cb\n"
        ")\n"
    )
    e = _one_endpoint(src)
    assert e.multi_verb is True
    assert e.request_types == ["GET", "DELETE"]
    assert e.jsonrpc_methods == [
        "server.history.get_job", "server.history.delete_job"]


def test_string_escapes_decode_to_their_characters():
    src = r"""
class C:
    def __init__(self):
        self.server.register_endpoint(
            "/a\x62/\u00e9\u2014\N{BULLET}/z", RequestType.GET, self.cb)
        self.server.register_endpoint(r"/a\d", RequestType.GET, self.cb)
        self.server.register_endpoint(f"{p}/\x63", RequestType.GET, self.cb)
"""
    v = extract_from_source(src, "server.py", "")
    assert [e.path for e in v.endpoints] == [
        "/ab/\u00e9\u2014\u2022/z", "/a\\d", "/c"]


def test_legacy_string_list_verbs_match_moonraker_flags():
    e = _one_endpoint(
        "self.server.register_endpoint('/machine/timelapse/settings', "
        "['post', 'GET', 'GET'], cb)\n"
    )
    assert e.request_types == ["POST", "GET"]
    assert e.multi_verb is True
    assert e.jsonrpc_methods == [
        "machine.timelapse.get_settings", "machine.timelapse.post_settings"]
    single = _one_endpoint(
        "self.server.register_endpoint('/machine/timelapse/render', ['POST'], cb)\n"
    )
    assert single.request_types == ["POST"]
    assert single.jsonrpc_methods == ["machine.timelapse.render"]


def test_legacy_string_list_keeps_unknown_verbs_dynamic():
    e = _one_endpoint(
        "self.server.register_endpoint('/server/x', ['GET', verb, f'{name}'], cb)\n"
    )
    assert e.request_types == ["GET", DYNAMIC]


def test_http_only_endpoint_has_no_rpc_method():
    src = (
        "self.server.register_endpoint(\n"
        "    '/access/login', RequestType.POST, cb,\n"
        "    transports=TransportType.HTTP, wrap_result=False\n"
        ")\n"
    )
    e = _one_endpoint(src)
    assert e.transports == ["HTTP"]
    assert e.wrap_result is False
    assert e.jsonrpc_methods == []


def test_transports_positional_fourth_arg():
    src = (
        "self.server.register_endpoint(\n"
        "    '/server/x', RequestType.GET, cb, TransportType.WEBSOCKET\n"
        ")\n"
    )
    e = _one_endpoint(src)
    assert e.transports == ["WEBSOCKET"]
    assert e.jsonrpc_methods == ["server.x"]


def test_auth_required_false_and_content_type():
    src = (
        "self.server.register_endpoint(\n"
        "    '/server/x', RequestType.GET, cb,\n"
        "    auth_required=False, content_type='text/plain'\n"
        ")\n"
    )
    e = _one_endpoint(src)
    assert e.auth_required is False
    assert e.content_type == "text/plain"


def test_combined_transports_or_chain():
    src = (
        "self.server.register_endpoint(\n"
        "    '/server/x', RequestType.GET, cb,\n"
        "    transports=TransportType.HTTP | TransportType.WEBSOCKET\n"
        ")\n"
    )
    e = _one_endpoint(src)
    assert e.transports == ["HTTP", "WEBSOCKET"]


def test_is_remote_endpoint():
    src = (
        "self.server.register_endpoint(\n"
        "    ep, RequestType.GET | RequestType.POST, self.request, is_remote=True\n"
        ")\n"
    )
    e = _one_endpoint(src)
    # endpoint is a Name -> dynamic path
    assert e.path == DYNAMIC
    assert e.is_remote is True


def test_is_remote_literal_path_method_derivation():
    methods, multi = derive_rpc_methods(
        "gcode/script", [], [], is_remote=True)
    assert methods == ["printer.gcode.script"]
    assert multi is False


# --- debug endpoint --------------------------------------------------------

def test_debug_endpoint_marked():
    src = (
        "self.server.register_debug_endpoint(\n"
        "    '/debug/x', RequestType.GET, cb\n"
        ")\n"
    )
    e = _one_endpoint(src)
    assert e.debug_only is True
    assert e.path == "/debug/x"


# --- remote / static / upload ---------------------------------------------

def test_remote_method():
    src = "self.server.register_remote_method('reboot_machine', self.reboot)\n"
    v = extract_from_source(src, "components/machine.py", source_root=".")
    assert len(v.remote_methods) == 1
    assert v.remote_methods[0].name == "reboot_machine"
    assert v.remote_methods[0].component == "machine"


def test_static_and_upload_handlers():
    src = (
        "self.register_static_file_handler('klippy.log', path)\n"
        "self.register_upload_handler('/server/files/upload')\n"
    )
    v = extract_from_source(src, "components/application.py", source_root=".")
    kinds = sorted((h.kind, h.pattern) for h in v.static_handlers)
    assert kinds == [("static", "klippy.log"),
                     ("upload", "/server/files/upload")]


# --- notifications ---------------------------------------------------------

def test_register_notification_default_name():
    src = "self.server.register_notification('machine:sudo_alert')\n"
    v = extract_from_source(src, "components/machine.py", source_root=".")
    assert v.notifications[0].name == "notify_sudo_alert"
    assert v.notifications[0].event_name == "machine:sudo_alert"


def test_register_notification_explicit_positional_name():
    src = (
        "self.server.register_notification(\n"
        "    'announcements:dismissed', 'announcement_dismissed'\n"
        ")\n"
    )
    v = extract_from_source(src, "components/announcements.py", source_root=".")
    assert v.notifications[0].name == "notify_announcement_dismissed"


def test_notification_from_module_constant():
    src = (
        "SENSOR_EVENT_NAME = 'sensors:sensor_update'\n"
        "class C:\n"
        "    def init(self):\n"
        "        self.server.register_notification(SENSOR_EVENT_NAME)\n"
    )
    v = extract_from_source(src, "components/sensor.py", source_root=".")
    names = [n.name for n in v.notifications]
    assert "notify_sensor_update" in names


def test_status_update_literal_captured():
    src = "msg = {'method': 'notify_status_update'}\n"
    v = extract_from_source(src, "common.py", source_root=".")
    assert any(n.name == "notify_status_update" for n in v.notifications)


def test_send_notification_call():
    src = "conn.send_notification('agent_event', [evt])\n"
    v = extract_from_source(src, "components/extensions.py", source_root=".")
    assert any(n.name == "notify_agent_event" for n in v.notifications)


def test_dynamic_notification_forwarding_skipped():
    # the server.py wrapper forwards Name args; must not yield notify_<dynamic>
    src = "self.wsm.register_notification(event_name, notify_name)\n"
    v = extract_from_source(src, "server.py", source_root=".")
    assert v.notifications == []


# --- flag parsing helpers --------------------------------------------------

def test_flag_names_dynamic_operand():
    # Build the binary_operator node tree-sitter produces for the OR-chain.
    tree = ex._PARSER.parse(b"x = RequestType.GET | foo()")
    node = (tree.root_node
            .named_children[0]      # expression_statement
            .named_children[0]      # assignment
            .child_by_field_name("right"))
    assert node is not None
    assert ex._flag_names(node) == ["GET", DYNAMIC]


# --- router_routes (FIX 1: add_handler) ------------------------------------

def test_add_handler_captured_as_router_route():
    src = (
        "self.mutable_router.add_handler('/server/jsonrpc', RPCHandler, None)\n"
    )
    v = extract_from_source(src, "components/application.py", source_root=".")
    assert len(v.router_routes) == 1
    r = v.router_routes[0]
    assert r.kind == "router_route"
    assert r.path == "/server/jsonrpc"
    assert r.handler == "RPCHandler"
    assert r.component == "application"


def test_add_handler_home_pattern():
    src = "self.mutable_router.add_handler('/', WelcomeHandler, None)\n"
    v = extract_from_source(src, "components/application.py", source_root=".")
    assert any(r.path == "/" and r.kind == "router_route" for r in v.router_routes)


def test_add_handler_dynamic_path_recorded():
    src = "self.mutable_router.add_handler(some_var, RPCHandler, None)\n"
    v = extract_from_source(src, "components/application.py", source_root=".")
    assert len(v.router_routes) == 1
    assert v.router_routes[0].path == DYNAMIC


def test_unpacked_router_loop_adds_no_dynamic_route():
    src = """\
for (ptrn, hdlr) in (('/a', First), ('/b', Second)):
    router.add_handler(ptrn, hdlr, None)
router.add_handler('/c', Third)
"""
    v = extract_from_source(src, "components/application.py", source_root=".")
    assert [(r.path, r.handler) for r in v.router_routes] == [
        ("/a", "First"), ("/b", "Second"), ("/c", "Third"),
    ]


# --- router_routes (FIX 2: register_websocket_handler) ---------------------

def test_register_websocket_handler_captured():
    src = "app.register_websocket_handler('/websocket', WebSocket)\n"
    v = extract_from_source(src, "components/websockets.py", source_root=".")
    assert len(v.router_routes) == 1
    r = v.router_routes[0]
    assert r.kind == "websocket_route"
    assert r.path == "/websocket"
    assert r.handler == "WebSocket"
    assert r.component == "websockets"


def test_register_websocket_handler_klippysocket():
    src = "app.register_websocket_handler('/klippysocket', BridgeSocket)\n"
    v = extract_from_source(src, "components/websockets.py", source_root=".")
    r = v.router_routes[0]
    assert r.kind == "websocket_route"
    assert r.path == "/klippysocket"
    assert r.handler == "BridgeSocket"


def test_router_registrations_resolve_paths_and_handlers_in_order():
    src = """\
PATH = '/constant'
router.add_handler(PATH, handlers.Direct)
router.add_handler('/missing')
app.register_websocket_handler()
app.register_websocket_handler('/optional')
app.register_websocket_handler(path_factory(), Handler())
app.register_websocket_handler('/qualified', handlers.Socket)
"""
    visit = extract_from_source(src, "components/application.py", source_root=".")
    assert [(r.kind, r.path, r.handler, r.source) for r in visit.router_routes] == [
        ("router_route", "/constant", "Direct", "components/application.py:2"),
        ("websocket_route", "/optional", DYNAMIC, "components/application.py:5"),
        ("websocket_route", DYNAMIC, DYNAMIC, "components/application.py:6"),
        ("websocket_route", "/qualified", "Socket", "components/application.py:7"),
    ]


def test_missing_empty_and_dynamic_strings_stay_distinct():
    src = """\
EMPTY = ''
server.register_endpoint('/missing', RequestType.GET, cb)
server.register_endpoint('/empty', RequestType.GET, cb, content_type=EMPTY)
server.register_endpoint(b'/bytes', RequestType.GET, cb, content_type=lookup())
server.register_remote_method(EMPTY)
server.register_static_file_handler(b'/bytes', cb)
server.register_notification(event, notify_name=EMPTY)
server.send_notification(event)
"""
    visit = extract_from_source(src, "components/application.py", source_root=".")
    assert [(entry.path, entry.content_type) for entry in visit.endpoints] == [
        ("/missing", None), ("/empty", ""), (DYNAMIC, DYNAMIC),
    ]
    assert [entry.name for entry in visit.remote_methods] == [""]
    assert [entry.pattern for entry in visit.static_handlers] == [DYNAMIC]
    assert [(entry.name, entry.event_name) for entry in visit.notifications] == [
        ("notify_", DYNAMIC),
    ]


# --- verb order (FIX 3) ----------------------------------------------------

def test_post_get_order_matches_get_post():
    """POST | GET must produce the same ordered method list as GET | POST."""
    methods_gp, _ = derive_rpc_methods(
        "/server/history/job", ["GET", "POST"], [], is_remote=False)
    methods_pg, _ = derive_rpc_methods(
        "/server/history/job", ["POST", "GET"], [], is_remote=False)
    assert methods_gp == methods_pg
    # canonical order is GET first
    assert methods_gp[0].endswith("get_job")
    assert methods_gp[1].endswith("post_job")


def test_delete_post_get_canonical_order():
    methods, multi = derive_rpc_methods(
        "/server/history/job", ["DELETE", "POST", "GET"], [], is_remote=False)
    assert multi is True
    assert methods[0].endswith("get_job")
    assert methods[1].endswith("post_job")
    assert methods[2].endswith("delete_job")
