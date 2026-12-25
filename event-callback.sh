#!/bin/bash
#

shopt -s extglob nullglob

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
    echo "Error: Could not obtain a lock."
    exit 1
fi

# static API structure (use: touch -a <api>).
declare -A API=(
    [/opt/event-callback/api/help]="help: API: info, help, kill, name, version."
    [/opt/event-callback/api/info]="Info: Event monitor with busy/idle callback."
    [/opt/event-callback/api/kill]="Quit..."
    [/opt/event-callback/api/name]="Name: event-callback"
    [/opt/event-callback/api/version]="Version: 0.1"
)

# Create file structure.
# shellcheck disable=SC2174
mkdir -m 0750 -p /opt/event-callback/api && touch "${!API[@]}" || exit 1

# create fifo.
test -p /opt/event-callback/event.fifo || mkfifo -m 0660 "$_"

# Default timers (RT = s, * = µs).
declare -A E=() F=() T=( \
    [RT]=0.1 [D1]=200000 [D2]=300000 \
)

# Add something to monitor...
mapfile -t events < <( \
    readlink -e -- /dev/input/by-id/usb-Logitech_USB_Receiver-if02-event-{kbd,mouse} \
)
wait "$!" || { echo "Error: readlink failed!"; exit $?; }

# Idle timers.
E[${events[0]}]=1000000 E[${events[1]}]=500000

# Callback timers.
F[${events[1]}]=5000000

for i in /sys/class/input/js0/device/event*; do
    events+=(/dev/input/"${i##*/}") E[${events[2]}]=2000000; break
done

# Inotify file monitor
# (Remember to change the global /dev/input/event/* timers).
declare -a WATCH_API=("${!API[@]}") WATCH_EVENT=("${events[@]}")

## Main START ##

# Watch for api and input events.
# shellcheck disable=SC2294
add_watch(){
    coproc "$1" {
        eval "${@:2}"
    } > /opt/event-callback/event.fifo
}
add_watch W1 inotifywait -e access -qm --format %w "${WATCH_API[@]}"
add_watch W2 inotifywait -e access -qm --format %w "${WATCH_EVENT[@]}" "|" sed -u -n "1~2p"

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
    declare -A queue=()
    while read -r event; do
        queue=()
        ET=${EPOCHREALTIME/.}
        while :; do
            [[ -n $event ]] || { read -r -t "${T[RT]}" event || unset event; }
            if [[ $event = @(*/hook/*|*/api/*) ]]; then
                echo "declare -A queue=([$event]=${queue[$event]})"
            else
                ER=${EPOCHREALTIME/.}
                [[ -n $event ]] && { [[ -v queue[$event] ]] || queue[$event]=$ER; }
                if ((ER - ET > T[D1])); then
                    for event in "${!queue[@]}"; do
                        if ((ER - queue[$event] > T[D1])); then
                            echo "declare -A queue=([$event]=${queue[$event]})"; unset "queue[$event]"
                        fi
                    done
                fi
            fi
            # shellcheck disable=SC2015
            ((${#queue[@]} > 0)) && unset event || break
        done
    done
} < /opt/event-callback/event.fifo

# Hook worker:
# Create busy, idle and callback hooks for $event's.
coproc hook_worker {
    declare -A work=() callback=()
    while read -r event; do
        while :; do
               [[ -n $event ]] || { read -r -t "${T[RT]}" event || unset event; }
            ER=${EPOCHREALTIME/.}
            if [[ -n $event ]]; then
                if [[ ! -v work[$event] ]]; then
                    echo "$event/hook/busy"; callback[$event]=${EPOCHREALTIME/.}
                fi
                work[$event]=$ER
            fi
            for event in "${!work[@]}"; do
                if ((ER - work[$event] > ${E[$event]:-${T[D2]}})); then
                    echo "$event/hook/idle"; unset "work[$event]"
                else
                    if [[ -v F[$event] && -v callback[$event] ]]; then
                        ((ER - callback[$event] > F[$event])) && { \
                        echo "$event/hook/callback"; callback[$event]=${EPOCHREALTIME/.}; }
                    fi
                fi
            done
            # shellcheck disable=SC2015
            ((${#work[@]} > 0)) && unset event || break
        done
    done
} > /opt/event-callback/event.fifo

# API:
# Output some information.
api_func(){
    local -n __e__=$1
    local -g API CR C7

    case $__e__ in
        */kill)
            EXIT=1 ;&
        */@(info|name|version))
            printf '%b%s%b\n' "$C7" "${API[$__e__]}" "$CR" ;;
    esac
    return "${EXIT:-0}"
}

declare -A X=()

# Hook:
# Print colored message for busy/idle hooks.
# shellcheck disable=SC2206
hook_func(){
    local -n __e__=$1
    local -g CR C2 C4 C9 X
    local -a a
    local -- b
    IFS=/ a=($__e__) b=${a[*]:(-3):1}

    case $__e__ in
        */busy)
            printf '%(%F %T)T %b%s%b\n' -1 "$C2" "${b^} busy hook activated $((++X[$__e__])) time(s)." "$CR" ;;
        */idle)
            printf '%(%F %T)T %b%s%b\n' -1 "$C9" "${b^} idle." "$CR" ;;
        */callback)
            printf '%(%F %T)T %b%s%b\n' -1 "$C4" "${b^} callback." "$CR" ;;
    esac
    return "${EXIT:-0}"
}

# Queue function:
# Delegate queue events to its respective function.
queue_func(){
    local -n __q__=$1
    local -- event

    for event in "${!__q__[@]}"; do
        case $event in
            /dev/input/event*/hook/*)
                hook_func event ;;
            /dev/input/event*)
                echo "$event" >&"${hook_worker[1]}" ;;
            /opt/event-callback/api/*)
                api_func event ;;
        esac
    done
    return "${EXIT:-0}"
}

# Queue reader:
# eval `declare -p` statement.
while read -r -u "${event_queue[0]}" buffer; do
    ((debug == 1)) && \
        echo "$buffer"
    if [[ $buffer =~ ^declare\ ..\ ([^=]+)= ]]; then
        case ${BASH_REMATCH[1]} in
            queue) eval "$buffer"; queue_func queue || exit 1 ;;
        esac
    fi
done
