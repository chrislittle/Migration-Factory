#!/usr/bin/perl
# GUEST-HTTP-WHOLE-LIMIT-1: a local HTTP server for the tests of the Linux
# guest scripts' HTTP reads (tests/linux/guest-http-limit.test.sh and
# tests/unit/GuestHttpWholeLimit.Tests.ps1). One connection at a time.
#
#   perl http-stall-server.pl <mode> <portfile>
#
# It listens on $GH_ADDR (default 127.0.0.2) and an ephemeral port, writes
# the port to <portfile>, and appends one line to <portfile>.log for each
# request it reads, so a test can prove that the request arrived. When a
# connection ends it appends to <portfile>.held the time in ms from the
# request to the close by the client: the time the client held the answer,
# with no process start in it (GUEST-HTTP-LATE-HEADERS-BOUND-FLAKY-1: under
# Git's bash with every processor busy, the start of curl added 1 to 2
# seconds to each call).
# 127.0.0.2, not 127.0.0.1: under WSL with mirrored networking 127.0.0.1 is
# the Windows loopback, and a listener there inside WSL got no connection
# (measured 2026-12-13); 127.0.0.2 is loopback in WSL, in Git Bash and on Linux.
#
# Modes:
#   ok       a whole answer: a body like the Instance Metadata Service's;
#   headers  the status line and the headers, then nothing, connection open;
#   partial  the whole JSON body, under a Content-Length that says more is to come;
#   trickle  the headers and the start of the body, then one byte each 0.2 s;
#   silent   reads the request and sends nothing.
# It ends by itself after 120 seconds.
use strict;
use warnings;
use IO::Socket::INET;
use IO::Select;
# SHELL-STANDIN-LIMIT-1: the held time is counted on CLOCK_MONOTONIC, a clock
# that only moves forward. Before, it was Time::HiRes::time, the wall clock,
# which a clock step moves. A perl with no CLOCK_MONOTONIC stops here, and
# the harness says NO SERVER with this error.
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
sub now { return clock_gettime(CLOCK_MONOTONIC); }

$SIG{PIPE} = 'IGNORE';
# The server ends by itself after 120 seconds, so a test that stops before
# it kills the server leaves nothing running.
alarm(120);
my ($mode, $portfile) = @ARGV;
my $addr = $ENV{GH_ADDR} || '127.0.0.2';
my $srv = IO::Socket::INET->new(LocalAddr => $addr, LocalPort => 0, Listen => 5, ReuseAddr => 1) or die "listen: $!";
open(my $fh, '>', "$portfile.tmp") or die "port file: $!";
print $fh $srv->sockport;
close $fh;
rename("$portfile.tmp", $portfile) or die "port file: $!";

my $body = '{"vmSize":"Standard_D2s_v5","securityProfile":{"securityType":"TrustedLaunch"}}';

# The time from the request to now, appended to <portfile>.held.
sub held {
    my $t0 = shift;
    if (open(my $h, '>>', "$portfile.held")) { printf $h "%d\n", (now() - $t0) * 1000; close $h; }
}

# Hold the connection until the client closes it.
sub gone {
    my ($c, $t0) = @_;
    my $s = IO::Select->new($c);
    while (1) {
        if ($s->can_read(0.2)) {
            my $b;
            my $n = sysread($c, $b, 1);
            last if !$n;
        }
    }
    held($t0);
    close $c;
}

while (my $c = $srv->accept) {
    $c->autoflush(1);
    while (defined(my $line = <$c>)) { last if $line =~ /^\r?\n$/; }
    my $t0 = now();
    if (open(my $log, '>>', "$portfile.log")) { print $log "request\n"; close $log; }
    if ($mode eq 'ok') {
        print $c "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " . length($body) . "\r\nConnection: close\r\n\r\n$body";
        held($t0);
        close $c;
        next;
    }
    if ($mode eq 'silent') { gone($c, $t0); next; }
    print $c "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 100000\r\n\r\n";
    if ($mode eq 'headers') { gone($c, $t0); next; }
    if ($mode eq 'partial') { print $c $body; gone($c, $t0); next; }
    print $c '{"vmSize":"Standard_D2s_v5",';
    while (1) {
        select(undef, undef, undef, 0.2);
        last unless print $c ' ';
    }
    held($t0);
    close $c;
}
