#!/bin/bash
# imds-check.sh - ask the Instance Metadata Service what this machine is
# (VmMigrationFactory, VERIFY-FP-1). Read-only. Facts only: the ENGINE judges
# them against the plan and against the reading before the move.
#
# Microsoft (instance-metadata-service): IMDS is at 169.254.169.254, and
# requests "must be sent using the VM's primary NIC and primary IP, and DHCP
# must be enabled" - so one answer proves the part of the network a move
# rebuilds. The header Metadata: true, no proxy, at most 5 requests a second,
# and retry a 410 "for a max of 70 seconds" (and a 429 or a 5xx): tries two
# seconds apart for up to 70 seconds, and the first answer ends it.
# securityType needs api-version 2021-12-13 or later. A machine that never
# reaches IMDS reports imdsReached=no and is not failed for it.
#
# Emits ONE JSON object per schemas/guest-output.schema.json.
# result: READY, or BLOCKED when no HTTP client with a time limit exists
# (read as unknown).
VMF_VERSION="1.2.1"
SCRIPT_NAME="imds-check.sh"
URI="http://169.254.169.254/metadata/instance/compute?api-version=2023-07-01"

CHECKS="[]"
FACTS="{}"

json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\n\r'; }

add_check() {
    local n s d
    n=$(json_escape "$1"); s=$(json_escape "$2"); d=$(json_escape "$3")
    if [ "$CHECKS" = "[]" ]; then
        CHECKS="[{\"name\":\"$n\",\"status\":\"$s\",\"detail\":\"$d\"}]"
    else
        CHECKS="${CHECKS%]},{\"name\":\"$n\",\"status\":\"$s\",\"detail\":\"$d\"}]"
    fi
}

add_fact() {
    local n v
    n=$(json_escape "$1"); v=$(json_escape "$2")
    if [ "$FACTS" = "{}" ]; then
        FACTS="{\"$n\":\"$v\"}"
    else
        FACTS="${FACTS%\}},\"$n\":\"$v\"}"
    fi
}

# One value out of the JSON IMDS returns: "key":"value", spaces allowed.
field() { printf '%s' "$BODY" | grep -o "\"$1\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" | head -n 1 | cut -d'"' -f4; }

emit() {
    printf '{"schema":"vmf.guest/3","script":"%s","version":"%s","os":"%s","result":"%s","checks":%s,"facts":%s,"warnings":[]%s}\n' \
        "$SCRIPT_NAME" "$VMF_VERSION" "$(json_escape "$OS_PRETTY")" "$1" "$CHECKS" "$FACTS" "$2"
}

OS_PRETTY="unknown"
if [ -f /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_PRETTY="${PRETTY_NAME:-$ID}"
fi
add_fact "os" "Linux"

# GUEST-HTTP-WHOLE-LIMIT-1: one GET of the Instance Metadata Service with ONE
# limit for the whole answer: http_get_limited <seconds> <address>. The body
# goes to stdout; the exit code is 0 only when the whole answer came in the
# limit. curl: --max-time is "the maximum time in seconds that you allow each
# transfer to take" (the curl man page). wget: its read timeout "refers to
# idle time" and "does not directly affect the duration of the entire
# download", and it tries 20 times (the wget man page). So wget runs only
# under timeout (GNU coreutils: "Start COMMAND, and kill it if still running
# after DURATION"), with one try. With neither, 127: no request is sent.
# The same function is in imds-check.sh and mana-check.sh;
# tests/unit/GuestHttpWholeLimit.Tests.ps1 holds the copies equal.
http_get_limited() {
    if command -v curl >/dev/null 2>&1; then
        curl -s --noproxy '*' -H 'Metadata: true' --max-time "$1" "$2"
    elif command -v wget >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
        timeout "$1" wget -q -O - --no-proxy --header='Metadata: true' --timeout="$1" --tries=1 "$2"
    else
        return 127
    fi
}
# The limit in seconds for the whole answer of one try.
LIMIT=5
get() { http_get_limited "$LIMIT" "$URI"; }

if ! command -v curl >/dev/null 2>&1 && ! { command -v wget >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; }; then
    add_check "instance metadata service" "INFO" "neither curl, nor wget with timeout, is installed"
    emit "BLOCKED" ",\"error\":\"no HTTP client with a time limit to ask the Instance Metadata Service\""
    exit 0
fi

# GUEST-IMDS-LINUX-WALL-CLOCK-1: the 70 seconds count on the first field of
# /proc/uptime, "the uptime of the system (including time spent in suspend)"
# (proc_uptime(5)). The kernel fills it from the boot-time clock
# (fs/proc/uptime.c: ktime_get_boottime_ts64; on 3.10, the monotonic clock
# made boot-based), and clock_gettime(2) says the monotonic clock "is not
# affected by discontinuous jumps in the system time". The wall clock is: the
# check runs just after a start on the new size, and Azure's "Time sync for
# Linux VMs" says VMICTimeSync "Immediately updates the Linux VM time-of-day
# clock after a host maintenance event". A clock set forward ended the tries
# early (imdsReached=no, and the validation rolls the machine back); one set
# back added tries. Bash's own SECONDS is the wall clock too (variables.c,
# get_seconds: time() in bash 4.2, gettimeofday in bash 5), and bash 4.2, the
# bash of Red Hat 7, has no BASH_MONOSECONDS.
# The builtin read starts no process. With no /proc/uptime to read (procfs is
# not mounted), the wall clock keeps the loop to its end: an empty value
# would read as 0 and never reach 70.
uptime_s() {
    local up _
    if read -r up _ < /proc/uptime 2>/dev/null && [ -n "$up" ]; then printf '%s' "${up%%.*}"; else date +%s; fi
}

BODY=""
TRIES=0
LAST=""
START=$(uptime_s)
while :; do
    TRIES=$((TRIES + 1))
    BODY=$(get 2>/dev/null)
    RC=$?
    # Only a whole answer counts: at the limit curl (exit 28) and timeout
    # (exit 124) leave the part of the body that came, which can hold a size.
    # Exit 28 is also a connection that never opened in the limit, so the
    # words say no whole answer came, not that an answer started.
    if [ "$RC" -eq 0 ] && [ -n "$BODY" ] && [ -n "$(field vmSize)" ]; then break; fi
    case "$RC" in
        28|124) LAST=" No whole answer came in $LIMIT seconds on the last try." ;;
        *) LAST="" ;;
    esac
    BODY=""
    [ $(( $(uptime_s) - START )) -ge 70 ] && break
    sleep 2
done

if [ -n "$BODY" ]; then
    SIZE=$(field vmSize)
    add_fact "imdsReached" "yes"
    add_fact "imdsVmSize" "$SIZE"
    ST=$(field securityType); [ -n "$ST" ] && add_fact "imdsSecurityType" "$ST"
    SB=$(field secureBootEnabled); [ -n "$SB" ] && add_fact "imdsSecureBoot" "$SB"
    VT=$(field virtualTpmEnabled); [ -n "$VT" ] && add_fact "imdsVtpm" "$VT"
    add_check "instance metadata service" "INFO" "answered: size $SIZE"
else
    add_fact "imdsReached" "no"
    add_check "instance metadata service" "INFO" "no answer after $TRIES tries in 70 seconds.$LAST"
fi

emit "READY" ""
exit 0
