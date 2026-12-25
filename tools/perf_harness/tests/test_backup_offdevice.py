"""Tests of backup-offdevice.sh: key files, permissions and command arguments."""

import http.server
import json
import os
import socketserver
import subprocess
import tarfile
import threading
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "examples" / "backup-offdevice.sh"
KEY_ENV = "PHOBOS_API" + "_KEY"
KEY_FILE_ENV = "PHOBOS_API" + "_KEY_FILE"


def _set_path_env(
    env: dict[str, str], name: str, path: Path | None, missing: Path | None
) -> None:
    """Set `name` to `path`, or to the file `missing`, or remove the variable."""
    target = path if path is not None else missing
    if target is None:
        env.pop(name, None)
    else:
        env[name] = str(target)


def _run(
    tmp_path: Path,
    *,
    key_mode: int = 0o600,
    use_file: bool = True,
    datadir: Path | None = None,
    datadir_defaults: bool = True,
    secrets_file: Path | None = None,
    secrets_file_missing: bool = False,
    dest: str | None = None,
    password_file: Path | None = None,
    password_file_missing: bool = False,
    timelapse_output: Path | None = None,
    timelapse_output_missing: bool = False,
    allow_db_only: bool = True,
    prune_failed: str = "",
    tmpdir: Path | None = None,
    body: bytes | None = None,
) -> tuple[subprocess.CompletedProcess[str], str | None]:
    captured: dict[str, str | None] = {}
    backup = tmp_path / "backup.db"
    backup.write_bytes(b"x")

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self) -> None:
            captured["key"] = self.headers.get("X-Api" + "-Key")
            reply = {"backup_path": str(backup)}
            if prune_failed:
                reply["prune_failed"] = prune_failed
            sent = json.dumps({"result": reply}).encode() if body is None else body
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(sent)))
            self.end_headers()
            self.wfile.write(sent)

        def log_message(self, format: str, *args: object) -> None:
            pass

    srv = socketserver.TCPServer(("127.0.0.1", 0), Handler)
    port = srv.server_address[1]
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    bindir = tmp_path / "bin"
    bindir.mkdir(exist_ok=True)
    # A fake scp. It keeps a copy of every upload under its file name. For a
    # download (the source is host:path) it returns that copy, so that the
    # script can check a real tar file.
    capdir = tmp_path / "captured"
    capdir.mkdir(exist_ok=True)
    (bindir / "scp").write_text(
        "#!/bin/sh\n"
        'dest=""\n'
        'for a in "$@"; do dest="$a"; done\n'
        'for a in "$@"; do\n'
        '  case "$a" in\n'
        "    *:*)\n"
        '      base=$(basename -- "$a")\n'
        '      if [ -f "'
        + str(capdir)
        + '/$base" ]; then cp -- "'
        + str(capdir)
        + '/$base" "$dest" || true; fi\n'
        "      ;;\n"
        "    *)\n"
        '      if [ -f "$a" ]; then cp -- "$a" "'
        + str(capdir)
        + '/$(basename -- "$a")" || true; fi\n'
        '      if [ "$a" != "$dest" ] && [ -f "$a" ] && [ -d "$dest" ]; then\n'
        '        cp -- "$a" "$dest/$(basename -- "$a")" || true\n'
        "      fi\n"
        "      ;;\n"
        "  esac\n"
        "done\n"
        "exit 0\n"
    )
    (bindir / "scp").chmod(0o755)
    (bindir / "ssh").write_text("#!/bin/sh\nexit 0\n")
    (bindir / "ssh").chmod(0o755)
    if datadir is not None and datadir_defaults:
        for name in ("config", "gcodes"):
            (datadir / name).mkdir(parents=True, exist_ok=True)
            (datadir / name / "f.txt").write_text("x")
        (datadir / ".moonraker.uuid").write_text("u\n")
    verify = tmp_path / "verify.sh"
    verify.write_text("#!/bin/sh\nexit 0\n")
    verify.chmod(0o755)
    env = dict(os.environ)
    env["PATH"] = f"{bindir}:{env['PATH']}"
    env["PHOBOS_BACKUP_DEST"] = dest if dest is not None else "u@h:/b/"
    _set_path_env(
        env,
        "PHOBOS_SECRETS_FILE",
        secrets_file,
        tmp_path / "no-such-secrets.json" if secrets_file_missing else None,
    )
    env["PHOBOS_URL"] = f"http://127.0.0.1:{port}"
    env["PHOBOS_VERIFY"] = str(verify)
    _set_path_env(
        env,
        "PHOBOS_PASSWORD_FILE",
        password_file,
        tmp_path / "no-such-password" if password_file_missing else None,
    )
    _set_path_env(
        env,
        "PHOBOS_TIMELAPSE_OUTPUT_DIR",
        timelapse_output,
        tmp_path / "no-such-timelapse" if timelapse_output_missing else None,
    )
    if allow_db_only:
        env["PHOBOS_ALLOW_DB_ONLY"] = "1"
    else:
        env.pop("PHOBOS_ALLOW_DB_ONLY", None)
    if datadir is not None:
        env["PHOBOS_DATADIR"] = str(datadir)
    if tmpdir is not None:
        env["TMPDIR"] = str(tmpdir)
    env.pop(KEY_ENV, None)
    env.pop(KEY_FILE_ENV, None)
    if use_file:
        key = tmp_path / "key.txt"
        key.write_text("secret123\n")
        key.chmod(key_mode)
        env[KEY_FILE_ENV] = str(key)
    else:
        env[KEY_ENV] = "secret123"
    try:
        result = subprocess.run(
            ["bash", str(SCRIPT)],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
    finally:
        srv.shutdown()
    return result, captured.get("key")


def test_key_file_is_sent_and_not_in_argv(tmp_path: Path) -> None:
    result, got = _run(tmp_path)
    assert result.returncode == 0, result.stderr
    assert got == "secret123"
    text = SCRIPT.read_text()
    assert "-K " in text
    assert '-H "X-Api' + "-Key:" not in text


def test_world_readable_key_file_refused(tmp_path: Path) -> None:
    result, _ = _run(tmp_path, key_mode=0o644)
    assert result.returncode != 0
    assert "chmod 0600" in result.stderr


def test_bsd_stat_guard_still_refuses_world_readable_key(tmp_path: Path) -> None:
    # stat on BSD and macOS has no `-c %a`. The check for mode 0600 must then use
    # `stat -f %Lp` and must not be left out.
    bindir = tmp_path / "bsd-bin"
    bindir.mkdir()
    (bindir / "stat").write_text(
        "#!/bin/sh\n"
        'if [ "$1" = "-c" ]; then echo "stat: illegal option -- c" >&2; exit 1; fi\n'
        'if [ "$1" = "-f" ]; then shift; shift; '
        'python3 -c "import os,sys; '
        "print(oct(os.stat(sys.argv[1]).st_mode)[-3:].lstrip('0') or '0')\" "
        '"$1"; exit 0; fi\n'
        'exec /usr/bin/stat "$@"\n'
    )
    (bindir / "stat").chmod(0o755)
    key = tmp_path / "key.txt"
    key.write_text("secret123\n")
    key.chmod(0o644)
    env = dict(os.environ)
    env["PATH"] = f"{bindir}:{env['PATH']}"
    env[KEY_FILE_ENV] = str(key)
    env.pop(KEY_ENV, None)
    env["PHOBOS_BACKUP_DEST"] = "u@h:/b/"
    env["PHOBOS_URL"] = "http://127.0.0.1:9"
    env["PHOBOS_VERIFY"] = str(tmp_path / "no-such-verify.sh")
    result = subprocess.run(
        ["bash", str(SCRIPT)],
        env=env,
        capture_output=True,
        text=True,
        timeout=15,
        check=False,
    )
    assert result.returncode != 0
    assert "chmod 0600" in result.stderr, result.stderr


def test_remote_quoting_is_posix_sh_safe() -> None:
    # The commands for the other host must not use %q of bash. It can write $'..'
    # or \x escapes, which POSIX sh does not know. sq() puts the paths in single
    # quotes.
    text = SCRIPT.read_text()
    assert "printf '%q'" not in text
    assert "sq()" in text


def test_env_key_still_works(tmp_path: Path) -> None:
    result, got = _run(tmp_path, use_file=False)
    assert result.returncode == 0, result.stderr
    assert got == "secret123"


def test_datadir_files_bundle_uses_gcodes(tmp_path: Path) -> None:
    result, _ = _run(tmp_path, datadir=tmp_path / "datadir")
    assert result.returncode == 0, result.stderr
    assert "files bundle" in result.stdout


def test_datadir_bundle_covers_logs_devfeeds_and_secrets_once(
    tmp_path: Path,
) -> None:
    datadir = tmp_path / "datadir"
    for rel in (
        "config/moonraker.conf",
        "logs/phobos.log",
        "gcodes/a.gcode",
        "development/announcements/dev.xml",
    ):
        f = datadir / rel
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text("x")
    (datadir / ".moonraker.uuid").write_text("u\n")
    (datadir / ("moonraker." + "asvc")).write_text("s\n")
    (datadir / ("moonraker." + "secrets")).write_text("sec\n")
    result, _ = _run(tmp_path, datadir=datadir)
    assert result.returncode == 0, result.stderr
    capdir = tmp_path / "captured"
    tars = sorted(capdir.glob("files-*.tar"))
    assert len(tars) == 1, [p.name for p in capdir.iterdir()]
    with tarfile.open(tars[0]) as tf:
        names = tf.getnames()
    assert "config/moonraker.conf" in names
    assert "logs/phobos.log" in names
    assert "gcodes/a.gcode" in names
    assert "development/announcements/dev.xml" in names
    assert ".moonraker.uuid" in names
    assert "moonraker." + "asvc" in names
    secrets = "moonraker." + "secrets"
    assert names.count(secrets) == 1, names


def test_datadir_bundle_keeps_nested_backup_and_database_directories(
    tmp_path: Path,
) -> None:
    datadir = tmp_path / "datadir"
    for rel in (
        "config/backup/printer.cfg",
        "gcodes/database/part.gcode",
        "database/moonraker-sql.db",
        "backup/database/backup_1",
    ):
        f = datadir / rel
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text("x")
    result, _ = _run(tmp_path, datadir=datadir)
    assert result.returncode == 0, result.stderr
    (archive,) = (tmp_path / "captured").glob("files-*.tar")
    with tarfile.open(archive) as tf:
        names = tf.getnames()
    assert "config/backup/printer.cfg" in names, names
    assert "gcodes/database/part.gcode" in names, names
    assert not any(n.startswith(("database", "backup")) for n in names), names


def test_datadir_bundle_includes_timelapse_renders_and_usb_cache(
    tmp_path: Path,
) -> None:
    datadir = tmp_path / "datadir"
    for rel in (
        "config/moonraker.conf",
        "timelapse/print1.mp4",
        "timelapse/print1_frames.zip",
        "misc/usb.ids",
    ):
        f = datadir / rel
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text("x")
    # The pictures of a running print are temporary and must not be in the bundle.
    (datadir / "timelapse" / "frame000001.jpg").write_text("x")
    result, _ = _run(tmp_path, datadir=datadir)
    assert result.returncode == 0, result.stderr
    tars = sorted((tmp_path / "captured").glob("files-*.tar"))
    assert len(tars) == 1
    with tarfile.open(tars[0]) as tf:
        names = tf.getnames()
    assert "timelapse/print1.mp4" in names, names
    assert "timelapse/print1_frames.zip" in names, names
    assert "misc/usb.ids" in names, names
    assert not any(n.endswith("frame000001.jpg") for n in names), names


def test_datadir_bundle_missing_gcodes_warns_but_succeeds(
    tmp_path: Path,
) -> None:
    datadir = tmp_path / "datadir"
    (datadir / "config").mkdir(parents=True)
    (datadir / "config" / "moonraker.conf").write_text("x")
    result, _ = _run(tmp_path, datadir=datadir, datadir_defaults=False)
    assert result.returncode == 0, result.stderr
    assert "warning" in result.stderr
    assert "gcodes" in result.stderr
    tars = sorted((tmp_path / "captured").glob("files-*.tar"))
    assert len(tars) == 1
    with tarfile.open(tars[0]) as tf:
        names = tf.getnames()
    assert "config/moonraker.conf" in names


def test_early_failure_removes_key_bearing_curl_config(tmp_path: Path) -> None:
    # The script writes the key into a temporary curl configuration with mode
    # 0600. If it fails before the copy to the other host starts (here through a
    # wrong path of the verifier), it must still delete that file from TMPDIR.
    tmpdir = tmp_path / "tmp"
    tmpdir.mkdir()
    key = tmp_path / "key.txt"
    key.write_text("secret123\n")
    key.chmod(0o600)
    env = dict(os.environ)
    env["TMPDIR"] = str(tmpdir)
    env["PHOBOS_BACKUP_DEST"] = "u@h:/b/"
    env["PHOBOS_VERIFY"] = str(tmp_path / "no-such-verify.sh")
    env[KEY_FILE_ENV] = str(key)
    env.pop(KEY_ENV, None)
    result = subprocess.run(
        ["bash", str(SCRIPT)],
        env=env,
        capture_output=True,
        text=True,
        timeout=15,
        check=False,
    )
    assert result.returncode != 0
    assert "verifier not executable" in result.stderr
    assert list(tmpdir.iterdir()) == []


def test_successful_run_leaves_no_temporary_copies(tmp_path: Path) -> None:
    # The copies of the database and the bundle contain all secrets.
    tmpdir = tmp_path / "tmp"
    tmpdir.mkdir()
    result, _ = _run(tmp_path, datadir=tmp_path / "datadir", tmpdir=tmpdir)
    assert result.returncode == 0, result.stderr
    assert list(tmpdir.iterdir()) == []


def test_prune_failure_is_reported_after_the_copies(tmp_path: Path) -> None:
    result, _ = _run(tmp_path, datadir=tmp_path / "datadir", prune_failed="old.db")
    assert result.returncode != 0
    assert "local prune failed: old.db" in result.stderr
    captured = [p.name for p in (tmp_path / "captured").iterdir()]
    assert "backup.db" in captured, captured
    assert any(name.startswith("files-") for name in captured), captured


@pytest.mark.parametrize("body", [b"{}", b"[]", b'{"result": "ok"}', b"<html>", b""])
def test_unusable_response_is_reported_without_a_traceback(
    tmp_path: Path, body: bytes
) -> None:
    result, _ = _run(tmp_path, body=body)
    assert result.returncode != 0
    assert "no usable backup_path" in result.stderr, result.stderr
    assert "Traceback" not in result.stderr, result.stderr


def test_secrets_override_outside_datadir_is_bundled(tmp_path: Path) -> None:
    datadir = tmp_path / "datadir"
    (datadir / "config").mkdir(parents=True)
    (datadir / "config" / "moonraker.conf").write_text("x")
    override = tmp_path / "elsewhere" / "custom-creds.json"
    override.parent.mkdir(parents=True)
    override.write_text("sec\n")
    result, _ = _run(
        tmp_path,
        datadir=datadir,
        datadir_defaults=False,
        secrets_file=override,
    )
    assert result.returncode == 0, result.stderr
    tars = sorted((tmp_path / "captured").glob("files-*.tar"))
    assert len(tars) == 1
    with tarfile.open(tars[0]) as tf:
        names = tf.getnames()
    assert "secrets-override/custom-creds.json" in names, names


def test_secrets_override_missing_path_fails_loudly(tmp_path: Path) -> None:
    datadir = tmp_path / "datadir"
    (datadir / "config").mkdir(parents=True)
    (datadir / "config" / "moonraker.conf").write_text("x")
    result, _ = _run(
        tmp_path,
        datadir=datadir,
        datadir_defaults=False,
        secrets_file_missing=True,
    )
    assert result.returncode != 0
    assert "PHOBOS_SECRETS_FILE is not a file" in result.stderr
    # If the named file is missing, nothing may be copied to the other host.
    assert not list((tmp_path / "captured").glob("files-*.tar"))


def test_credential_override_dedupes_resolved_datadir_file(tmp_path: Path) -> None:
    datadir = tmp_path / "datadir"
    datadir.mkdir()
    secret = datadir / "moonraker.secrets"
    secret.write_bytes(b"credential\n")
    alias = tmp_path / "credential-link"
    alias.symlink_to(secret.resolve())
    result, _ = _run(tmp_path, datadir=datadir, secrets_file=alias, password_file=alias)
    assert result.returncode == 0, result.stderr
    for variable in ("PHOBOS_SECRETS_FILE", "PHOBOS_PASSWORD_FILE"):
        assert f"{variable} already bundled from datadir root" in result.stderr
    (archive,) = (tmp_path / "captured").glob("files-*.tar")
    with tarfile.open(archive) as tf:
        names = tf.getnames()
        assert names.count(secret.name) == 1
        assert not any("-override" in name for name in names)


def test_missing_config_fails_before_any_upload(tmp_path: Path) -> None:
    datadir = tmp_path / "datadir"
    (datadir / "gcodes").mkdir(parents=True)
    (datadir / "gcodes" / "a.gcode").write_text("x")
    result, _ = _run(tmp_path, datadir=datadir, datadir_defaults=False)
    assert result.returncode != 0
    assert "config missing" in result.stderr
    assert not list((tmp_path / "captured").glob("files-*.tar"))


def test_symlinked_config_root_is_dereferenced(tmp_path: Path) -> None:
    # As on Forge-X, datadir/config is a symbolic link to a place outside.
    real_cfg = tmp_path / "real-config"
    real_cfg.mkdir(parents=True)
    (real_cfg / "moonraker.conf").write_text("x")
    datadir = tmp_path / "datadir"
    datadir.mkdir(parents=True)
    (datadir / "config").symlink_to(real_cfg, target_is_directory=True)
    result, _ = _run(tmp_path, datadir=datadir, datadir_defaults=False)
    assert result.returncode == 0, result.stderr
    tars = sorted((tmp_path / "captured").glob("files-*.tar"))
    assert len(tars) == 1
    with tarfile.open(tars[0]) as tf:
        names = tf.getnames()
        member = tf.getmember("config/moonraker.conf")
        extracted = tf.extractfile(member)
        assert extracted is not None
        data = extracted.read()
        symlinks = [m.name for m in tf.getmembers() if m.issym()]
    assert data == b"x"
    assert symlinks == [], names


def test_local_dest_bundle_pullback_verifies_shipped_copy(tmp_path: Path) -> None:
    # With a local path as the destination, the check must read the file at
    # PHOBOS_BACKUP_DEST and not the one it was copied from.
    datadir = tmp_path / "datadir"
    (datadir / "config").mkdir(parents=True)
    (datadir / "config" / "moonraker.conf").write_text("x")
    dest_dir = tmp_path / "offdevice"
    dest_dir.mkdir()
    result, _ = _run(
        tmp_path,
        datadir=datadir,
        datadir_defaults=False,
        dest=str(dest_dir) + "/",
    )
    assert result.returncode == 0, result.stderr
    assert list(dest_dir.glob("files-*.tar"))
    assert list(dest_dir.glob("*.db")) or list(dest_dir.glob("backup.db"))


def test_db_only_without_optin_fails_loudly(tmp_path: Path) -> None:
    # Without PHOBOS_DATADIR the script saves only the database, and not the
    # configuration, G-code files and secrets. That must not count as success
    # unless the user asked for it.
    result, _ = _run(tmp_path, allow_db_only=False)
    assert result.returncode != 0
    assert "PHOBOS_DATADIR unset" in result.stderr
    assert "NOT backed up" in result.stderr


def test_password_and_timelapse_output_overrides_bundled(tmp_path: Path) -> None:
    datadir = tmp_path / "datadir"
    (datadir / "config").mkdir(parents=True)
    (datadir / "config" / "moonraker.conf").write_text("x")
    password = tmp_path / "elsewhere" / "mqtt-password"
    password.parent.mkdir(parents=True)
    password.write_text("pw")
    secret = password.with_name("mqtt-secrets")
    secret.write_text("sec")
    output = tmp_path / "home-timelapse"
    output.mkdir(parents=True)
    (output / "print1.mp4").write_text("x")
    (output / "frame000001.jpg").write_text("x")
    result, _ = _run(
        tmp_path,
        datadir=datadir,
        datadir_defaults=False,
        secrets_file=secret,
        password_file=password,
        timelapse_output=output,
    )
    assert result.returncode == 0, result.stderr
    tars = sorted((tmp_path / "captured").glob("files-*.tar"))
    assert len(tars) == 1
    with tarfile.open(tars[0]) as tf:
        names = tf.getnames()
        for name, contents in (
            ("secrets-override/mqtt-secrets", b"sec"),
            ("password-override/mqtt-password", b"pw"),
        ):
            member = tf.extractfile(name)
            assert member is not None
            with member:
                assert member.read() == contents
    assert names.index("secrets-override") < names.index("password-override")
    assert "timelapse-output/print1.mp4" in names, names
    assert not any(n.endswith("frame000001.jpg") for n in names), names


def test_password_override_missing_fails_loudly(tmp_path: Path) -> None:
    datadir = tmp_path / "datadir"
    (datadir / "config").mkdir(parents=True)
    (datadir / "config" / "moonraker.conf").write_text("x")
    result, _ = _run(
        tmp_path,
        datadir=datadir,
        datadir_defaults=False,
        password_file_missing=True,
    )
    assert result.returncode != 0
    assert "PHOBOS_PASSWORD_FILE is not a file" in result.stderr
    assert not list((tmp_path / "captured").glob("files-*.tar"))


def test_timelapse_output_missing_dir_fails_loudly(tmp_path: Path) -> None:
    datadir = tmp_path / "datadir"
    (datadir / "config").mkdir(parents=True)
    (datadir / "config" / "moonraker.conf").write_text("x")
    result, _ = _run(
        tmp_path,
        datadir=datadir,
        datadir_defaults=False,
        timelapse_output_missing=True,
    )
    assert result.returncode != 0
    assert "PHOBOS_TIMELAPSE_OUTPUT_DIR is not a directory" in result.stderr
    assert not list((tmp_path / "captured").glob("files-*.tar"))


def test_datadir_knob_without_datadir_fails_before_backup(tmp_path: Path) -> None:
    # An option for the bundle has no effect without PHOBOS_DATADIR. The script
    # must refuse it before it makes a backup.
    result, key = _run(tmp_path, timelapse_output_missing=True, allow_db_only=False)
    assert result.returncode != 0
    assert "PHOBOS_DATADIR is unset" in result.stderr
    assert key is None, "the backup API was called"
