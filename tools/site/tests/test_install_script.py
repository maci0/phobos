"""site/install.sh against a printer made of files and a fake chroot."""

import hashlib
import os
import random
import signal
import string
import subprocess
import sys
import zipfile
from collections.abc import Iterator
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[3] / "site/install.sh"
ZIP = "phobos-arm-linux-musleabihf.zip"
IDLE = (
    '{"result":{"status":{"print_stats":{"state":"standby"},"extruder":{"target":0}}}}'
)
INFO = '{"result":{"klippy_state":"ready","failed_components":[]}}'

# What the script runs inside Forge-X, with $S as the state of the printer.
CHROOT = """#!/bin/sh
FX=$1; shift
echo "$*" >> "$S/calls"
start() {
  /bin/sleep 60 >/dev/null 2>&1 & echo $! > "$FX/run/$1.pid"
  echo "$1" > "$S/up"
}
stop() { kill "$(cat "$FX/run/$1.pid")"; rm -f "$FX/run/$1.pid" "$S/up"; }
case "$1 $2" in
  curl*)
    for last; do :; done
    out=; while [ $# -gt 0 ]; do
      [ "$1" != -o ] || out=$2
      case $1 in script=*) set=${1#*PARAM=} ;; esac
      shift
    done
    case $last in
      */releases/*) echo "$last" >> "$S/urls"; cp "$S/release/${last##*/}" "$out" ;;
      *) [ -f "$S/up" ] || exit 7
         case $last in
           */server/info) cat "$S/info" ;;
           */query*) cat "$S/query" ;;
           */gcode/script) echo "${set#* VALUE=}" > "$S/setting.${set%% *}" ;;
         esac ;;
    esac ;;
  */S90phobos\\ start|*/S90phobos\\ force-start)
    if [ -f "$S/broken" ] && ! grep -q old "$D/phobos/phobos"; then exit 0; fi
    start phobos ;;
  */S90phobos\\ stop) stop phobos ;;
  */S65moonraker\\ start) start moonraker ;;
  */S65moonraker\\ stop) stop moonraker ;;
  */zconf.sh*) cat "$S/setting.$4" 2>/dev/null || true ;;
  unzip*) exec "$PYTHON" -m zipfile -e "$4" "$6" ;;
  "sh -c") for last; do :; done; echo jobs > "$last/moonraker-sql.db" ;;
  *--version) exec "$@" ;;
  *) echo "unexpected: $*" >&2; exit 99 ;;
esac
"""


class Printer:
    def __init__(self, root: Path) -> None:
        self.data, self.state = root / "data", root / "state"
        self.forge_x = self.data / ".mod/.forge-x"
        self.service = self.forge_x / "etc/init.d/S90phobos"
        self.program = self.data / "phobos/phobos"
        tools = root / "bin"
        for path in (self.state / "release", self.forge_x / "run", tools):
            path.mkdir(parents=True)
        mod = self.forge_x / "opt/config/mod"
        self.write(mod / ".root/S65moonraker", "")
        self.write(mod / "mod_params.json", '"moonraker_api"')
        self.write(self.state / "query", IDLE)
        self.write(self.state / "info", INFO)
        self.write(tools / "chroot", CHROOT)
        self.write(tools / "id", "#!/bin/sh\necho 0\n")
        self.write(tools / "uname", "#!/bin/sh\necho armv7l\n")
        self.write(tools / "sleep", "#!/bin/sh\n")
        archive = self.state / "release" / ZIP
        with zipfile.ZipFile(archive, "w") as pack:
            pack.writestr("phobos", "#!/bin/sh\necho phobos 9.9.9\n")
            pack.writestr(".version", "v9.9.9\n")
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        self.write(self.state / "release/SHA256SUMS", f"{digest}  {ZIP}\n")
        self.env = {
            "PATH": f"{tools}:{os.environ['PATH']}",
            "PHOBOS_DATA": str(self.data),
            "S": str(self.state),
            "D": str(self.data),
            "PYTHON": sys.executable,
        }

    @staticmethod
    def write(path: Path, text: str) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        path.chmod(0o755)

    def start(self, server: str) -> None:
        name = "S90phobos" if server == "phobos" else "S65moonraker"
        chroot = self.env["PATH"].split(":")[0] + "/chroot"
        subprocess.run(
            [chroot, self.forge_x, f"/{name}", "start"],
            env=self.env,
            check=True,
            timeout=10,
        )

    def old_phobos(self) -> None:
        self.write(self.program, "#!/bin/sh\n# old\n")
        self.write(self.service, f"#!/bin/sh\n# mine\nDAEMON={self.program}\n")
        self.start("phobos")

    def run(self, *options: str) -> subprocess.CompletedProcess[str]:
        # As from ssh: the shell reads the script from its standard input.
        return subprocess.run(
            ["sh", "-s", "--", *options],
            input=SCRIPT.read_text(),
            env=self.env,
            capture_output=True,
            text=True,
            check=False,
            timeout=60,
        )

    @property
    def up(self) -> str:
        path = self.state / "up"
        return path.read_text().strip() if path.exists() else ""

    def setting(self, name: str = "moonraker_api") -> str:
        path = self.state / f"setting.{name}"
        return path.read_text().strip() if path.exists() else ""

    def backups(self) -> list[Path]:
        return list(self.data.glob("phobos-backup-*"))


