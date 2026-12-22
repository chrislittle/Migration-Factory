#!/bin/bash
# GUEST-HTTP-WHOLE-LIMIT-1: RUN the HTTP reads of imds-check.sh and
# mana-check.sh against a local server (http-stall-server.pl) that sends its
# headers and then stops, sends one byte each 0.2 s, or sends the whole body
# under a Content-Length that says more is to come. With curl, and with the
# wget fallback (wget under timeout, one try):
#   - http_get_limited ends in its limit;
#   - imds-check.sh's get ends in 5 seconds, and mana-check.sh's three
#     requests in 2 seconds each (the size of each limit);
#   - the whole imds-check.sh counts only a whole answer, says the limit it
#     has in its check, and is BLOCKED (unknown) with wget but no timeout.
# CI's Linux job (ci.yml) runs this file; its Windows jobs' Git Bash has no
# wget, so tests/unit/GuestHttpWholeLimit.Tests.ps1 skips the wget cases
# there. Needs bash, perl, curl, wget and timeout; a missing tool is a
# failure, not a skip.
set -u

here=$(cd "$(dirname "$0")" && pwd)
guest="$here/../../src/guest/linux"
server="$here/http-stall-server.pl"
work=$(mktemp -d)
failures=0
SRV=""
# LINUX-TEST-STOP-NO-LIMIT-1: the server ends through ts_stop here too.
cleanup() { [ -n "$SRV" ] && ts_stop "$SRV"; rm -rf "$work"; }
trap cleanup EXIT

for tool in perl curl wget timeout; do
    command -v "$tool" >/dev/null 2>&1 || { echo "FAIL: $tool is needed"; exit 1; }
done

# The tools a call may see: wget and timeout without curl, and wget alone.
for set in wget wgetonly; do
    mkdir "$work/$set-bin"
    list="bash sed grep head cut tr date sleep cat awk wget"
    [ "$set" = "wget" ] && list="$list timeout"
    for t in $list; do ln -s "$(command -v "$t")" "$work/$set-bin/$t"; done
done
WGET="$work/wget-bin"
WGETONLY="$work/wgetonly-bin"

# GUEST-HTTP-SCRIPT-NO-REQUEST-1: the one wait for the port. A server with no
# port ends this file with its own line, never with "0 requests".
. "$here/http-stall-server-port.sh"
. "$here/stop-limit.sh"
ts_now || { echo "FAIL: no clock in $TS_CLOCK"; exit 1; }
start_server() {
    [ -n "$SRV" ] && stop_server
    rm -f "$work/port" "$work/port.log" "$work/port.err"
    GH_ADDR=127.0.0.2 perl "$server" "$1" "$work/port" >/dev/null 2>"$work/port.err" &
    SRV=$!
    gh_wait_port "$work/port" "$SRV" || { echo "FAIL: mode $1"; exit 1; }
}
# LINUX-TEST-STOP-NO-LIMIT-1: TERM, a wait with a limit, then KILL. A server
# that does not end even then is a failure, and the file goes on.
stop_server() {
    [ -n "$SRV" ] || return 0
    ts_stop "$SRV" || fail "the test server (process $SRV) did not end after TERM and KILL"
    SRV=""
}
requests() { if [ -f "$work/port.log" ]; then wc -l < "$work/port.log" | tr -d ' '; else echo 0; fi; }

# Runs "$@" in a subshell with a bound of GH_CALL_SECONDS (30) seconds. Sets
# MS, RC, KILLED. LINUX-TEST-STOP-NO-LIMIT-1: the bound and MS are on the
# clock of stop-limit.sh, which only moves forward; a call past the bound is
# stopped with TERM, then KILL, with its direct children.
bounded() {
    rm -f "$work/rc"
    ( "$@" > "$work/out" 2>/dev/null; echo $? > "$work/rc" ) &
    local j=$! started
    KILLED=0
    ts_now; started=$TS_NOW
    ts_wait_gone $(( ${GH_CALL_SECONDS:-30} * 1000 )) "$j" || KILLED=1
    ts_stop "$j" || fail "a call (process $j) did not end after TERM and KILL"
    ts_now
    MS=$(( TS_NOW - started ))
    RC=$(cat "$work/rc" 2>/dev/null)
}

