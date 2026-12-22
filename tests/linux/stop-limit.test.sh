#!/bin/bash
# LINUX-TEST-STOP-NO-LIMIT-1: RUN tests/linux/stop-limit.sh, and the stop
# lines of the Linux tests that use it, against processes that end on TERM
# and processes that ignore TERM:
#   - a process that ends on TERM is stopped with TERM, and one that ignores
#     TERM is killed;
#   - a process that does not end is reported, and each wait ends at its
#     limit on the clock, or after its count of tries if the clock does not
#     move or is not there;
#   - a child that ignores TERM is killed with the subshell that started it,
#     a child that ends on TERM gets the TERM, and so does a grandchild (only
#     where there is pgrep: Git's bash has none);
#   - a process id that names another process after the TERM gets no KILL;
#   - stop_server, cleanup and bounded of guest-http-limit.test.sh, and
#     stop_server and cleanup of package-manager-limit.test.sh, lifted from
#     their files, end with a server or a call that ignores TERM; bounded
#     stops a call near its limit.
# Each case runs in a bash of its own under timeout, with a limit far above
# the correct time: a wait with no limit never ends, and the limit ends it.
# CI's Linux job runs this file; tests/unit/LinuxTestStop.Tests.ps1 runs it
# under WSL and Git's bash.
set -u

