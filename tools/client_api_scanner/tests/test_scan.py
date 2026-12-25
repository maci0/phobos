"""Tests of the client API scanner in all of its languages."""
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import scan


def _calls(ext, code):
    spec = scan.SPECS[ext]
    out = []
    scan._scan(spec, code, 0, "x" + ext, out)
    return [c["method"] for c in out]


def test_typescript_mainsail_and_fluidd_forms():
    code = ("Vue.$socket.emit('server.database.get_item', {}, { action: 'gui/initStore' });"
            "baseEmit('machine.services.restart', {});")
    assert sorted(_calls(".ts", code)) == ["machine.services.restart", "server.database.get_item"]


def test_python_klipperscreen_send_method_and_send_action():
    # The method is argument 0 of send_method, and argument 1 of _send_action,
    # whose first argument is a widget.
    code = ("self._ws.send_method('printer.emergency_stop')\n"
            "self.screen._send_action(None, 'printer.gcode.script', {'script': 'G28'})\n")
    assert sorted(_calls(".py", code)) == ["printer.emergency_stop", "printer.gcode.script"]


def test_cpp_guppy_helix_send_jsonrpc():
    code = ('ws.send_jsonrpc("server.database.post_item", h);\n'
            'client_.send_jsonrpc("printer.objects.query", {{"objects", q}});\n')
    assert sorted(_calls(".cpp", code)) == ["printer.objects.query", "server.database.post_item"]


def test_skips_non_rpc_and_malformed():
    # An unknown first part, the start of a name that ends with a dot, and an
    # argument that is not a literal are all skipped.
    code = ("emit('foo.bar', {}); emit('machine.update.', {}); emit(methodVar, {}); "
            "emit('printer.objects.subscribe', {})")
    assert _calls(".ts", code) == ["printer.objects.subscribe"]


def test_all_namespaces():
    code = ('s.send_jsonrpc("server.info"); s.send_jsonrpc("printer.info"); '
            's.send_jsonrpc("machine.system_info"); s.send_jsonrpc("access.login");')
    assert sorted(_calls(".cpp", code)) == [
        "access.login", "machine.system_info", "printer.info", "server.info"]


def test_vue_script_block():
    vue = "<template><div/></template>\n<script lang='ts'>\nemit('server.config', {})\n</script>\n"
    out = []
    spec = scan.SPECS[".vue"]
    for off, code in scan._script_blocks(vue):
        scan._scan(spec, code, vue[:off].count("\n"), "c.vue", out)
    assert [c["method"] for c in out] == ["server.config"]
    assert out[0]["line"] >= 2


def test_vue_script_block_offsets_survive_length_changing_case():
    assert len("\u0130".lower()) == 2
    vue = "<p>\u0130</p><SCRIPT>emit('server.config')</SCRIPT>"
    assert [code for _, code in scan._script_blocks(vue)] == ["emit('server.config')"]


def test_missing_grammar_fails_loudly_not_silently(monkeypatch: pytest.MonkeyPatch) -> None:
    # A grammar that is missing or has another ABI, for example after an update
    # by Dependabot, must stop the scan. Otherwise the calls of that language
    # would be missing from the result and the exit code would be 0.
    def boom(modname: str, attr: str = "language") -> scan.ts.Language:
        raise ImportError(f"fake missing grammar: {modname}:{attr}")

    monkeypatch.setattr(scan, "_lang", boom)
    with pytest.raises(ImportError):
        scan._build_specs()
