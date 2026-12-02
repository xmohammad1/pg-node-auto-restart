#!/usr/bin/env bash
# pg-node-auto-restart.sh
#
# Restarts the PasarGuard node container(s) once a night at a random moment
# inside a Tehran-time window (default 04:00-06:00). systemd draws a new random
# moment every night (RandomizedDelaySec), so servers never keep a shared time.
#
#   bash pg-node-auto-restart.sh install                  random moment, 04:00-05:59 Tehran
#   bash pg-node-auto-restart.sh install --slot 7/40      node 7 of 40: own slot, random inside it
#   bash pg-node-auto-restart.sh install --from 03:30 --to 05:30 --container pg-node
#   pg-node-auto-restart status                           schedule, next run, last runs
#   pg-node-auto-restart run [--dry-run]                  restart now (what the timer runs)
#   pg-node-auto-restart uninstall
#
# Only containers that are running get restarted: a node you stopped on purpose
# stays stopped. The container is restarted in place (docker restart), so edits
# to .env / docker-compose.yml are NOT applied by this job (pg-node restart does).
#
# https://github.com/xmohammad1/pg-node-auto-restart
set -euo pipefail

VERSION=1.0.0
NAME=pg-node-auto-restart
REPO_RAW=${PG_NODE_AUTO_RESTART_URL:-https://raw.githubusercontent.com/xmohammad1/pg-node-auto-restart/main/pg-node-auto-restart.sh}
BIN=/usr/local/bin/$NAME
CONF=/etc/default/$NAME
SERVICE=/etc/systemd/system/$NAME.service
TIMER=/etc/systemd/system/$NAME.timer
LOCK=/run/$NAME.lock
IR_TZ=Asia/Tehran
IMAGE_RE='(^|/)pasarguard/node([:@]|$)'
SETTLE=20          # seconds a restarted container must stay up to count as healthy

# Settings. install writes them to $CONF; install (again) and run read them back.
FROM=04:00         # window start, Tehran time
TO=06:00           # window end, Tehran time
SLOT=""            # K/N = this node's slot; empty = random moment in the whole window
CONTAINERS=""      # empty = every running container whose image is pasarguard/node
GAP=90             # seconds between containers when one server runs several

say() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '%s Tehran  %s\n' "$(TZ=$IR_TZ date '+%F %T')" "$*"; }
need_root() { [[ $EUID -eq 0 ]] || die "run as root"; }
load_conf() {
    # shellcheck disable=SC1090
    if [[ -r $CONF ]]; then . "$CONF"; fi
}

usage() {
    cat <<EOF
$NAME $VERSION - restart pg-node at a random moment every night (Tehran time)

  install [options]   install or update; without options keeps the saved settings
        --from HH:MM      window start, Tehran time (default 04:00)
        --to HH:MM        window end, Tehran time (default 06:00)
        --slot K/N        this is node K of N: the window is cut into N equal slots
                          and this node restarts at a random moment inside slot K,
                          so no two nodes ever overlap (at least 1-2 min apart)
        --random          drop the slot: random moment in the whole window (default)
        --container NAME  restart only this container (repeatable);
                          --container auto = every running pasarguard/node container
        --gap SEC         seconds between containers on the same server (default 90)
  status              schedule, next run (Tehran + UTC), last runs
  run [--dry-run]     restart now; --dry-run only shows what would be restarted
  uninstall           remove timer, service, settings and $BIN
EOF
}

# ---------------------------------------------------------------- time math --

