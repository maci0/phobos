#!/bin/sh
# Install/update phobos on Forge-X AD5M / 5M Pro:
#   ssh root@PRINTER "chroot /data/.mod/.forge-x curl -fsSL https://maci0.github.io/phobos/install.sh | sh"
# Options after "sh -s --": vX.Y.Z (pin release), --remove (restore Moonraker), --force (ignore unknown state).
# Aborts if printing/heating, verifies SHA-256, backs up DB/config/old binary to /data/phobos-backup-DATE,
# and rolls back if phobos does not answer. All logic lives in functions so truncated downloads do nothing.
set -eu

DATA=${PHOBOS_DATA:-/data} # for the tests
FX=$DATA/.mod/.forge-x     # the Linux system of Forge-X
SERVICE=$FX/etc/init.d/S90phobos
MOONRAKER=/opt/config/mod/.root/S65moonraker
API=http://127.0.0.1:7125
RELEASES=https://github.com/maci0/phobos/releases
ZIP=phobos-arm-linux-musleabihf.zip

say() { echo "phobos: $*"; }
fail() {
    echo "phobos: $*" >&2
    exit 1
}
inside() { chroot "$FX" "$@" </dev/null; }
get() { inside curl -fsS --max-time 5 "$API$1" 2>/dev/null; }

# The number of a running process whose file is in /run, or nothing.
running() {
    pid=$(cat "$FX/run/$1.pid" 2>/dev/null) || return 0
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then echo "$pid"; fi
}

service() {
    case $1 in
        phobos) inside /etc/init.d/S90phobos "$2" ;;
        moonraker) inside "$MOONRAKER" "$2" ;;
    esac
}

# Stop a server and wait until it has closed the database.
stop() {
    pid=$(running "$1")
    [ -n "$pid" ] || return 0
    say "stopping $1"
    service "$1" stop >/dev/null || true
    for _ in $(seq 30); do
        kill -0 "$pid" 2>/dev/null || return 0
        sleep 1
    done
    return 1
}

wait_for_answer() {
    for _ in $(seq 60); do
        if info=$(get /server/info); then return 0; fi
        sleep 1
    done
    return 1
}

check_idle() {
    state=$(get '/printer/objects/query?print_stats=state&extruder=target&heater_bed=target') || state=
    case $state in
        *'"printing"'* | *'"paused"'*) fail "the printer is printing. Run this again afterwards." ;;
    esac
    if echo "$state" | grep -q '"target": *[1-9]'; then
        fail "a heater is on. Turn it off and run this again."
    fi
    case $state in
        *'"print_stats"'*) ;;
        *) [ "$force" = 1 ] || fail "cannot tell whether the printer is idle, because no server answers for Klipper. If it is idle, add --force." ;;
    esac
}

setting() { inside /opt/config/mod/.shell/commands/zconf.sh /opt/config/mod_data/variables.cfg --get "$1" ''; }

# Select Forge-X boot server ($1: phobos|moonraker) via Klipper (Klipper holds settings in memory).
choose_at_boot() {
    if grep -q '"moonraker_api"' "$FX/opt/config/mod/mod_params.json"; then
        name=moonraker_api
        if [ "$1" = phobos ]; then value=USER_DEFINED; else value=MOONRAKER; fi
        now=$(setting "$name")
        if [ "$1" = phobos ] && [ "$now" = DISABLED ]; then return 0; fi
    else
        name=disable_moonraker
        if [ "$1" = phobos ]; then value=1; else value=0; fi
    fi
    [ "$(setting "$name")" != "$value" ] || return 0
    inside curl -fsS --max-time 30 -X POST --get \
        --data-urlencode "script=SET_MOD PARAM=$name VALUE=$value" \
        "$API/printer/gcode/script" >/dev/null 2>&1 || true
    [ "$(setting "$name")" = "$value" ] || {
        say "Forge-X did not take the setting $name = $value. Type this in the console of the web interface:"
        say "  SET_MOD PARAM=$name VALUE=$value"
    }
}

