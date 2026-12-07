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
# Each node is recreated from its own compose file, the same as running by hand
#   docker compose -f /opt/pg-node/docker-compose.yml down --remove-orphans
#   docker compose -f /opt/pg-node/docker-compose.yml up -d
# The compose file, project and directory come from the container's compose
# labels, so edits to .env / docker-compose.yml are applied. The file is checked
# (docker compose config) before "down", so a broken file never takes a node down.
# Only running nodes are touched: a node you stopped on purpose stays stopped.
#
# https://github.com/xmohammad1/pg-node-auto-restart
set -euo pipefail

VERSION=1.1.0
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
GAP=90             # seconds between nodes when one server runs several

COMPOSE=()         # docker compose (v2) or docker-compose (v1); cmd_run sets it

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
        --container NAME  restart only the node in this container (repeatable);
                          --container auto = every running pasarguard/node container
        --gap SEC         seconds between nodes on the same server (default 90)
  status              schedule, next run (Tehran + UTC), last runs
  run [--dry-run]     restart now: docker compose down --remove-orphans, then up -d;
                      --dry-run checks the compose file and shows the commands only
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

label() {  # CONTAINER KEY -> value of that label, empty if the container has none
    docker inspect -f "{{index .Config.Labels \"$2\"}}" "$1"
}

# settled ID... : every container must still be up $SETTLE seconds later, without
# having crashed and been restarted by its restart policy in between.
settled() {
    local id name running now bad=0
    local -A t0=()
    for id; do t0[$id]=$(docker inspect -f '{{.State.StartedAt}}' "$id" 2>/dev/null || true); done
    sleep "$SETTLE"
    for id; do
        name="" running="" now=""
        read -r name running now < <(docker inspect -f '{{.Name}} {{.State.Running}} {{.State.StartedAt}}' "$id" 2>/dev/null) || true
        name=${name#/}
        if [[ $running != true || $now != "${t0[$id]}" ]]; then
            log "${name:-$id}: NOT healthy (running=${running:-gone}, crashed and restarted=$([[ -n $now && $now != "${t0[$id]}" ]] && echo yes || echo no))"
            bad=1
        fi
    done
    return "$bad"
}

# A container that docker compose did not create: restart it in place.
restart_one() {  # NAME DRY
    local c=$1 dry=$2 t0 took
    if (( dry )); then
        log "$c: not created by docker compose, would run: docker restart $c (dry run)"
        return 0
    fi
    log "$c: not created by docker compose, docker restart"
    t0=$SECONDS
    if ! docker restart "$c" >/dev/null; then
        log "$c: docker restart FAILED"
        return 1
    fi
    took=$(( SECONDS - t0 ))
    settled "$c" || return 1
    log "$c: restarted in ${took}s, still up ${SETTLE}s later"
}

# Recreate the compose project the container belongs to:
#   docker compose ... down --remove-orphans; docker compose ... up -d
recreate() {  # CONTAINER DRY
    local c=$1 dry=$2 project wd files envs f cmd out names t0 took list=() args=() ids=()
    project=$(label "$c" com.docker.compose.project)
    wd=$(label "$c" com.docker.compose.project.working_dir)
    files=$(label "$c" com.docker.compose.project.config_files)
    envs=$(label "$c" com.docker.compose.project.environment_file)
    if [[ -z $files ]]; then
        log "$c: compose project '$project' has no compose file on record"
        restart_one "$c" "$dry"
        return
    fi
    if (( ${#COMPOSE[@]} == 0 )); then
        log "$project: docker compose not found, node left running"
        return 1
    fi

    # The project name, directory, files and env files the node was started with,
    # so down and up act on exactly that project.
    args=(-p "$project")
    [[ -z $wd ]] || args+=(--project-directory "$wd")
    IFS=, read -ra list <<<"$files"
    for f in "${list[@]}"; do
        [[ $f == /* || -z $wd ]] || f=$wd/$f
        args+=(-f "$f")
    done
    if [[ -n $envs ]]; then
        IFS=, read -ra list <<<"$envs"
        for f in "${list[@]}"; do
            [[ $f == /* || -z $wd ]] || f=$wd/$f
            args+=(--env-file "$f")
        done
    fi
    cmd=$(printf '%q ' "${COMPOSE[@]}" "${args[@]}")
    names=$(docker ps --filter "label=com.docker.compose.project=$project" --format '{{.Names}}' | paste -sd' ' -)

    # After "down", a compose file or .env that no longer loads would keep the
    # node down until someone notices. Check it while the node is still up.
    if ! out=$("${COMPOSE[@]}" "${args[@]}" config -q 2>&1); then
        log "$project: compose config does not load, node left running: $(paste -sd' ' - <<<"$out")"
        return 1
    fi
    if (( dry )); then
        log "$project: would recreate $names (dry run):"
        log "  ${cmd}down --remove-orphans"
        log "  ${cmd}up -d"
        return 0
    fi

    log "$project: recreating $names"
    t0=$SECONDS
    log "$project: ${cmd}down --remove-orphans"
    "${COMPOSE[@]}" "${args[@]}" down --remove-orphans \
        || log "$project: down FAILED, running up -d anyway"
    log "$project: ${cmd}up -d"
    if ! "${COMPOSE[@]}" "${args[@]}" up -d; then
        log "$project: up -d FAILED, trying again in 10s"
        sleep 10
        if ! "${COMPOSE[@]}" "${args[@]}" up -d; then
            log "$project: up -d FAILED again, the node is DOWN"
            return 1
        fi
    fi
    took=$(( SECONDS - t0 ))
    mapfile -t ids < <(docker ps -aq --filter "label=com.docker.compose.project=$project" \
                                    --filter label=com.docker.compose.oneoff=False)
    if (( ${#ids[@]} == 0 )); then
        log "$project: no container after up -d"
        return 1
    fi
    settled "${ids[@]}" || return 1
    log "$project: recreated in ${took}s, still up ${SETTLE}s later"
}

cmd_run() {
    local dry=0 c key project running failed=0 first=1 targets=()
    local -A seen=()
    [[ ${1:-} == --dry-run ]] && dry=1
    need_root
    command -v docker >/dev/null || die "docker not found"
    load_conf
    if (( ! dry )); then
        exec 9>"$LOCK"
        flock -n 9 || die "another run is in progress"
    fi
    if docker compose version >/dev/null 2>&1; then
        COMPOSE=(docker compose)
    elif command -v docker-compose >/dev/null; then
        COMPOSE=(docker-compose)
    fi
    mapfile -t targets < <(find_targets)
    if (( ${#targets[@]} == 0 )); then
        log "no running pasarguard/node container found, nothing to do"
        return 0
    fi
    for c in "${targets[@]}"; do
        if ! running=$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null); then
            log "$c: no such container, skipped"
            continue
        fi
        if [[ $running != true ]]; then
            log "$c: not running (stopped on purpose?), left alone"
            continue
        fi
        project=$(label "$c" com.docker.compose.project) || project=""
        key=${project:+compose:$project}
        key=${key:-$c}
        [[ -z ${seen[$key]:-} ]] || continue   # its compose project was already recreated
        seen[$key]=1
        if (( ! first )); then
            log "waiting ${GAP}s before the next node"
            (( dry )) || sleep "$GAP"
        fi
        first=0
        if [[ -n $project ]]; then
            recreate "$c" "$dry" || failed=1
        else
            restart_one "$c" "$dry" || failed=1
        fi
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
