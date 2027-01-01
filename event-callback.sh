#!/bin/bash

shopt -s extglob nullglob

log(){ echo "$*"; } >&2

if ! enable -f fltexpr fltexpr; then
    log "Failed to enable loadable module fltexpr."
    exit 1
fi

# colors: C0..9.
CR='\e[0m'
for i in {0..9}; do
    declare -- "C$i"="\e[38;5;${i}m"
done

debug=0
timeout=5
lockfile=/var/lock/event-callback.lock

# https://github.com/util-linux/util-linux/commit/8a0dc11a5b204c7d43adae9f42abcebe41c5b66e
if ! exec 3> "$lockfile" || ! flock -x -w "$timeout" --fcntl 3; then
    log "Error: Could not obtain a lock."
    exit 1
fi

opt_path=/opt/event-callback api_path=$opt_path/api

# static API (use: touch -a <api>).
declare -A API=(
    [$api_path/help]="help: API: info, help, kill, name, version."
    [$api_path/info]="Info: Event monitor with callback hooks."
    [$api_path/kill]="Quit..."
    [$api_path/name]="Name: event-callback"
    [$api_path/version]="Version: 0.1"
)

# shellcheck disable=SC2174
mkdir -m 0755 -p "$opt_path" &&
mkdir -m 0750 -p "$api_path" &&
touch "${!API[@]}" || {
    log "Could not create event-callback directories."
    exit 1
}

# create fifo's.
for i in "$opt_path"/{event,slave}.fifo; do
    [[ -p "$i" ]] ||
         mkfifo -m 0660 "$i"
done

# Default timers in seconds (precision = µs).
declare -A X=() I=() C=() T=(
    [R1]=0.2 [R2]=0.2 [R3]=0.2 [D1]=0.5 [D2]=0.5 [D3]=1
)

# Add something to monitor...
mapfile -t events < <(
    readlink -e -- /dev/input/by-id/usb-Logitech_USB_Receiver-if02-event-{kbd,mouse}
)
wait "$!" || {
    log "Error: readlink failed!"
    exit 1
}

# Custom idle timers.
I[${events[0]}]=2 # I[${events[1]}]=1

# Custom callback timers.
C[${events[1]}]=6

for i in /sys/class/input/js0/device/event*; do
    events+=(/dev/input/"${i##*/}") I[${events[2]}]=2
    break
done

# (Remember to change the global /dev/input/event/* timers).
declare -a WATCH_PATH=("$api_path") WATCH_EVENT=("${events[@]}")

# Add background watchers.
# shellcheck disable=SC2294
add_watch(){
    coproc "$1" { eval "${@:3}"; } > "$opt_path/$2"
}

add_watch W1 event.fifo \
inotifywait -e access -rqm --format %w%f "${WATCH_PATH[@]}" "${WATCH_EVENT[0]}"

# Inherit realtime epoch from monitor.
add_watch W2 slave.fifo access-watch "${WATCH_EVENT[@]:1}" "|" sed -u -n "1~2p"

## Main START ##

# Send sigpipe to GPID (...to close inotifywait on exit).
signal_coproc(){
    kill -s PIPE -- -$$
}
trap signal_coproc EXIT