@pytest.fixture
def printer(tmp_path: Path) -> Iterator[Printer]:
    made = Printer(tmp_path)
    yield made
    for path in (made.forge_x / "run").glob("*.pid"):
        os.kill(int(path.read_text()), signal.SIGKILL)


def test_replaces_moonraker_and_goes_back(printer: Printer) -> None:
    printer.start("moonraker")
    result = printer.run()
    assert result.returncode == 0, result.stderr
    assert "phobos 9.9.9 runs now" in result.stdout
    assert printer.up == "phobos"
    assert printer.setting() == "USER_DEFINED"
    assert f"DAEMON={printer.program}\n" in printer.service.read_text()
    assert (printer.data / "phobos/.version").read_text() == "v9.9.9\n"
    (backup,) = printer.backups()
    assert backup.stat().st_mode & 0o777 == 0o700
    assert (backup / "moonraker-sql.db").exists()
    assert not list(printer.data.glob("phobos-new.*"))

    result = printer.run("--remove")
    assert result.returncode == 0, result.stderr
    assert printer.up == "moonraker"
    assert printer.setting() == "MOONRAKER"
    assert not printer.service.exists()


def test_updates_phobos_and_keeps_the_changes_of_the_owner(printer: Printer) -> None:
    printer.old_phobos()
    printer.write(printer.state / "setting.moonraker_api", "DISABLED")
    result = printer.run("v9.9.9")
    assert result.returncode == 0, result.stderr
    assert "/releases/download/v9.9.9/" in (printer.state / "urls").read_text()
    assert "9.9.9" in printer.program.read_text()
    assert "# mine" in printer.service.read_text()
    assert printer.setting() == "DISABLED"
    assert "# old" in (printer.backups()[0] / "phobos").read_text()


@pytest.mark.parametrize("log", ["phobos.log", "other.log"])
def test_updates_only_an_unchanged_service_script(printer: Printer, log: str) -> None:
    earlier = f"""#!/bin/sh
PID_FILE=/run/phobos.pid
DAEMON={printer.program}

case "$1" in
  start)
    /usr/sbin/start-stop-daemon -S -o -b -m -p "$PID_FILE" -x "$DAEMON" \\
      -O /data/logFiles/{log} -- --compat forge-x -d /root/printer_data
    ;;
  stop)
    /usr/sbin/start-stop-daemon -K -o -p "$PID_FILE" -x "$DAEMON" || exit 1
    rm -f "$PID_FILE"
    ;;
  *) exit 1 ;;
esac
"""
    printer.old_phobos()
    printer.write(printer.service, earlier)
    assert printer.run().returncode == 0
    replaced = printer.service.read_text() != earlier
    assert replaced == (log == "phobos.log")
    assert ("should_start()" in printer.service.read_text()) == replaced


def test_older_forge_x_has_another_setting(printer: Printer) -> None:
    printer.start("moonraker")
    printer.write(printer.forge_x / "opt/config/mod/mod_params.json", "{}")
    assert printer.run().returncode == 0
    assert printer.setting("disable_moonraker") == "1"
    assert not printer.setting()


@pytest.mark.parametrize("old", ["moonraker", "phobos"])
def test_a_program_that_does_not_answer_is_taken_back(
    printer: Printer, old: str
) -> None:
    if old == "phobos":
        printer.old_phobos()
        service = printer.service.read_text()
    else:
        printer.start("moonraker")
        service = ""
    printer.write(printer.state / "broken", "")
    result = printer.run()
    assert result.returncode == 1
    assert "phobos does not answer" in result.stderr
    assert printer.up == old
    assert not printer.setting()
    if service:
        assert printer.service.read_text() == service
        assert "# old" in printer.program.read_text()
    else:
        assert not printer.service.exists()


@pytest.mark.parametrize(
    ("query", "message"),
    [
        (IDLE.replace("standby", "printing"), "is printing"),
        (IDLE.replace("standby", "paused"), "is printing"),
        (IDLE.replace('"target":0', '"target": 60.0'), "heater is on"),
        ("", "cannot tell"),
    ],
)
def test_a_busy_printer_is_left_alone(
    printer: Printer, query: str, message: str
) -> None:
    printer.start("moonraker")
    printer.write(printer.state / "query", query)
    result = printer.run()
    assert result.returncode == 1
    assert message in result.stderr
    assert printer.up == "moonraker"
    assert not printer.backups()
    assert not (printer.state / "urls").exists()