here=$(cd "$(dirname "$0")" && pwd)
helper="$here/stop-limit.sh"
work=$(mktemp -d)
failures=0
cleanup() {
    local f
    for f in "$work"/*.pid; do [ -f "$f" ] && kill -KILL "$(cat "$f")" 2>/dev/null; done
    rm -rf "$work"
}
trap cleanup EXIT

command -v timeout >/dev/null 2>&1 || { echo "FAIL: timeout is needed"; exit 1; }
HAS_PGREP=0
command -v pgrep >/dev/null 2>&1 && HAS_PGREP=1

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; failures=$((failures + 1)); }

# The code each case shares: LIVE, a process that writes its id to $1, and
# DEAF, the same that ignores TERM (bash -c "$DEAF" deaf <file>, started
# straight from the case, so it is a child of the bash that stops it, as a
# test server is), and a wait for that file (the process must run before
# the stop).
# shellcheck disable=SC2016 # the code runs in the case's bash
common='
DEAF='\''trap "" TERM; echo $$ > "$1"; while :; do sleep 0.1; done'\''
LIVE='\''echo $$ > "$1"; while :; do sleep 0.1; done'\''
wait_file() { local n=0; while [ ! -s "$1" ] && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n + 1)); done; [ -s "$1" ]; }
gone() { if kill -0 "$1" 2>/dev/null; then echo "alive=$1"; else echo "gone"; fi; }
'

# run_case <limit seconds> <code>: the code in a new bash with the helper
# loaded. Sets OUT and RC (124 or more: the limit of the case ended it). The
# output goes to a file, not a pipe: a process that a case leaves running
# would hold a pipe open, and the read of it would not end (measured: an
# old stop line held this file for minutes past the limit of its case). Each
# process that a case recorded in a .pid file is then killed.
run_case() {
    local f
    TS_HELPER="$helper" WORK="$work" timeout -k 5 "$1" bash -c '. "$TS_HELPER"; '"$common$2" > "$work/case.out" 2>&1
    RC=$?
    OUT=$(cat "$work/case.out")
    for f in "$work"/*.pid; do [ -f "$f" ] && kill -KILL "$(cat "$f")" 2>/dev/null; rm -f "$f"; done
}

# lift <file> <function>: the text of one function of a test file.
lift() {
    awk -v n="$2" '$0 ~ "^" n "\\(\\) \\{" { f = 1; print; if ($0 ~ /\}[[:space:]]*$/) f = 0; next } f { print } f && /^\}/ { f = 0 }' "$1"
}

# 1. A process that ends on TERM: stopped with TERM, and reaped. LIVE, like
# DEAF, says when it runs: under Git's bash a TERM sent while a process
# still starts was lost (measured), and the stop then needed KILL.
run_case 60 'bash -c "$LIVE" live "$WORK/c1.pid" & p=$!; wait_file "$WORK/c1.pid" || { echo "no process"; exit 1; }; ts_stop "$p" 5; echo "rc=$? how=$TS_HOW"; gone "$p"'
case "$OUT" in *"rc=0 how=term"*gone*) pass "a process that ends on TERM is stopped with TERM" ;; *) fail "TERM: [$OUT] (exit $RC)" ;; esac

# 2. A process that ignores TERM: killed after the wait of 1 s.
run_case 60 'bash -c "$DEAF" deaf "$WORK/c2.pid" & wait_file "$WORK/c2.pid" || { echo "no process"; exit 1; }; p=$(cat "$WORK/c2.pid"); ts_stop "$p" 1; echo "rc=$? how=$TS_HOW"; gone "$p"'
case "$OUT" in *"rc=0 how=kill"*gone*) pass "a process that ignores TERM is killed" ;; *) fail "ignores TERM: [$OUT] (exit $RC)" ;; esac

# 3. A process that does not end, with stand-ins: kill finds the process
# each time and sends nothing, and sleep takes no time. The clock moves 1 s
# at each sleep: the TERM wait (3 s) and the KILL wait (5 s) end on the
# clock, after 3 and 5 tries, not after 30 and 50.
echo "1000.00 0" > "$work/clock"
OUT=$(TS_UPTIME_FILE="$work/clock" TS_HELPER="$helper" timeout -k 5 60 bash -c '. "$TS_HELPER"; kill() { return 0; }; pgrep() { return 1; }; c=0; sleep() { c=$((c + 1)); echo "$((1000 + c)).00 0" > "$TS_UPTIME_FILE"; }; ts_stop 4242 3; echo "rc=$? how=$TS_HOW sleeps=$c"' 2>&1)
case "$OUT" in *"rc=1 how=left sleeps="*)
    n=${OUT##*sleeps=}
    if [ "$n" -le 10 ]; then pass "a process that does not end is reported, and each wait ends on the clock ($n tries)"; else fail "the waits did not end on the clock: $n tries"; fi ;;
    *) fail "does not end, clock: [$OUT]" ;;
esac

# 4. The same with a clock that does not move, and with no clock: each wait
# ends after 10 tries for each second of its limit, 30 + 50 in all.
echo "1000.00 0" > "$work/clock-fixed"
for clock in "$work/clock-fixed" "$work/no-such-clock"; do
    OUT=$(TS_UPTIME_FILE="$clock" TS_HELPER="$helper" timeout -k 5 30 bash -c '. "$TS_HELPER"; kill() { return 0; }; pgrep() { return 1; }; c=0; sleep() { c=$((c + 1)); }; ts_stop 4242 3; echo "rc=$? how=$TS_HOW sleeps=$c"' 2>&1)
    label="a clock that does not move"; [ "$clock" = "$work/no-such-clock" ] && label="no clock"
    case "$OUT" in *"rc=1 how=left sleeps=80") pass "$label: the waits end after their tries" ;; *) fail "$label: [$OUT]" ;; esac
done

# 5. A subshell that ends on TERM, with a child that ignores TERM: the child
# is killed too.
if [ "$HAS_PGREP" = "1" ]; then
    run_case 60 '( bash -c "$DEAF" deaf "$WORK/c5.pid"; echo done ) & s=$!; wait_file "$WORK/c5.pid" || { echo "no process"; exit 1; }; d=$(cat "$WORK/c5.pid"); ts_stop "$s" 1; echo "rc=$? how=$TS_HOW"; gone "$d"'
    case "$OUT" in *"rc=0 how=kill"*gone*) pass "a child that ignores TERM is killed with its subshell" ;; *) fail "child: [$OUT] (exit $RC)" ;; esac
    # A child that ends on TERM gets the TERM: the stop ends with TERM, and
    # does not wait for the KILL.
    run_case 60 '( bash -c "$LIVE" live "$WORK/c5b.pid"; echo done ) & s=$!; wait_file "$WORK/c5b.pid" || { echo "no process"; exit 1; }; d=$(cat "$WORK/c5b.pid"); ts_stop "$s" 5; echo "rc=$? how=$TS_HOW"; gone "$d"'
    case "$OUT" in *"rc=0 how=term"*gone*) pass "a child that ends on TERM gets the TERM" ;; *) fail "child on TERM: [$OUT] (exit $RC)" ;; esac
    # A grandchild gets the TERM too: every process under the one stopped.
    run_case 60 '( ( bash -c "$LIVE" live "$WORK/c5c.pid"; echo a ); echo b ) & s=$!; wait_file "$WORK/c5c.pid" || { echo "no process"; exit 1; }; d=$(cat "$WORK/c5c.pid"); ts_stop "$s" 5; echo "rc=$? how=$TS_HOW"; gone "$d"'
    case "$OUT" in *"rc=0 how=term"*gone*) pass "a grandchild is stopped with the process above it" ;; *) fail "grandchild: [$OUT] (exit $RC)" ;; esac
else
    echo "SKIP: a child that ignores TERM, a child and a grandchild that end on TERM (no pgrep)"
fi

# 5d. A process id that names another process after the TERM wait. A
# stand-in ts_id gives the process another start time once the TERM wait
# ended (TS_HOW is kill), just before the KILL, as when the process ended and
# its id went to a new one. The process (which ignores TERM) gets no KILL,
# and ts_stop does not wait for it. Nothing here depends on how long a step
# takes: the change comes at a step of ts_stop, not at a time.
run_case 60 'bash -c "$DEAF" deaf "$WORK/c5d.pid" & wait_file "$WORK/c5d.pid" || { echo "no process"; exit 1; }; p=$(cat "$WORK/c5d.pid"); ts_id() { TS_ID=same; if [ "$1" = "$p" ] && [ "${TS_HOW:-}" = kill ]; then TS_ID=other; fi; }; ts_stop "$p" 1; echo "rc=$? how=$TS_HOW"; gone "$p"'
case "$OUT" in *"rc=0 how=kill"*alive=*) pass "a process id that names another process gets no KILL" ;; *) fail "another process: [$OUT] (exit $RC)" ;; esac

# The marks of 5e to 5g: no time decides a case. Each subshell writes a
# ready mark after its trap is set, and the case starts the stop only then
# (wait_file has a limit). A stand-in ts_tree writes a read mark after the
# first read of the tree of the stopped process; a subshell that must start
# a child after that read waits for that mark.
# shellcheck disable=SC2016 # the code runs in the case's bash
marks='
real=$(declare -f ts_tree); eval "ts_tree_real${real#ts_tree}"
ts_tree() { ts_tree_real "$1"; if [ "$1" = "$s" ]; then echo 1 > "$WORK/read.mark"; fi; }
rm -f "$WORK/read.mark" "$WORK/ready.mark"
'

# 5e. A process under the one stopped that starts a child after the first
# read of the tree: the subshell ignores TERM, and after that read it starts
# a child that ignores TERM. The wait reads the tree again, so the child gets
# the KILL too. Only where there is pgrep.
if [ "$HAS_PGREP" = "1" ]; then
    run_case 60 "$marks"'( trap "" TERM; echo 1 > "$WORK/ready.mark"; wait_file "$WORK/read.mark"; bash -c "$DEAF" deaf "$WORK/c5e.pid"; echo x ) & s=$!; wait_file "$WORK/ready.mark"; ts_stop "$s" 4; echo "rc=$? how=$TS_HOW"; wait_file "$WORK/c5e.pid" && gone "$(cat "$WORK/c5e.pid")" || echo "no late child"'
    case "$OUT" in *"rc=0 how=kill"*gone*) pass "a child started after the first read of the tree is stopped too" ;; *) fail "a late child: [$OUT] (exit $RC)" ;; esac
    # 5f. The child that is found late gets the TERM at once: a process
    # that starts a child when it gets the TERM, and ends when that child
    # ends. The child ends on TERM, so all is gone with TERM, well inside
    # the 4 s limit; a late child that got no TERM would live until the KILL.
    run_case 60 "$marks"'( trap '"'"'sleep 30 & c=$!; while kill -0 "$c" 2>/dev/null; do sleep 0.1; done; exit 0'"'"' TERM; echo 1 > "$WORK/ready.mark"; while :; do sleep 0.1; done ) & s=$!; wait_file "$WORK/ready.mark"; ts_stop "$s" 4; echo "rc=$? how=$TS_HOW"'
    case "$OUT" in *"rc=0 how=term"*) pass "a child found after the TERM gets the TERM" ;; *) fail "a late child and the TERM: [$OUT] (exit $RC)" ;; esac

    # 5g. A new member that ends on TERM, with a child that ignores TERM. A
    # stand-in pgrep shows the member (M) only when its child (G) runs, so
    # both are new in the same pass. The walk reads the children of M before
    # M gets the TERM, so G is a member when M ends, and G gets the KILL.
    # A walk that sent M the TERM before it read M's children would leave G
    # under init. M ends only on TERM, and at once: it waits in the read
    # builtin on a FIFO that nobody writes (no program, so its trap runs as
    # the signal comes), for at most 60 s.
    run_case 60 "$marks"'mkfifo "$WORK/c5g.fifo"; pgrep() { if [ "$2" = "$s" ] && [ ! -s "$WORK/c5g.pid" ]; then command pgrep -x sleep -P "$2"; else command pgrep "$@"; fi; }; ( trap : TERM; echo 1 > "$WORK/ready.mark"; wait_file "$WORK/read.mark"; bash -c '"'"'trap "exit 0" TERM; echo $$ > "$3"; bash -c "$1" deaf "$2" & read -r -t 60 _ <> "$4"'"'"' m "$DEAF" "$WORK/c5g.pid" "$WORK/c5gm.pid" "$WORK/c5g.fifo" & while :; do sleep 0.1; done ) & s=$!; wait_file "$WORK/ready.mark"; ts_stop "$s" 4; echo "rc=$? how=$TS_HOW"; wait_file "$WORK/c5g.pid" && gone "$(cat "$WORK/c5g.pid")" || echo "no child"; rm -f "$WORK/c5g.fifo"'
    case "$OUT" in *"rc=0 how=kill"*gone*) pass "a child of a new member that ends on TERM is stopped too" ;; *) fail "a child of a new member: [$OUT] (exit $RC)" ;; esac
else
    echo "SKIP: a child started after the first read of the tree (no pgrep)"
fi

# 6. The stop lines of the tests that use the helper, lifted from their files.
gh_file="$here/guest-http-limit.test.sh"
pm_file="$here/package-manager-limit.test.sh"
# shellcheck disable=SC2034 # read through ${!name}
gh_stop=$(lift "$gh_file" stop_server)
gh_bounded=$(lift "$gh_file" bounded)
# shellcheck disable=SC2034 # read through ${!name}
gh_clean=$(lift "$gh_file" cleanup)
# shellcheck disable=SC2034 # read through ${!name}
pm_stop=$(lift "$pm_file" stop_server)
# shellcheck disable=SC2034 # read through ${!name}
pm_clean=$(lift "$pm_file" cleanup)
for f in gh_stop gh_bounded gh_clean pm_stop pm_clean; do
    case "${!f}" in *ts_stop*) ;; *) echo "FAIL: NOT APPLIED: $f does not use ts_stop: [${!f}]"; exit 1 ;; esac
done
grep -q '^\. "\$here/stop-limit.sh"$' "$gh_file" || fail "guest-http-limit.test.sh does not load stop-limit.sh"
grep -q '^\. "\$here/stop-limit.sh"$' "$pm_file" || fail "package-manager-limit.test.sh does not load stop-limit.sh"

for name in gh_stop pm_stop; do
    label="stop_server of guest-http-limit.test.sh"; [ "$name" = "pm_stop" ] && label="stop_server of package-manager-limit.test.sh"
    run_case 60 "work=\"\$WORK\"; fail() { echo \"FAILED: \$1\"; }; ${!name}
bash -c \"\$DEAF\" deaf \"\$WORK/c6-$name.pid\" & wait_file \"\$WORK/c6-$name.pid\" || { echo 'no process'; exit 1; }
SRV=\$(cat \"\$WORK/c6-$name.pid\"); d=\$SRV; stop_server; echo \"srv=[\$SRV]\"; gone \"\$d\""
    case "$OUT" in *FAILED*) fail "$label: [$OUT]" ;; *"srv=[]"*gone*) pass "$label ends with a server that ignores TERM" ;; *) fail "$label: [$OUT] (exit $RC)" ;; esac
done

# The EXIT trap of each file: a server that ignores TERM ends there too. The
# trap removes its work folder, so it gets a folder of its own here.
for name in gh_clean pm_clean; do
    label="the EXIT trap of guest-http-limit.test.sh"; [ "$name" = "pm_clean" ] && label="the EXIT trap of package-manager-limit.test.sh"
    run_case 60 "work=\"\$WORK/c6-$name\"; mkdir -p \"\$work\"; ${!name}
bash -c \"\$DEAF\" deaf \"\$WORK/c6-$name.pid\" & wait_file \"\$WORK/c6-$name.pid\" || { echo 'no process'; exit 1; }
SRV=\$(cat \"\$WORK/c6-$name.pid\"); cleanup; echo \"work=[\$([ -d \"\$work\" ] && echo kept)]\"; gone \"\$SRV\""
    case "$OUT" in *"work=[]"*gone*) pass "$label ends a server that ignores TERM" ;; *) fail "$label: [$OUT] (exit $RC)" ;; esac
done

# bounded, with a limit of 1 s: a call that ignores TERM is killed, and a
# call that ends by itself is not.
run_case 60 "work=\"\$WORK\"; fail() { echo \"FAILED: \$1\"; }; $gh_bounded
GH_CALL_SECONDS=5 bounded true; echo \"killed=\$KILLED rc=\$RC\""
case "$OUT" in *FAILED*) fail "bounded, a call that ends: [$OUT]" ;; *"killed=0 rc=0"*) pass "bounded: a call that ends by itself is not killed" ;; *) fail "bounded, a call that ends: [$OUT] (exit $RC)" ;; esac
if [ "$HAS_PGREP" = "1" ]; then
    run_case 60 "work=\"\$WORK\"; fail() { echo \"FAILED: \$1\"; }; $gh_bounded
GH_CALL_SECONDS=1 bounded bash -c \"\$DEAF\" deaf \"\$WORK/c7.pid\"; echo \"killed=\$KILLED\"; gone \"\$(cat \"\$WORK/c7.pid\")\""
    case "$OUT" in *FAILED*) fail "bounded, a call that ignores TERM: [$OUT]" ;; *"killed=1"*gone*) pass "bounded: a call that ignores TERM is killed" ;; *) fail "bounded, a call that ignores TERM: [$OUT] (exit $RC)" ;; esac
else
    echo "SKIP: bounded with a call that ignores TERM (no pgrep)"
fi

# bounded stops a call near its limit: with a limit of 2 s, a call that ends
# on TERM ends in under 12 s, measured from outside and in MS. The 12 s is far
# from both sides: a TERM that is lost while the call still starts (measured
# under Git's bash) adds the 5 s TERM wait, and a limit read 10 times too
# long waits 20 s.
run_case 90 "work=\"\$WORK\"; fail() { echo \"FAILED: \$1\"; }; $gh_bounded
ts_now; a=\$TS_NOW; GH_CALL_SECONDS=2 bounded sleep 30; ts_now; echo \"killed=\$KILLED outer=\$((TS_NOW - a)) ms=\$MS\""
case "$OUT" in
    *FAILED*) fail "bounded, near its limit: [$OUT]" ;;
    *"killed=1 outer="*)
        outer=${OUT##*outer=}; outer=${outer%% *}; ms=${OUT##*ms=}
        if [ "$outer" -lt 12000 ] && [ "$ms" -ge 1900 ] && [ "$ms" -lt 12000 ]; then pass "bounded: a call is stopped near its limit"; else fail "bounded, near its limit: outer $outer ms, MS $ms: [$OUT]"; fi ;;
    *) fail "bounded, near its limit: [$OUT] (exit $RC)" ;;
esac

if [ "$failures" -gt 0 ]; then echo "$failures failure(s)"; exit 1; fi
echo "all passed"