# The script's functions and number constants (LIMIT=5), with the address
# of the Instance Metadata Service changed to the local server.
call() {
    local script="$1" path="$2"; shift 2
    eval "$(awk '/^[a-z_]+\(\) \{/{f=1; print; if ($0 ~ /\}[[:space:]]*$/) f=0; next} f{print} f && /^\}/{f=0}' "$guest/$script")"
    eval "$(grep -E '^[A-Z_]+=[0-9]+$' "$guest/$script")"
    # Another limit, to show that a function reads LIMIT and has no number of its own.
    # shellcheck disable=SC2034 # get of imds-check.sh reads it
    if [ -n "${CALL_LIMIT:-}" ]; then LIMIT="$CALL_LIMIT"; fi
    URI="http://127.0.0.2:$PORT/metadata/instance/compute?api-version=2023-07-01"
    # shellcheck disable=SC2034 # send_traffic of mana-check.sh reads it
    IMDS_URI="$URI"
    PATH="$path" "$@"
}

# The whole imds-check.sh, with the address changed, a loop of 1 second in
# place of 70, and, when given, another limit. Each change must apply.
script_copy() {
    local limit="$1"
    sed -e "s#http://169.254.169.254#http://127.0.0.2:$PORT#" -e 's#-ge 70 \]#-ge 1 ]#' "$guest/imds-check.sh" > "$work/copy.sh"
    grep -q "127.0.0.2:$PORT" "$work/copy.sh" || { echo "FAIL: NOT APPLIED: address"; exit 1; }
    grep -q -- '-ge 1 \]' "$work/copy.sh" || { echo "FAIL: NOT APPLIED: loop"; exit 1; }
    if [ -n "$limit" ]; then
        sed -i "s#^LIMIT=5\$#LIMIT=$limit#" "$work/copy.sh"
        grep -q "^LIMIT=$limit\$" "$work/copy.sh" || { echo "FAIL: NOT APPLIED: limit"; exit 1; }
    fi
}
run_script() { PATH="$1" "$(command -v bash)" "$work/copy.sh"; }

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; failures=$((failures + 1)); }

# A call that must end by itself in [low, high] ms and reach the server.
# With a count of requests (send_traffic, which gives no answer), that count
# must match; without one, the exit code must not be 0.
check_stall() {
    local name="$1" low="$2" high="$3" want_requests="${4:-}"
    local n
    n=$(requests)
    if [ "$KILLED" = "1" ]; then fail "$name: did not end in 30 seconds"; return; fi
    if [ "${n:-0}" -lt 1 ]; then fail "$name: the request did not reach the server"; return; fi
    if [ -n "$want_requests" ] && [ "$n" != "$want_requests" ]; then fail "$name: $n requests, wanted $want_requests"; return; fi
    if [ -z "$want_requests" ] && [ "$RC" = "0" ]; then fail "$name: exit 0 for an answer that did not end"; return; fi
    if [ "$MS" -lt "$low" ] || [ "$MS" -gt "$high" ]; then fail "$name: ended after $MS ms, wanted $low to $high"; return; fi
    pass "$name ($MS ms, exit $RC)"
}

# The check line of the Instance Metadata Service in the script's answer.
detail() { grep -o '"name":"instance metadata service","status":"[A-Z]*","detail":"[^"]*"' "$work/out" | sed 's/.*"detail":"//; s/"$//'; }
fact() { grep -o "\"$1\":\"[^\"]*\"" "$work/out" | head -n 1 | cut -d'"' -f4; }
result() { grep -o '"result":"[A-Z]*"' "$work/out" | cut -d'"' -f4; }

