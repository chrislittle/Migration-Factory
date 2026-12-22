#!/bin/bash
# GUEST-PACKAGE-MANAGER-LIMIT-1: RUN kernel-update.sh with package managers
# that never end, and with the real apt-get against a local repository that
# sends one byte each 0.2 s (http-stall-server.pl). The script has ONE time
# limit for all its package manager work (PM_LIMIT); a copy of the script
# gets a limit of a few seconds, and each change is checked to have applied.
#
# What it proves:
#   - each package manager call (apt-get update and install, dnf, yum,
#     zypper, tdnf, and the RHUI client update) ends at the limit, and the
#     answer is BLOCKED with a detail that names the limit;
#   - the limit is one for the whole script: a call that starts late gets
#     only the time that is left, not a limit of its own;
#   - a package manager that does not stop on TERM is killed after
#     PM_KILL_AFTER seconds, and the answer still names the limit;
#   - a package manager that fails by itself, also with exit code 124, keeps
#     its own words: the limit is named only when the limit was reached.
#
# CI's Linux job (ci.yml) runs this file. Needs bash, timeout, python3 (or
# python), and for the real apt-get cases apt-get and perl: a missing tool
# is a failure, not a skip, unless VMF_PM_LIMIT_NO_APT=1 (Git's bash on
# Windows has no apt-get; tests/unit/GuestPackageManagerLimit.Tests.ps1 sets
# it only there).
set -u

here=$(cd "$(dirname "$0")" && pwd)
script="$here/../../src/guest/linux/kernel-update.sh"
server="$here/http-stall-server.pl"
. "$here/http-stall-server-port.sh"
. "$here/stop-limit.sh"
work=$(mktemp -d)
failures=0
SRV=""
# LINUX-TEST-STOP-NO-LIMIT-1: the server ends through ts_stop here too.
cleanup() { [ -n "$SRV" ] && ts_stop "$SRV"; rm -rf "$work"; }
trap cleanup EXIT

PY=""
for candidate in python3 python; do
    if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import json' >/dev/null 2>&1; then PY="$candidate"; break; fi
done
if [ -z "$PY" ]; then echo "FAIL: python3 is needed to read the JSON the script writes"; exit 1; fi
command -v timeout >/dev/null 2>&1 || { echo "FAIL: timeout is needed"; exit 1; }
REAL_APT=1
if [ "${VMF_PM_LIMIT_NO_APT:-}" = "1" ]; then
    REAL_APT=0
else
    for tool in apt-get perl; do
        command -v "$tool" >/dev/null 2>&1 || { echo "FAIL: $tool is needed"; exit 1; }
    done
fi

pass() { echo "PASS: $1"; }
fail() { echo "FAIL: $1"; failures=$((failures + 1)); }
# LINUX-TEST-STOP-NO-LIMIT-1: TERM, a wait with a limit, then KILL. A server
# that does not end even then is a failure, and the file goes on.
stop_server() {
    [ -n "$SRV" ] || return 0
    ts_stop "$SRV" || fail "the test server (process $SRV) did not end after TERM and KILL"
    SRV=""
}

# A copy of the script with another limit (seconds) and another wait before
# KILL. Each change must apply, or the test would prove nothing.
LIMIT=6
KILL_AFTER=2
sed -e "s#^PM_LIMIT=2700\$#PM_LIMIT=$LIMIT#" -e "s#^PM_KILL_AFTER=30\$#PM_KILL_AFTER=$KILL_AFTER#" "$script" > "$work/copy.sh"
grep -q "^PM_LIMIT=$LIMIT\$" "$work/copy.sh" || { echo "FAIL: NOT APPLIED: PM_LIMIT"; exit 1; }
grep -q "^PM_KILL_AFTER=$KILL_AFTER\$" "$work/copy.sh" || { echo "FAIL: NOT APPLIED: PM_KILL_AFTER"; exit 1; }