# Event queue:
# Consolidate duplicate entries and
# flush buffer after `-t time`.
# Serialize response as a `declare -p` statement.
coproc event_queue {
    declare -a t=()
    declare -A queue=() print=()
    while read -r "${t[@]}" event E || (($? > 128)); do
        if [[ $event = @(*/hook/*|*/api/*) ]]; then
            declare -p print=([$event]=${E:-$EPOCHREALTIME})
        else
            if [[ -n $event && ! -v queue[$event] ]]; then
                queue[$event]=${E:-$EPOCHREALTIME}
                declare -p print=([$event]=${queue[$event]})
            fi
            for e in "${!queue[@]}"; do
                fltexpr "EPOCHREALTIME - ${queue[$e]} > T[D1]" \
                    && { declare -p print=([$e]=${queue[$e]}); unset 'queue[$e]'; }
            done
        fi
        if ((${#queue[@]} < 1)); then unset t; else t=(-t "${T[R1]}"); fi
    done
} <> "$opt_path"/event.fifo

# Add a second slave queue.
# shellcheck disable=SC2034
coproc slave_queue {
    declare -a t=()
    declare -A queue=()
    while read -r "${t[@]}" event E || (($? > 128)); do
        [[ -n $event && ! -v queue[$event] ]] \
            && { queue[$event]=${E:-$EPOCHREALTIME}; echo "$event" "${queue[$event]}"; }
        for e in "${!queue[@]}"; do
            fltexpr "EPOCHREALTIME - ${queue[$e]} > T[D2]" \
                && { echo "$e" "${queue[$e]}"; unset 'queue[$e]'; }
        done
        if ((${#queue[@]} < 1)); then unset t; else t=(-t "${T[R2]}"); fi
    done
} <> "$opt_path"/slave.fifo > "$opt_path"/event.fifo


# Hook worker:
# Create busy, idle and callback hooks for $event's.
coproc hook_worker {
    declare -a t=()
    declare -A work=() callback=()
    while read -r "${t[@]}" event E || (($? > 128)); do
        if [[ -n $event ]]; then
            if [[ ! -v work[$event] ]]; then
                echo "$event/hook/busy"; callback[$event]=${E:-$EPOCHREALTIME}
            fi
            work[$event]=${E:-$EPOCHREALTIME}
        fi
        for e in "${!work[@]}"; do
            if fltexpr "EPOCHREALTIME - ${work[$e]} > ${I[$e]:-${T[D3]}}"; then
                echo "$e/hook/idle"; unset 'work[$e]'
            else
                if [[ -v C[$e] && -v callback[$e] ]]; then
                    fltexpr "EPOCHREALTIME - ${callback[$e]} > ${C[$e]}" \
                        && { echo "$e/hook/callback"; callback[$e]=$EPOCHREALTIME; }
                fi
            fi
        done
        if ((${#work[@]} < 1)); then unset t; else t=(-t "${T[R3]}"); fi
    done
} > "$opt_path"/event.fifo

# API function:
# Output some information.
api_func(){
    local -n __e__=$1
    local -g API CR C7 api_path
    case $__e__ in
        "$api_path"/kill)
            EXIT=1 ;&
        "$api_path"/@(info|name|version))
            printf '%b%s%b\n' "$C7" "${API[$__e__]}" "$CR" ;;
        "$api_path"/+([^/]))
            printf '%b%s%b\n' "$C7" "API - Unknown?" "$CR" ;;
    esac
    return "${EXIT:-0}"
}

# Hook function:
# Print colored message for busy, idle and callback hooks.
# shellcheck disable=SC2206
hook_func(){
    local -n __e__=$1
    local -g CR C2 C4 C9 X
    local -a a
    local -- e
    IFS=/ read -raa <<< "$__e__" && e=${a[3]^}
    case $__e__ in
        */busy)
            printf '%(%F %T)T %b%s%b\n' -1 "$C2" "$e busy hook activated $((++X[$__e__])) time(s)." "$CR" ;;
        */idle)
            printf '%(%F %T)T %b%s%b\n' -1 "$C9" "$e idle." "$CR" ;;
        */callback)
            printf '%(%F %T)T %b%s%b\n' -1 "$C4" "$e callback." "$CR" ;;
    esac
    return "${EXIT:-0}"
}

# Queue function:
# Delegate queue events to the respective function.
queue_func(){
    local -- event
    local -n __q__=$1
    local -g api_path
    for event in "${!__q__[@]}"; do
        case $event in
            /dev/input/event*/hook/*)
                hook_func event ;;
            /dev/input/event*)
                echo "$event" "${__q__[$event]}" >&"${hook_worker[1]}" ;;
            "$api_path"/*)
                api_func event ;;
        esac
    done
    return "${EXIT:-0}"
}

# Queue reader:
# eval `declare -p` statement.
while read -r -u "${event_queue[0]}" buffer; do
    ((debug == 1)) \
        && log "$buffer"
    if [[ $buffer =~ ^declare\ ..\ ([^=]+)= ]]; then
        case ${BASH_REMATCH[1]} in
            print) eval "$buffer"; queue_func print || exit 1 ;;
        esac
    fi
done