# 1. http_get_limited, limit 2 s, both scripts, both clients.
for script in imds-check.sh mana-check.sh; do
    for mode in headers trickle; do
        start_server "$mode"
        bounded call "$script" "$WGET" http_get_limited 2 "http://127.0.0.2:$PORT/x"
        check_stall "$script http_get_limited, wget, $mode, limit 2 s" 1500 3500
        start_server "$mode"
        bounded call "$script" "$PATH" http_get_limited 2 "http://127.0.0.2:$PORT/x"
        check_stall "$script http_get_limited, curl, $mode, limit 2 s" 1500 3500
    done
done

# 2. The size of each limit: get is 5 s; send_traffic is 3 x 2 s + 3 x 0.3 s.
for tools in "$WGET" "$PATH"; do
    label=curl; [ "$tools" = "$WGET" ] && label=wget
    start_server trickle
    bounded call imds-check.sh "$tools" get
    check_stall "imds-check.sh get, $label: 5 seconds" 4500 6500
    start_server headers
    bounded call mana-check.sh "$tools" send_traffic
    check_stall "mana-check.sh send_traffic, $label: 3 requests of 2 seconds" 6000 9000 3
done

# 2b. get reads its limit from LIMIT: with LIMIT=2 it ends in 2 seconds. Only
# the call is timed, so the start of a shell is not in the bound.
for tools in "$WGET" "$PATH"; do
    label=curl; [ "$tools" = "$WGET" ] && label=wget
    start_server trickle
    CALL_LIMIT=2 bounded call imds-check.sh "$tools" get
    check_stall "imds-check.sh get, $label, LIMIT=2: 2 seconds" 1500 3500
done

# 3. A whole answer through wget is read, with exit 0.
start_server ok
bounded call imds-check.sh "$WGET" http_get_limited 2 "http://127.0.0.2:$PORT/x"
if [ "$RC" = "0" ] && grep -q '"vmSize":"Standard_D2s_v5"' "$work/out"; then pass "wget reads a whole answer"; else fail "wget did not read a whole answer (exit $RC)"; fi

# 4. The whole script: a body that did not end is not an answer, with curl
# (exit 28) and with wget under timeout (exit 124), and the check says so.
for tools in "$PATH" "$WGET"; do
    label=curl; [ "$tools" = "$WGET" ] && label=wget
    start_server partial
    script_copy ""
    bounded run_script "$tools"
    if [ "$KILLED" = "0" ] && [ "$(requests)" -ge 1 ] && [ "$(fact imdsReached)" = "no" ] && [ -z "$(fact imdsVmSize)" ] &&
        detail | grep -q 'No whole answer came in 5 seconds on the last try\.$'; then
        pass "imds-check.sh, $label: a part of an answer is not an answer, and the check says the limit"
    else
        fail "imds-check.sh, $label, partial: [$(cat "$work/out")]"
    fi
done

# 5. The check says the limit the script has, not a fixed number.
start_server partial
script_copy 2
bounded run_script "$PATH"
if [ "$(fact imdsReached)" = "no" ] && detail | grep -q 'No whole answer came in 2 seconds on the last try\.$'; then
    pass "imds-check.sh: the check says the limit the script has"
else
    fail "imds-check.sh, limit 2: [$(cat "$work/out")]"
fi

# 6. A whole answer: the size.
start_server ok
script_copy ""
bounded run_script "$PATH"
if [ "$(fact imdsReached)" = "yes" ] && [ "$(fact imdsVmSize)" = "Standard_D2s_v5" ]; then pass "imds-check.sh: a whole answer is read"; else fail "imds-check.sh, ok: [$(cat "$work/out")]"; fi

# 7. wget with no timeout command is not used: no request, BLOCKED, and no
# imdsReached fact (unknown, never no).
start_server ok
script_copy ""
bounded run_script "$WGETONLY"
if [ "$(requests)" = "0" ] && [ "$(result)" = "BLOCKED" ] && grep -q 'no HTTP client with a time limit' "$work/out" && [ -z "$(fact imdsReached)" ]; then
    pass "imds-check.sh: wget with no timeout gives BLOCKED and asks nothing"
else
    fail "imds-check.sh, wget only: [$(cat "$work/out")]"
fi
stop_server

if [ "$failures" -gt 0 ]; then echo "$failures failure(s)"; exit 1; fi
echo "all passed"