hm_to_sec() {  # HH:MM -> seconds after midnight
    [[ $1 =~ ^([01]?[0-9]|2[0-3]):([0-5][0-9])$ ]] || die "bad time '$1' (want HH:MM)"
    echo $(( 10#${BASH_REMATCH[1]} * 3600 + 10#${BASH_REMATCH[2]} * 60 ))
}

sec_to_hms() {  # seconds after midnight (may pass 24h) -> HH:MM:SS
    local s=$(( $1 % 86400 ))
    printf '%02d:%02d:%02d' $(( s / 3600 )) $(( s / 60 % 60 )) $(( s % 60 ))
}

# plan FROM TO [K/N] -> sets START (s after midnight, Tehran), SPREAD (s), GUARD (s)
plan() {
    local f t win k n len
    f=$(hm_to_sec "$1"); t=$(hm_to_sec "$2")
    win=$(( (t - f + 86400) % 86400 ))
    (( win >= 600 )) || die "window must be at least 10 minutes"
    if [[ -n ${3:-} ]]; then
        [[ $3 =~ ^([0-9]+)/([0-9]+)$ ]] || die "--slot wants K/N, e.g. 7/40"
        k=$(( 10#${BASH_REMATCH[1]} )); n=$(( 10#${BASH_REMATCH[2]} ))
        (( n >= 1 && k >= 1 && k <= n )) || die "--slot: need 1 <= K <= N"
        len=$(( win / n ))
        (( len >= 40 )) || die "--slot: $n slots in this window leaves only ${len}s each (need >= 40s)"
        GUARD=$(( len / 2 < 120 ? len / 2 : 120 ))
        START=$(( f + (k - 1) * len ))
        SPREAD=$(( len - GUARD ))
    else
        GUARD=0
        START=$f
        SPREAD=$(( win - 60 ))
    fi
}

# OnCalendar= line for HH:MM:SS Tehran. Old systemd (< 235) has no time zones in
# calendar specs; there the same moment is written in the server's local time.
oncalendar() {
    if systemd-analyze calendar "*-*-* $1 $IR_TZ" >/dev/null 2>&1; then
        echo "*-*-* $1 $IR_TZ"
    else
        echo "*-*-* $(date -d "TZ=\"$IR_TZ\" $(TZ=$IR_TZ date +%F) $1" +%T)"
    fi
}

# ---------------------------------------------------------------- restart --

find_targets() {
    if [[ -n ${CONTAINERS:-} ]]; then
        # shellcheck disable=SC2086
        printf '%s\n' $CONTAINERS   # word splitting on purpose
        return 0
    fi
    # Config.Image keeps the name even after a newer image took over the tag
    # (docker ps would print a bare image id then).
    local ids; ids=$(docker ps -q)
    [[ -n $ids ]] || return 0
    # shellcheck disable=SC2086
    docker inspect -f '{{.Name}}{{"\t"}}{{.Config.Image}}' $ids | while IFS=$'\t' read -r name img; do
        if [[ $img =~ $IMAGE_RE ]]; then
            printf '%s\n' "${name#/}"
        fi
    done
}

restart_one() {  # NAME DRY
    local c=$1 dry=$2 running started now t0 took
    running=$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null) \
        || { log "$c: no such container, skipped"; return 0; }
    if [[ $running != true ]]; then
        log "$c: not running (stopped on purpose?), left alone"
        return 0
    fi
    if (( dry )); then
        log "$c: would be restarted now (dry run)"
        return 0
    fi
    log "$c: restarting"
    t0=$SECONDS
    if ! docker restart "$c" >/dev/null; then
        log "$c: docker restart FAILED"
        return 1
    fi
    took=$(( SECONDS - t0 ))
    started=$(docker inspect -f '{{.State.StartedAt}}' "$c")
    sleep "$SETTLE"
    read -r running now < <(docker inspect -f '{{.State.Running}} {{.State.StartedAt}}' "$c")
    if [[ $running == true && $now == "$started" ]]; then
        log "$c: restarted in ${took}s, still up ${SETTLE}s later"
    else
        log "$c: NOT healthy after restart (running=$running, crashed and restarted=$([[ $now != "$started" ]] && echo yes || echo no))"
        return 1
    fi
}

cmd_run() {
    local dry=0 c failed=0 first=1 targets=()
    [[ ${1:-} == --dry-run ]] && dry=1
    need_root
    command -v docker >/dev/null || die "docker not found"
    load_conf
    if (( ! dry )); then
        exec 9>"$LOCK"
        flock -n 9 || die "another run is in progress"
    fi
    mapfile -t targets < <(find_targets)
    if (( ${#targets[@]} == 0 )); then
        log "no running pasarguard/node container found, nothing to do"
        return 0
    fi
    for c in "${targets[@]}"; do
        if (( ! first )); then
            log "waiting ${GAP}s before the next container"
            (( dry )) || sleep "$GAP"
        fi
        first=0
        restart_one "$c" "$dry" || failed=1
    done
    return "$failed"
}

# ---------------------------------------------------------------- install --

# Started from a pipe (bash <(curl ...) or curl ... | bash): install the published
# script and hand over to it, so the code that installs is the code that stays.
install_from_pipe() {
    local tmp v
    command -v curl >/dev/null || die "curl not found"
    tmp=$(mktemp) || die "cannot create a temp file (is /tmp full?)"
    if ! curl -fsSL --max-time 60 "$REPO_RAW" -o "$tmp" \
        || ! head -n 1 "$tmp" | grep -q '^#!.*bash' \
        || ! grep -q "^NAME=$NAME\$" "$tmp" \
        || ! bash -n "$tmp"; then
        rm -f "$tmp"
        die "$REPO_RAW did not return a valid $NAME.sh"
    fi
    v=$(sed -n 's/^VERSION=//p' "$tmp" | head -n 1)
    if [[ $v != "$VERSION" ]]; then
        rm -f "$tmp"
        die "you ran $NAME $VERSION but $REPO_RAW is ${v:-unversioned}; to install the copy you ran, run it again with PG_NODE_AUTO_RESTART_URL=<the URL you used>"
    fi
    install -D -m 0755 "$tmp" "$BIN"
    rm -f "$tmp"
    exec bash "$BIN" install "$@"
}

cmd_install() {
    local src desc found
    src=${BASH_SOURCE[0]:-}
    case ${1:-} in -h|--help) usage; return 0 ;; esac
    need_root
    if [[ -z $src || ! -f $src ]]; then
        install_from_pipe "$@"
    fi
    command -v systemctl >/dev/null || die "systemd is required"
    command -v docker >/dev/null || die "docker not found"
    TZ=$IR_TZ date >/dev/null 2>&1 && [[ -e /usr/share/zoneinfo/$IR_TZ ]] \
        || die "time zone $IR_TZ missing (apt install tzdata)"

    load_conf   # a reinstall without options keeps the saved settings
    local new_containers=() set_containers=0
    while (( $# )); do
        case $1 in
            --from)      FROM=${2:?--from needs HH:MM}; shift 2 ;;
            --to)        TO=${2:?--to needs HH:MM}; shift 2 ;;
            --slot)      SLOT=${2:?--slot needs K/N}; shift 2 ;;
            --random)    SLOT=""; shift ;;
            --container) set_containers=1
                         [[ ${2:?--container needs a name} == auto ]] || new_containers+=("$2")
                         shift 2 ;;
            --gap)       GAP=${2:?--gap needs seconds}; shift 2 ;;
            -h|--help)   usage; return 0 ;;
            *)           die "unknown option '$1' (see --help)" ;;
        esac
    done
    (( set_containers )) && CONTAINERS="${new_containers[*]-}"
    [[ $GAP =~ ^[0-9]+$ ]] || die "--gap wants seconds"
    plan "$FROM" "$TO" "$SLOT"

    [[ $(readlink -f "$src") == "$BIN" ]] || install -D -m 0755 "$src" "$BIN"

    cat >"$CONF" <<EOF