# Stubs. Each package manager logs the time it starts (ms) and its words,
# then does what FAKE_DO says for a call whose words match FAKE_MATCH:
#   hang       sleep until it is stopped;
#   deaf       ignore TERM, so only KILL stops it;
#   child      start a child process that never ends, write its id to
#              FAKE_CHILD, and wait for it;
#   fail124    exit 124 at once, by itself;
#   fail100    exit 100 at once, with an apt-like error.
# Any other call succeeds at once.
bin="$work/bin"
mkdir -p "$bin"
cat > "$bin/uname" <<'EOF'
#!/bin/bash
echo "$FAKE_KERNEL"
EOF
cat > "$bin/dpkg" <<'EOF'
#!/bin/bash
echo "amd64"
EOF
cat > "$bin/dpkg-query" <<'EOF'
#!/bin/bash
exit 0
EOF
cat > "$bin/rpm" <<'EOF'
#!/bin/bash
case "$*" in
    *-qa*rhui-azure*) [ -n "${FAKE_RHUI_NAME:-}" ] && echo "$FAKE_RHUI_NAME"; exit 0 ;;
    *rhui-azure*) [ -n "${FAKE_RHUI_NAME:-}" ] && echo "$FAKE_RHUI_NAME-2.3-656.noarch"; exit 0 ;;
esac
exit "${FAKE_RPM_RC:-0}"
EOF
for pm in apt-get dnf yum zypper tdnf; do
    cat > "$bin/$pm" <<'EOF'
#!/bin/bash
echo "$(date +%s%N) $(basename "$0") $*" >> "$FAKE_LOG"
case " $* " in
    *"$FAKE_MATCH"*)
        case "$FAKE_DO" in
            hang) sleep 60; exit 0 ;;
            child) sleep 60 & echo $! > "$FAKE_CHILD"; wait; exit 0 ;;
            deaf) trap '' TERM; sleep 60 & echo $! > "$FAKE_CHILD"; wait; exit 0 ;;
            fail124) echo "a failure of its own" >&2; exit 124 ;;
            fail100) echo "E: Unable to locate package" >&2; exit 100 ;;
        esac ;;