write_service() {
    # A script that already starts this program may have changes of the owner,
    # unless it is exactly the one that this installer wrote until v0.16.0.
    if grep -q "^DAEMON=$DATA/phobos/phobos\$" "$SERVICE" 2>/dev/null; then
        sum=$(sed "s#^DAEMON=.*#DAEMON=/data/phobos/phobos#" "$SERVICE" | sha256sum)
        [ "${sum%% *}" = cdf0ccbe560b8cb1ce6b19c7e6b0a31d24d0f312e61d5d95a133b70690569ea2 ] || return 0
    fi
    mkdir -p "$FX/etc/init.d"
    cat >"$SERVICE.new" <<EOF
#!/bin/sh
PID_FILE=/run/phobos.pid
DAEMON=$DATA/phobos/phobos
LOG_FILE=/data/logFiles/phobos.log

should_start() {
  cfg=/opt/config/mod/.shell/commands/zconf.sh
  vars=/opt/config/mod_data/variables.cfg
  [ -x "\$cfg" ] && [ -f "\$vars" ] || return 0
  if grep -q '"moonraker_api"' /opt/config/mod/mod_params.json 2>/dev/null; then
    mode=\$("\$cfg" "\$vars" --get moonraker_api __MISSING 2>/dev/null || echo __MISSING)
    case "\$mode" in
      USER_DEFINED|DISABLED) return 0 ;;
      __MISSING)
        [ "\$("\$cfg" "\$vars" --get disable_moonraker 0 2>/dev/null || echo 0)" = 1 ]
        return \$?
        ;;
      *) return 1 ;;
    esac
  fi
  [ "\$("\$cfg" "\$vars" --get disable_moonraker 0 2>/dev/null || echo 0)" = 1 ]
}

rotate_log() {
  if [ -f "\$LOG_FILE" ] && [ "\$(wc -c < "\$LOG_FILE" 2>/dev/null || echo 0)" -ge 2097152 ]; then
    mv -f "\$LOG_FILE" "\$LOG_FILE.1" 2>/dev/null || true
  fi
}

start_daemon() {
  rotate_log
  /usr/sbin/start-stop-daemon -S -o -b -m -p "\$PID_FILE" -x "\$DAEMON" \\
    -O "\$LOG_FILE" -- --compat forge-x -d /root/printer_data
}

stop_daemon() {
  [ -f "\$PID_FILE" ] || return 0
  /usr/sbin/start-stop-daemon -K -o -p "\$PID_FILE" -x "\$DAEMON" || return 1
  i=0
  while [ "\$i" -lt 30 ] && /usr/sbin/start-stop-daemon -K -t -q -p "\$PID_FILE" -x "\$DAEMON" 2>/dev/null; do
    sleep 1
    i=\$((i + 1))
  done
  rm -f "\$PID_FILE"
}

case "\$1" in
  start)
    should_start || exit 0
    start_daemon
    ;;
  force-start)
    start_daemon
    ;;
  stop)
    stop_daemon
    ;;
  restart)
    stop_daemon
    should_start || exit 0
    start_daemon
    ;;
  try-restart)
    if [ -f "\$PID_FILE" ] && /usr/sbin/start-stop-daemon -K -t -q -p "\$PID_FILE" -x "\$DAEMON" 2>/dev/null; then
      stop_daemon
      should_start || exit 0
      start_daemon
    fi
    ;;
  *) exit 1 ;;
esac
EOF
    chmod 755 "$SERVICE.new"
    mv "$SERVICE.new" "$SERVICE"
}

download() {
    case $version in
        '') from=$RELEASES/latest/download ;;
        *) from=$RELEASES/download/$version ;;
    esac
    say "downloading ${version:-the latest release}"
    for file in SHA256SUMS "$ZIP"; do
        inside curl -fsSL --retry 3 --max-time 300 -o "$new/$file" "$from/$file" ||
            fail "cannot download $from/$file"
    done
    (cd "$new" && grep "  $ZIP\$" SHA256SUMS >sum && sha256sum -c sum >/dev/null 2>&1) ||
        fail "the download is damaged: its SHA-256 is wrong"
    inside unzip -q -o "$new/$ZIP" -d "$new/files" || fail "cannot unpack $ZIP"
    chmod 755 "$new/files/phobos"
    found=$(inside "$new/files/phobos" --version) || fail "the program does not run on this printer"
}

