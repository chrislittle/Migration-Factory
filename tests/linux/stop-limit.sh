# shellcheck shell=bash
# LINUX-TEST-STOP-NO-LIMIT-1: the one way a Linux test stops a process that
# it started (a test server, a call under a bound), with a limit on each wait
# (sourced by tests/linux/guest-http-limit.test.sh and
# tests/linux/package-manager-limit.test.sh; tested by
# tests/linux/stop-limit.test.sh).
#
# Before, each test sent TERM and then waited with no limit: a server or a
# call that ignored TERM held the Linux CI job until the job's own limit.
# Now each wait has a limit, and KILL follows TERM. The clock is
# /proc/uptime, which only moves forward (date can move back); Linux, WSL and
# Git's bash all have it. Each wait also ends after 10 tries for each second
# of its limit (a second limit, if the clock does not move).
#
#   ts_now                    sets TS_NOW (ms on the clock); 1 with no clock
#   ts_wait_gone <ms> <pid>.. 0 when each process is gone, 1 at the limit
#   ts_stop <pid> [<seconds>] TERM, a wait of <seconds> (default 5), KILL,
#                             a wait of TS_KILL_SECONDS (5); then the wait
#                             that reaps the process, only when it is gone
#   ts_id <pid>               sets TS_ID: the start time of the process
#   ts_tree <pid>             every process under it (needs pgrep)
#
# ts_stop also stops every process under the one it stops (its children,
# their children, and so on), where there is pgrep (Git's bash has none): a
# subshell can end on TERM and leave a child or a grandchild that ignores
# TERM. It reads the tree before the TERM, and again at each try of each
# wait: a process that one of them starts after the first read gets the
# signal of that time (TERM, then KILL) and is waited for too. It sets
# TS_HOW: gone (it had ended), term, kill, or left (it did not end after
# KILL; ts_stop then returns 1).
#
# A process id can name another process after the one it named ends. So
# ts_stop records the start time of each process (field 22 of
# /proc/<pid>/stat) before the TERM, and a process whose start time changed
# counts as gone: it gets no later signal, and no wait waits for it. Where
# /proc/<pid>/stat cannot be read, the id alone names the process.
TS_TERM_SECONDS_DEFAULT=5
TS_KILL_SECONDS=5
TS_CLOCK="${TS_UPTIME_FILE:-/proc/uptime}"

ts_now() {
    local u f
    u=""
    read -r u _ 2>/dev/null < "$TS_CLOCK"
    case "$u" in '' | *[!0-9.]*) TS_NOW=""; return 1 ;; esac
    f=${u#*.}; [ "$f" = "$u" ] && f=0; f="${f}00"
    TS_NOW=$(( 10#${u%%.*} * 1000 + 10#${f:0:2} * 10 ))
}

# ts_id <pid>: sets TS_ID to the start time of the process, or "" when it
# cannot be read. The name in field 2 can hold spaces and ")", so the fields
# are read after the last ")". With no fork: the waits call it often.
ts_id() {
    local s="" f
    TS_ID=""
    { read -r s < "/proc/$1/stat"; } 2>/dev/null || return 1
    s=${s##*) }
    read -r -a f <<< "$s"
    TS_ID=${f[19]:-}
}

# 0 when one of the processes is alive and, where ts_stop recorded its start
# time, is still the same process.
ts_alive() {
    local k
    for k in "$@"; do
        kill -0 "$k" 2>/dev/null || continue
        if [ -n "${TS_START[$k]+x}" ]; then
            ts_id "$k"
            [ "$TS_ID" = "${TS_START[$k]}" ] || continue
        fi
        return 0
    done
    return 1
}

ts_wait_gone() {
    local limit="$1" t0="" n=0
    shift
    ts_now && t0=$TS_NOW
    while ts_alive "$@"; do
        if [ -n "$t0" ] && ts_now && [ $((TS_NOW - t0)) -ge "$limit" ]; then return 1; fi
        [ "$n" -ge $((limit / 100)) ] && return 1
        sleep 0.1
        n=$((n + 1))
    done
    return 0
}

# ts_tree <pid>: every process under it, one id a line.
ts_tree() {
    local k
    for k in $(pgrep -P "$1" 2>/dev/null); do echo "$k"; ts_tree "$k"; done
}

# ts_grow <signal>: inside ts_stop, adds each new child of a process of
# TS_MEMBERS that still runs: records its start time, and sends it the
# signal. The walk goes on through the members it adds, so the children of a
# new member are read in the same pass; the signal goes to the new members
# only after the walk. A new member that ends on the signal can then leave
# no child that was not read.
ts_grow() {
    local sig="$1" k c i=0 fresh=""
    local -a list
    command -v pgrep >/dev/null 2>&1 || return 0
    read -r -a list <<< "$TS_MEMBERS"
    while [ "$i" -lt "${#list[@]}" ]; do
        k=${list[$i]}
        i=$((i + 1))
        ts_alive "$k" || continue
        for c in $(pgrep -P "$k" 2>/dev/null); do
            [ -n "${TS_START[$c]+x}" ] && continue
            ts_id "$c"; TS_START[$c]=$TS_ID; TS_MEMBERS="$TS_MEMBERS $c"
            list+=("$c")
            fresh="$fresh $c"
        done
    done
    for c in $fresh; do kill "-$sig" "$c" 2>/dev/null; done
    return 0
}

# ts_wait_tree <ms> <signal>: ts_wait_gone for TS_MEMBERS, which ts_grow
# adds to at each try.
ts_wait_tree() {
    local limit="$1" sig="$2" t0="" n=0
    ts_now && t0=$TS_NOW
    # shellcheck disable=SC2086 # TS_MEMBERS is a list of process ids
    while ts_grow "$sig"; ts_alive $TS_MEMBERS; do
        if [ -n "$t0" ] && ts_now && [ $((TS_NOW - t0)) -ge "$limit" ]; then return 1; fi
        [ "$n" -ge $((limit / 100)) ] && return 1
        sleep 0.1
        n=$((n + 1))
    done
    return 0
}

# ts_signal <signal> <pid>..: sends the signal to each process that is still
# the one recorded.
ts_signal() {
    local sig="$1" k
    shift
    for k in "$@"; do ts_alive "$k" && kill "-$sig" "$k" 2>/dev/null; done
    return 0
}

# shellcheck disable=SC2034 # the callers read TS_HOW
ts_stop() {
    local pid="$1" limit="${2:-$TS_TERM_SECONDS_DEFAULT}" kids="" k
    local -A TS_START=()
    local TS_MEMBERS
    if command -v pgrep >/dev/null 2>&1; then kids=$(ts_tree "$pid" | tr '\n' ' '); fi
    for k in $kids "$pid"; do ts_id "$k"; TS_START[$k]=$TS_ID; done
    TS_MEMBERS="$kids $pid"
    TS_HOW="gone"
    # shellcheck disable=SC2086 # TS_MEMBERS is a list of process ids
    if ts_alive $TS_MEMBERS; then
        TS_HOW="term"
        # shellcheck disable=SC2086
        ts_signal TERM $TS_MEMBERS
        if ! ts_wait_tree $((limit * 1000)) TERM; then
            TS_HOW="kill"
            # shellcheck disable=SC2086
            ts_signal KILL $TS_MEMBERS
            if ! ts_wait_tree $((TS_KILL_SECONDS * 1000)) KILL; then
                TS_HOW="left"
                return 1
            fi
        fi
    fi
    # Reaps it, only when no process has the id: a process that is now
    # another one, and still runs, is never waited for.
    kill -0 "$pid" 2>/dev/null || wait "$pid" 2>/dev/null
    return 0
}