esac
exit 0
EOF
done
chmod +x "$bin"/*

# Runs the copy for one fake machine, with a bound of 30 seconds. Sets OUT,
# KILLED, MS (from the start of the first package manager call to the end of
# the script), CALLS (the log of the package managers).
# $1 distribution id  $2 running kernel  $3 PATH for the script  (FAKE_* from the caller)
run_machine() {
    local root="$work/root-$RANDOM" started ended first
    mkdir -p "$root/etc" "$root/boot"
    printf 'ID=%s\nVERSION_ID="9"\nPRETTY_NAME="%s"\n' "$1" "$1" > "$root/etc/os-release"
    : > "$root/boot/vmlinuz-$2"
    : > "$work/pm.log"
    # The bound is timeout too: it stops the script and every process of its
    # group (Git's bash has no pkill).
    PATH="$3" VMF_TEST_ROOT="$root" FAKE_KERNEL="$2" FAKE_LOG="$work/pm.log" \
        FAKE_MATCH="${FAKE_MATCH:-<none>}" FAKE_DO="${FAKE_DO:-}" \
        FAKE_RPM_RC="${FAKE_RPM_RC:-0}" FAKE_RHUI_NAME="${FAKE_RHUI_NAME:-}" APT_CONFIG="${APT_CONFIG_FILE:-}" \
        FAKE_CHILD="$work/child.pid" \
        timeout -k 2 30 bash "$work/copy.sh" > "$work/out" 2>/dev/null
    local rc=$?
    KILLED=0
    [ "$rc" -ge 124 ] && KILLED=1
    ended=$(date +%s%N)
    OUT=$(cat "$work/out")
    CALLS=$(cut -d' ' -f2- "$work/pm.log")
    first=$(head -n 1 "$work/pm.log" | cut -d' ' -f1)
    started="${first:-${FIRST_CALL_NS:-$ended}}"
    MS=$(( (ended - started) / 1000000 ))
}

# A field of the answer: result, error, or the detail of a check.
field() {
    printf '%s' "$OUT" | "$PY" -c '
import json, sys
try:
    doc = json.loads(sys.stdin.read())
except Exception:
    print("<no answer>"); sys.exit(0)
key = sys.argv[1]
if key.startswith("check:"):
    name = key[6:]
    print(next((c.get("detail", "") for c in doc["checks"] if c["name"] == name), "<none>"))
elif key.startswith("status:"):
    name = key[7:]
    print(next((c.get("status", "") for c in doc["checks"] if c["name"] == name), "<none>"))
else:
    print(doc.get(key, "<none>"))
' "$1"
}

LIMIT_WORDS="in $LIMIT seconds, the time limit of the package manager for the kernel update"

# A run that the limit must end: it ends by itself in [low, high] ms after
# the first package manager call, is BLOCKED, and its error names the limit.
check_limited() { # name low high
    local name="$1" low="$2" high="$3" err
    err=$(field error)
    if [ "$KILLED" = "1" ]; then fail "$name: the script did not end in 30 seconds"; return; fi
    if [ "$(field result)" != "BLOCKED" ]; then fail "$name: result [$(field result)], wanted BLOCKED"; return; fi
    case "$err" in *"$LIMIT_WORDS"*) ;; *) fail "$name: the error does not name the limit: [$err]"; return ;; esac
    if [ "$(field 'check:package manager time limit')" != "$LIMIT seconds" ]; then fail "$name: the check 'package manager time limit' is [$(field 'check:package manager time limit')]"; return; fi
    if [ "$MS" -lt "$low" ] || [ "$MS" -gt "$high" ]; then fail "$name: ended $MS ms after the first call, wanted $low to $high"; return; fi
    pass "$name ($MS ms)"
}

PATH_STUBS="$bin:$PATH"
L_MS=$((LIMIT * 1000))
# The bound below the limit: the script keeps its end time with bash SECONDS,
# which counts whole wall-clock seconds, so a call that starts just after a
# second boundary gets up to 1 s less than the time that is left (at most 1 s
# of 45 minutes on a machine). A limit 2 s short still ends below this bound.
LOW=$((L_MS - 1300))
# The bound above the limit: timeout's own start and end on a loaded PC
# (measured under WSL with every processor busy). A limit that starts again
# for each call ends 4 s later (10 s), and a run with no limit at 30 s.
HIGH=$((L_MS + 2500))

# 1. Each package manager, in each call the script makes, ends at the limit.
FAKE_DO=hang
FAKE_MATCH=" update " run_machine ubuntu 5.15.0-1019-azure "$PATH_STUBS"
check_limited "apt-get update that never ends" "$LOW" "$HIGH"
case "$CALLS" in *install*) fail "apt-get install ran after the limit stopped apt-get update" ;; *) pass "apt-get install does not run after the limit" ;; esac
case "$(field error)" in "apt-get did not end $LIMIT_WORDS"*) pass "the error starts with the package manager and the limit" ;; *) fail "the error is [$(field error)]" ;; esac
FAKE_MATCH=" install " run_machine ubuntu 5.15.0-1019-azure "$PATH_STUBS"
check_limited "apt-get install that never ends" "$LOW" "$HIGH"
FAKE_MATCH=" upgrade " run_machine rhel 5.14.0-427.13.1.el9_4.x86_64 "$PATH_STUBS"
check_limited "dnf upgrade that never ends" "$LOW" "$HIGH"
case "$CALLS" in *"dnf -y upgrade kernel"*) pass "dnf upgrade ran" ;; *) fail "dnf upgrade did not run: [$CALLS]" ;; esac
FAKE_RPM_RC=1 FAKE_MATCH=" install " run_machine almalinux 5.14.0-427.13.1.el9_4.x86_64 "$PATH_STUBS"
check_limited "dnf install that never ends" "$LOW" "$HIGH"
# yum: a machine with no dnf. A PATH of its own: the stubs without dnf, and
# only the host tools the script and the stubs use, so a host dnf is not seen.
mkdir -p "$work/nodnf"
for t in "$bin"/*; do [ "$(basename "$t")" = "dnf" ] || ln -s "$t" "$work/nodnf/$(basename "$t")"; done
for t in bash sh env sed tr grep find sort tail head cat awk mktemp rm cut basename date sleep timeout; do
    [ -e "$work/nodnf/$t" ] || ln -s "$(command -v "$t")" "$work/nodnf/$t"
done
if PATH="$work/nodnf" command -v dnf >/dev/null 2>&1; then fail "the yum PATH has a dnf"; fi
FAKE_MATCH=" update " run_machine centos 3.10.0-1160.el7.x86_64 "$work/nodnf"
check_limited "yum update that never ends" "$LOW" "$HIGH"
case "$CALLS" in *"yum -y update kernel"*) pass "yum update ran" ;; *) fail "yum update did not run: [$CALLS]" ;; esac
FAKE_MATCH=" update " run_machine sles 5.14.21-150500.33.3-azure "$PATH_STUBS"
check_limited "zypper update that never ends" "$LOW" "$HIGH"
FAKE_RPM_RC=1 FAKE_MATCH=" install " run_machine azurelinux 6.6.47.1-1.azl3 "$PATH_STUBS"
check_limited "tdnf install that never ends" "$LOW" "$HIGH"
FAKE_RHUI_NAME=rhui-azure-rhel9 FAKE_MATCH="microsoft-azure" run_machine rhel 5.14.0-427.13.1.el9_4.x86_64 "$PATH_STUBS"
check_limited "RHUI client update that never ends" "$LOW" "$HIGH"
case "$(field 'check:rhui client')" in *"did not end in $LIMIT seconds"*) pass "the check 'rhui client' names the limit" ;; *) fail "the check 'rhui client' is [$(field 'check:rhui client')]" ;; esac
case "$CALLS" in *"upgrade kernel"*) fail "the kernel update ran after the limit stopped the RHUI client update" ;; *) pass "the kernel update does not run after the limit stopped the RHUI client update" ;; esac
# The limit stops the children of a package manager too (apt starts its
# download methods as children): timeout signals the whole process group.
rm -f "$work/child.pid"
FAKE_DO=child FAKE_MATCH=" install " run_machine ubuntu 5.15.0-1019-azure "$PATH_STUBS"
check_limited "apt-get install with a child process that never ends" "$LOW" "$HIGH"
child=$(cat "$work/child.pid" 2>/dev/null)
if [ -z "$child" ]; then fail "the child process of the package manager did not start"
elif kill -0 "$child" 2>/dev/null; then fail "the child process of the package manager still runs after the limit"; kill "$child" 2>/dev/null
else pass "the child process of the package manager stops at the limit"; fi

# 2. One limit for the whole script: a call that starts 4 s in gets 2 s.
# A limit of its own for each call would end 4 s later than the bound.
# The update takes 4 s and succeeds; the install never ends.
cat > "$bin/apt-get" <<'EOF'
#!/bin/bash
echo "$(date +%s%N) $(basename "$0") $*" >> "$FAKE_LOG"
case " $* " in
    *" update "*) sleep 4; exit 0 ;;
    *" install "*) sleep 60; exit 0 ;;
esac
exit 0
EOF
chmod +x "$bin/apt-get"
FAKE_DO="" run_machine ubuntu 5.15.0-1019-azure "$PATH_STUBS"
check_limited "apt-get install after a slow update gets only the time that is left" "$LOW" "$HIGH"
case "$CALLS" in *install*) pass "apt-get install ran after the slow update" ;; *) fail "apt-get install did not run: [$CALLS]" ;; esac
cat > "$bin/dnf" <<'EOF'
#!/bin/bash
echo "$(date +%s%N) $(basename "$0") $*" >> "$FAKE_LOG"
case " $* " in
    *"microsoft-azure"*) sleep 4; exit 0 ;;
    *" upgrade "*) sleep 60; exit 0 ;;
esac
exit 0
EOF
chmod +x "$bin/dnf"
FAKE_RHUI_NAME=rhui-azure-rhel9 FAKE_DO="" run_machine rhel 5.14.0-427.13.1.el9_4.x86_64 "$PATH_STUBS"
check_limited "dnf after a slow RHUI client update gets only the time that is left" "$LOW" "$HIGH"

# 3. A package manager that ignores TERM is killed PM_KILL_AFTER seconds later.
for pm in apt-get dnf; do
    cat > "$bin/$pm" <<'EOF'
#!/bin/bash
echo "$(date +%s%N) $(basename "$0") $*" >> "$FAKE_LOG"
case " $* " in
    *"$FAKE_MATCH"*)
        case "$FAKE_DO" in
            deaf) trap '' TERM; sleep 60 & echo $! > "$FAKE_CHILD"; wait; exit 0 ;;
            fail124) echo "a failure of its own" >&2; exit 124 ;;
            fail100) echo "E: Unable to locate package" >&2; exit 100 ;;
        esac ;;
esac
exit 0
EOF
    chmod +x "$bin/$pm"
done
rm -f "$work/child.pid"; FAKE_DO=deaf FAKE_MATCH=" install " run_machine ubuntu 5.15.0-1019-azure "$PATH_STUBS"
check_limited "apt-get that ignores TERM is killed" "$((LOW + KILL_AFTER * 1000))" "$((HIGH + KILL_AFTER * 1000))"
# uutils timeout (Ubuntu 26.04) can leave the sleep of the stand-in alive after KILL; it ignores TERM, so KILL it, so no process holds the work folder.
child=$(cat "$work/child.pid" 2>/dev/null); [ -n "$child" ] && kill -9 "$child" 2>/dev/null; rm -f "$work/child.pid"

# 3b. pm_limited itself, lifted from the script: when the time is already up
# (0 or fewer seconds left), it starts nothing and names the limit. GNU
# timeout reads a duration of 0 as no limit at all, so this guard is the limit.
eval "$(awk '/^[a-z_]+\(\) \{/{f=1; print; if ($0 ~ /\}[[:space:]]*$/) f=0; next} f{print} f && /^\}/{f=0}' "$work/copy.sh")"
for back in 0 3; do
    # shellcheck disable=SC2034 # the lifted pm_limited reads them
    PM_LIMIT=$LIMIT
    # shellcheck disable=SC2034 # the lifted pm_limited reads it
    PM_KILL_AFTER=$KILL_AFTER
    PM_LIMIT_REACHED=""
    # shellcheck disable=SC2034 # the lifted pm_limited reads it
    PM_DEADLINE=$((SECONDS - back))
    : > "$work/pm.log"
    pm_limited env FAKE_LOG="$work/pm.log" FAKE_MATCH="<none>" FAKE_DO="" "$bin/apt-get" -y install linux-azure
    rc=$?
    if [ "$rc" = "124" ] && [ "$PM_LIMIT_REACHED" = "1" ] && [ ! -s "$work/pm.log" ]; then
        pass "pm_limited starts nothing when the time is up ($back s ago)"
    else
        fail "pm_limited when the time is up ($back s ago): exit $rc, limit [$PM_LIMIT_REACHED], calls [$(cat "$work/pm.log")]"
    fi
done
# 4. A failure of its own keeps its own words, at once.
for how in fail124 fail100; do
    FAKE_DO=$how FAKE_MATCH=" install " run_machine ubuntu 5.15.0-1019-azure "$PATH_STUBS"
    err=$(field error)
    if [ "$KILLED" = "1" ]; then fail "$how: the script did not end"
    elif [ "$(field result)" != "BLOCKED" ]; then fail "$how: result [$(field result)]"
    else
        case "$err" in
            *"time limit"*) fail "$how: the error names the limit, which was not reached: [$err]" ;;
            *"exit code ${how#fail}"*) pass "$how keeps its own words ($MS ms)" ;;
            *) fail "$how: the error is [$err]" ;;
        esac
    fi
done

# 5. The real apt-get against a repository that sends one byte each 0.2 s
# (apt's own timeout is for idle time, so it never ends), and against one
# that answers at once with a body that is not a repository file.
if [ "$REAL_APT" = "1" ]; then
    rbin="$work/rbin"
    mkdir -p "$rbin"
    cp "$bin/uname" "$rbin/uname"
    for mode in trickle ok; do
        stop_server
        rm -f "$work/port" "$work/port.log" "$work/port.err"
        GH_ADDR=127.0.0.2 perl "$server" "$mode" "$work/port" >/dev/null 2>"$work/port.err" &
        SRV=$!
        # GUEST-HTTP-SCRIPT-NO-REQUEST-1: the one wait for the port; a server
        # with no port is its own failure, never "the request did not reach".
        if ! gh_wait_port "$work/port" "$SRV"; then fail "real apt-get, $mode: the test server did not start"; continue; fi
        a="$work/apt-$mode"
        mkdir -p "$a/lists/partial" "$a/cache/archives/partial" "$a/etc/sources.list.d" "$a/etc/preferences.d" "$a/etc/apt.conf.d" "$a/log"
        : > "$a/status"
        echo "deb [trusted=yes] http://127.0.0.2:$PORT/ubuntu jammy main" > "$a/etc/sources.list"
        {
            echo "Dir::State::Lists \"$a/lists\";"
            echo "Dir::State::status \"$a/status\";"
            echo "Dir::Cache \"$a/cache\";"
            echo "Dir::Etc::sourcelist \"$a/etc/sources.list\";"
            echo "Dir::Etc::sourceparts \"$a/etc/sources.list.d\";"
            echo "Dir::Etc::parts \"$a/etc/apt.conf.d\";"
            echo "Dir::Etc::preferencesparts \"$a/etc/preferences.d\";"
            echo "Dir::Log \"$a/log\";"
            echo "Debug::NoLocking \"true\";"
        } > "$a/apt.conf"
        FIRST_CALL_NS=$(date +%s%N)
        APT_CONFIG_FILE="$a/apt.conf" FAKE_DO="" run_machine ubuntu 5.15.0-1019-azure "$rbin:$PATH"
        unset FIRST_CALL_NS
        n=0; [ -f "$work/port.log" ] && n=$(wc -l < "$work/port.log" | tr -d ' ')
        if [ "$n" -lt 1 ]; then fail "real apt-get, $mode: the request did not reach the server"; continue; fi
        if [ "$mode" = "trickle" ]; then
            # Measured from the script start: the script reaches apt-get in
            # well under a second.
            check_limited "real apt-get against a repository that sends one byte each 0.2 s" "$LOW" "$((HIGH + 1500))"
        else
            err=$(field error)
            if [ "$KILLED" = "1" ] || [ "$(field result)" != "BLOCKED" ]; then fail "real apt-get, ok: result [$(field result)]"
            else
                case "$err" in *"time limit"*) fail "real apt-get, ok: the error names the limit: [$err]" ;; *) pass "real apt-get, a fast failure keeps its own words ($MS ms)" ;; esac
            fi
        fi
    done
    stop_server
else
    echo "SKIP: real apt-get (VMF_PM_LIMIT_NO_APT=1)"
fi

echo "$failures failure(s)"
[ "$failures" -eq 0 ]