def test_a_damaged_download_is_refused_before_anything_stops(printer: Printer) -> None:
    printer.start("moonraker")
    with (printer.state / "release" / ZIP).open("ab") as archive:
        archive.write(b"x")
    result = printer.run()
    assert result.returncode == 1
    assert "SHA-256 is wrong" in result.stderr
    assert printer.up == "moonraker"
    assert "S65moonraker stop" not in (printer.state / "calls").read_text()
    assert not list(printer.data.glob("phobos-*"))


def test_a_script_that_breaks_off_does_nothing(printer: Printer) -> None:
    whole = SCRIPT.read_text()
    for share in range(1, 20):
        part = whole[: len(whole) * share // 20]
        subprocess.run(
            ["sh"],
            input=part,
            env=printer.env,
            text=True,
            capture_output=True,
            check=False,
            timeout=10,
        )
    assert not (printer.state / "calls").exists()


def test_random_options_are_refused(printer: Printer) -> None:
    choice = random.Random(1)
    for _ in range(40):
        size = choice.randrange(1, 12)
        option = "v" + "".join(choice.choices(string.printable, k=size))
        if set(option) <= set("v.0123456789"):
            continue
        assert printer.run(option).returncode == 1, option
    assert not (printer.state / "calls").exists()


def test_generated_service_script_checks_mode_waits_and_rotates(
    printer: Printer, tmp_path: Path
) -> None:
    printer.start("moonraker")
    assert printer.run().returncode == 0
    script = printer.service.read_text()
    assert "should_start()" in script
    assert "rotate_log()" in script
    assert "force-start)" in script
    assert "try-restart)" in script

    # Exercise the generated S90phobos logic directly against a mock root.
    root = tmp_path / "svc"
    (root / "usr/sbin").mkdir(parents=True)
    (root / "opt/config/mod/.shell/commands").mkdir(parents=True)
    (root / "opt/config/mod_data").mkdir(parents=True)
    (root / "data/logFiles").mkdir(parents=True)
    (root / "run").mkdir(parents=True)
    (root / "opt/config/mod/mod_params.json").write_text('{"moonraker_api":{}}')
    vars_cfg = root / "opt/config/mod_data/variables.cfg"
    vars_cfg.write_text("moonraker_api = MOONRAKER\n")
    zconf = root / "opt/config/mod/.shell/commands/zconf.sh"
    zconf.write_text(
        "#!/bin/sh\n"
        'val=$(awk -v k="$3" -F" *= *" \'$1 == k {print $2}\' "$1")\n'
        'if [ -n "$val" ]; then echo "$val"; else echo "${4:-}"; fi\n'
    )
    zconf.chmod(0o755)
    ssd = root / "usr/sbin/start-stop-daemon"
    ssd.write_text(
        "#!/bin/sh\n"
        'echo "$*" >> "' + str(root / "ssd.log") + '"\n'
        'case "$1" in\n'
        '  -S) echo 4242 > "' + str(root / "run/phobos.pid") + '" ;;\n'
        "  -K)\n"
        '    if [ "$2" = "-t" ]; then\n'
        '      c=$(cat "' + str(root / "alive") + '" 2>/dev/null || echo 0)\n'
        '      if [ "$c" -gt 0 ]; then echo $((c - 1)) > "'
        + str(root / "alive")
        + '"; exit 0; fi\n'
        "      exit 1\n"
        "    fi ;;\n"
        "esac\n"
    )
    ssd.chmod(0o755)
    adapted = (
        script.replace("/run/phobos.pid", str(root / "run/phobos.pid"))
        .replace("/data/logFiles/phobos.log", str(root / "data/logFiles/phobos.log"))
        .replace("/opt/config/mod", str(root / "opt/config/mod"))
        .replace("/usr/sbin/start-stop-daemon", str(ssd))
    )
    svc = root / "S90phobos"
    svc.write_text(adapted)
    svc.chmod(0o755)
    run_env = {"PATH": f"{tmp_path / 'bin'}:{os.environ['PATH']}"}

    # MOONRAKER mode must skip start cleanly.
    res = subprocess.run([str(svc), "start"], env=run_env, check=True)
    assert res.returncode == 0
    assert not (root / "ssd.log").exists()

    # USER_DEFINED mode rotates a >=2 MiB log and starts.
    (root / "opt/config/mod_data/variables.cfg").write_text(
        "moonraker_api = USER_DEFINED\n"
    )
    log_path = root / "data/logFiles/phobos.log"
    log_path.write_bytes(b"x" * (2 * 1024 * 1024))
    subprocess.run([str(svc), "start"], env=run_env, check=True)
    assert not log_path.exists()
    assert (root / "data/logFiles/phobos.log.1").stat().st_size == 2 * 1024 * 1024
    assert (root / "run/phobos.pid").exists()

    # stop waits until start-stop-daemon -K -t reports exit before removing PID.
    (root / "alive").write_text("2\n")
    subprocess.run([str(svc), "stop"], env=run_env, check=True)
    assert not (root / "run/phobos.pid").exists()
    assert (root / "alive").read_text().strip() == "0"
