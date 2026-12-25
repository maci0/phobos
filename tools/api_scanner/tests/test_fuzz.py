"""Tests of the extractor with unusual and broken Python.

It must never crash, and must record ``<dynamic>`` or skip what it cannot read.
"""

import random
import string

import pytest

from api_scanner.extractor import DYNAMIC, extract_from_source

WEIRD_SOURCES = [
    # a syntax error: skipped, the result is empty
    "def (:::\n    register_endpoint(",
    # endpoint path is a call result
    "self.server.register_endpoint(make_path(), RequestType.GET, cb)\n",
    # request type is a function call
    "self.server.register_endpoint('/server/x', get_types(), cb)\n",
    # transports built from a list comprehension
    ("self.server.register_endpoint('/server/x', RequestType.GET, cb,\n"
     "    transports=[t for t in types])\n"),
    # f-string path
    "self.server.register_endpoint(f'/server/{x}', RequestType.GET, cb)\n",
    # deeply nested / starred args
    "self.server.register_endpoint(*args, **kwargs)\n",
    # wrap_result is a variable, not a literal bool
    ("self.server.register_endpoint('/server/x', RequestType.GET, cb,\n"
     "    wrap_result=flag)\n"),
    # register_remote_method with non-literal name
    "self.server.register_remote_method(name_var, cb)\n",
    # notification with a computed event name
    "self.server.register_notification('a:' + suffix)\n",
    # empty call
    "register_endpoint()\n",
    # unicode identifiers and strings
    "self.server.register_endpoint('/server/ünïcödé', RequestType.GET, cb)\n",
]


@pytest.mark.parametrize("src", WEIRD_SOURCES)
def test_weird_sources_do_not_crash(src):
    v = extract_from_source(src, "components/weird.py", source_root=".")
    # Whatever was found must have the right types.
    for e in v.endpoints:
        assert isinstance(e.path, str)
        assert isinstance(e.request_types, list)
        assert isinstance(e.transports, list)
    for r in v.remote_methods:
        assert isinstance(r.name, str)


def test_dynamic_path_is_sentinel():
    src = "self.server.register_endpoint(make_path(), RequestType.GET, cb)\n"
    v = extract_from_source(src, "components/weird.py", source_root=".")
    assert v.endpoints[0].path == DYNAMIC


def test_syntax_error_yields_empty():
    v = extract_from_source("def (:::\n", "x.py", source_root=".")
    assert v.endpoints == []
    assert v.notifications == []


def test_random_garbage_never_raises():
    rng = random.Random(1234)
    alphabet = string.printable
    for _ in range(200):
        n = rng.randint(0, 80)
        blob = "".join(rng.choice(alphabet) for _ in range(n))
        # This must not raise an error for any content.
        v = extract_from_source(blob, "components/garbage.py", source_root=".")
        # The result must have the right types too. A path that is not a string
        # would make the coverage check wrong later.
        for e in v.endpoints:
            assert isinstance(e.path, str)
            assert e.path
            assert isinstance(e.request_types, list)
            assert isinstance(e.transports, list)
        for r in v.remote_methods:
            assert isinstance(r.name, str)
            assert r.name
        for n_ in v.notifications:
            assert isinstance(n_.name, str)
            assert n_.name
            assert n_.event_name is None or isinstance(n_.event_name, str)


def test_register_endpoint_wrapped_in_random_context():
    # register_endpoint in unusual but valid places
    src = (
        "x = [self.server.register_endpoint('/server/a', RequestType.GET, cb)\n"
        "     for _ in range(3)]\n"
        "with ctx():\n"
        "    self.server.register_endpoint('/server/b', RequestType.POST, cb)\n"
    )
    v = extract_from_source(src, "components/odd.py", source_root=".")
    paths = sorted(e.path for e in v.endpoints)
    assert paths == ["/server/a", "/server/b"]
