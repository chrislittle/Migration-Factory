# shellcheck shell=bash
# GUEST-HTTP-SCRIPT-NO-REQUEST-1: the one wait for the port of
# http-stall-server.pl, for every test that starts it (sourced by
# tests/linux/guest-http-limit.test.sh, tests/linux/package-manager-limit.test.sh
# and the harness of tests/unit/GuestHttpWholeLimit.Tests.ps1).
#
# Before, each copy waited 100 tries of 0.1 s and went on when the port file
# was not there. The address then became http://127.0.0.2: with no port, curl
# asked port 80, and the test said "0 requests" - the same as a request that
# did not arrive. That is one candidate cause of the failure of main CI run
# 49664641580, reproduced on a PC; the CI log could not say which it was. The
# start of the server is not what a test bounds, so the wait is long, and a
# server with no port is its own line.
#
# The limit is a time, not a count of tries: under Git's bash each try starts
# a sleep process, and 20 tries took more than 4 seconds, so a count of tries
# is a wait several times as long as it says. The wait ends at the first of:
# the port is there, the server process ended, <seconds> on the bash clock
# (SECONDS), or <seconds> x 10 tries (a second limit, if the clock moves back).
#
#   gh_wait_port <portfile> <server pid> [<seconds>]
#
# Sets PORT and returns 0 when the port file holds a port. Else it prints one
# line that starts "NO SERVER:" and returns 1. The server's error output, when
# the caller sends it to <portfile>.err, is in the line.
GH_PORT_SECONDS_DEFAULT=60

gh_wait_port() {
    local file="$1" pid="$2" limit="${3:-$GH_PORT_SECONDS_DEFAULT}" n=0 start state err
    local tries=$((limit * 10))
    start=$SECONDS
    PORT=""
    while [ "$n" -lt "$tries" ] && [ $((SECONDS - start)) -lt "$limit" ]; do
        [ -s "$file" ] && break
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
        n=$((n + 1))
    done
    [ -s "$file" ] && PORT=$(cat "$file" 2>/dev/null)
    case "$PORT" in
        '' | *[!0-9]*) ;;
        *) return 0 ;;
    esac
    PORT=""
    if kill -0 "$pid" 2>/dev/null; then state="it still runs"; else state="it ended"; fi
    err=$(tr '\n' ' ' < "$file.err" 2>/dev/null)
    echo "NO SERVER: the test server wrote no port in $((SECONDS - start)) seconds, after $n tries; the limit is $limit seconds. The server: $state. Its errors: [${err}]"
    return 1
}