# $NAME settings. Change them by running install again with options
# (see: $NAME install --help); install without options keeps them.
FROM=$FROM
TO=$TO
SLOT="$SLOT"
CONTAINERS="$CONTAINERS"
GAP=$GAP
EOF

    desc="random moment $(sec_to_hms "$START")-$(sec_to_hms $(( START + SPREAD ))) Tehran"
    [[ -z $SLOT ]] || desc="slot $SLOT, $desc"

    cat >"$SERVICE" <<EOF
[Unit]
Description=Restart PasarGuard node container(s)
After=docker.service

[Service]
Type=oneshot
ExecStart=$BIN run
TimeoutStartSec=30min
EOF

    cat >"$TIMER" <<EOF
[Unit]
Description=Nightly pg-node restart ($desc)

[Timer]
OnCalendar=$(oncalendar "$(sec_to_hms "$START")")
RandomizedDelaySec=$SPREAD
AccuracySec=1s
Persistent=false

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload
    systemctl enable "$NAME.timer" >/dev/null 2>&1
    systemctl restart "$NAME.timer"   # also draws a fresh random moment

    found=$(find_targets | paste -sd' ' -)
    say "installed $BIN $VERSION"
    say "containers: ${found:-(no pasarguard/node container running right now)}"
    cmd_status
}

cmd_status() {
    local next ir utc
    if ! systemctl is-enabled "$NAME.timer" >/dev/null 2>&1; then
        say "$NAME is not installed"
        return 1
    fi
    say "schedule : $(systemctl show -p Description --value "$NAME.timer" | sed 's/^Nightly pg-node restart (//; s/)$//')"
    next=$(systemctl show -p NextElapseUSecRealtime --value "$NAME.timer")
    if ir=$(TZ=$IR_TZ date -d "$next" '+%F %T' 2>/dev/null) && utc=$(date -u -d "$next" '+%T' 2>/dev/null); then
        say "next run : $ir Tehran  ($utc UTC)"
    else
        say "next run : ${next:-unknown}"
    fi
    say "last runs:"
    journalctl -u "$NAME.service" -o cat --no-pager -n 30 2>/dev/null | grep -E 'Tehran' | tail -n 8 | sed 's/^/  /' \
        || say "  (none yet)"
}

cmd_uninstall() {
    need_root
    systemctl disable --now "$NAME.timer" >/dev/null 2>&1 || true
    rm -f "$TIMER" "$SERVICE" "$CONF"
    systemctl daemon-reload
    rm -f "$BIN"
    say "$NAME removed"
}

main() {
    case ${1:-} in
        install)   shift; cmd_install "$@" ;;
        run)       shift; cmd_run "$@" ;;
        status)    cmd_status ;;
        uninstall) cmd_uninstall ;;
        -v|--version) say "$VERSION" ;;
        ""|-h|--help|help) usage ;;
        *) usage >&2; exit 1 ;;
    esac
}

if [[ ${BASH_SOURCE[0]:-$0} == "$0" ]]; then   # not when sourced for tests
    main "$@"
fi