# Exit trap: between stopping old server and new server responding, `old` names the rollback target.
finish() {
    code=$?
    trap - EXIT INT TERM HUP
    rm -rf "$new"
    [ -n "$undo" ] || exit "$code"
    [ "$code" != 0 ] || code=1
    set +e
    say "going back to the old server" >&2
    stop phobos >&2
    if [ -f "$backup/phobos" ]; then cp -p "$backup/phobos" "$DATA/phobos/phobos.old" && mv "$DATA/phobos/phobos.old" "$DATA/phobos/phobos"; fi
    if [ -f "$backup/S90phobos" ]; then cp -p "$backup/S90phobos" "$SERVICE"; else rm -f "$SERVICE"; fi
    [ -z "$old" ] || service "$old" start >&2
    say "nothing was changed. The log is $DATA/logFiles/phobos.log" >&2
    exit "$code"
}

install() {
    new=$(mktemp -d "$DATA/phobos-new.XXXXXX")
    download

    old=
    [ -z "$(running moonraker)" ] || old=moonraker
    [ -z "$(running phobos)" ] || old=phobos
    backup=$DATA/phobos-backup-$(date +%Y%m%d-%H%M%S)
    mkdir -m 700 "$backup"
    [ ! -f "$SERVICE" ] || cp -p "$SERVICE" "$backup/"
    [ ! -f "$DATA/phobos/phobos" ] || cp -p "$DATA/phobos/phobos" "$backup/"
    undo=1
    for server in moonraker phobos; do
        stop "$server" || fail "$server does not stop"
    done
    ! get /server/info >/dev/null || fail "another server still answers on port 7125. Stop it first."
    say "saving the database and the configuration in $backup"
    # shellcheck disable=SC2016 # the sh inside expands $1
    inside sh -c 'cp -p /root/printer_data/database/moonraker-sql.db* /root/printer_data/config/moonraker.conf "$1/"' sh "$backup" ||
        fail "cannot save the database"

    mkdir -p "$DATA/phobos"
    for file in "$new"/files/* "$new"/files/.version; do
        [ ! -f "$file" ] || mv "$file" "$DATA/phobos/"
    done
    write_service
    say "starting phobos"
    if grep -q 'force-start)' "$SERVICE" 2>/dev/null; then
        service phobos force-start >/dev/null
    else
        service phobos start >/dev/null
    fi
    wait_for_answer || fail "phobos does not answer"
    undo=

    for _ in $(seq 30); do
        case $info in *'"klippy_state":"ready"'*) break ;; esac
        sleep 1
        info=$(get /server/info) || info=
    done
    case $info in
        *'"klippy_state":"ready"'*) ;;
        *) say "Klipper is not ready. Look at $API/server/info on the printer." ;;
    esac
    case $info in
        *'"failed_components":[]'*) ;;
        *) say "a part of phobos did not start. Look at failed_components and warnings in /server/info." ;;
    esac
    choose_at_boot phobos
    say "$found runs now and starts with the printer. Open the web interface as always."
    say "To go back to Moonraker, run the same command with \"sh -s -- --remove\" in place of \"sh\"."
}

remove() {
    [ -f "$SERVICE" ] || fail "phobos is not installed as a service"
    get /server/info >/dev/null || [ "$force" = 1 ] || fail "phobos does not run, so Forge-X cannot be told to start Moonraker. Start it, or add --force."
    choose_at_boot moonraker
    stop phobos || fail "phobos does not stop"
    rm -f "$SERVICE"
    service moonraker start
    wait_for_answer || fail "Moonraker does not answer"
    say "Moonraker runs again. The program is still in $DATA/phobos, and you can delete it."
}

main() {
    version='' force=0 action=install new='' undo='' old='' backup='' info='' found=''
    for option in "$@"; do
        case $option in
            --remove) action=remove ;;
            --force) force=1 ;;
            v[0-9]*.[0-9]*.[0-9]*) version=$option ;;
            *) fail "unknown option $option. Use vX.Y.Z, --remove or --force." ;;
        esac
    done
    case $version in *[!v0-9.]*) fail "not a release: $version" ;; esac
    [ "$(id -u)" = 0 ] || fail "run this as root on the printer"
    [ "$(uname -m)" = armv7l ] || fail "this is not an Adventurer 5M. Run it on the printer, not on your computer."
    [ -x "$FX/opt/config/mod/.root/S65moonraker" ] || fail "Forge-X is not installed here"
    trap finish EXIT
    trap 'exit 1' INT TERM HUP
    check_idle
    $action
}

main "$@"
