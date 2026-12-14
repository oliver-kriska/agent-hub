#!/usr/bin/perl
# Runs a command with a time limit that holds for a Go program too (`agy` ignores SIGALRM, so
# `alarm` and `exec` cannot stop it): the command runs in a process group of its own, and
# after SECS seconds that group gets TERM and, 5 s later, KILL.
#
#   perl probe-limit.pl SECS COMMAND [ARGS...]
#
# Exits with the command's exit code, 128 + the signal that ended it, or 124 when the limit
# ended it (and says so on stderr). stdin, stdout and stderr are the command's own.
use strict;
use warnings;
use POSIX ();

my ($secs, @cmd) = @ARGV;
die "usage: probe-limit.pl SECS COMMAND [ARGS...]\n" unless defined $secs && $secs =~ /\A[0-9]{1,6}\z/ && @cmd;
$SIG{CHLD} = 'DEFAULT';

my $pid = fork() // die "probe-limit: cannot fork: $!\n";
if (!$pid) {
  setpgrp(0, 0);
  { no warnings 'exec'; exec @cmd; }
  print STDERR "probe-limit: cannot start $cmd[0]: $!\n";
  POSIX::_exit(127);
}

my $until = time() + $secs;
my $st;
while (1) {
  my $r = waitpid($pid, POSIX::WNOHANG());
  if ($r == $pid) { $st = $?; last }
  if ($r < 0) { $st = 0; last }    # not a child of ours any more: nothing to wait for
  last if time() >= $until;
  select(undef, undef, undef, 0.2);
}
if (!defined $st) {
  print STDERR "probe-limit: $cmd[0] ran past its limit of $secs s: ended\n";
  kill 'TERM', -$pid;
  my $t = time() + 5;
  select(undef, undef, undef, 0.2) while waitpid($pid, POSIX::WNOHANG()) == 0 && time() < $t;
  kill 'KILL', -$pid;
  waitpid($pid, 0);
  exit 124;
}
exit(($st & 127) ? 128 + ($st & 127) : $st >> 8);
