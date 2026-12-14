#!/usr/bin/perl
# Runs one `agy --input-format stream-json --output-format stream-json` session for the wait
# test: sends one prompt, keeps the input open for LIMIT seconds (so that a turn the session
# starts by itself, without a second prompt, is seen), then closes it and waits up to 60 s for
# the process to end (TERM, then KILL, to its process group after that).
#
#   perl probe-stream.pl LOG STEP LIMIT RAW PROMPT -- agy ARGS...
#
# Appends one JSON line per event to LOG: when it came, the event's name, and for a step its
# type, state and tool name, for a result its status, turn count and conversation id. Never a
# response's text, a tool's parameters or output. The raw stream goes to RAW (the person's own
# file, next to the other outputs of the trial).
use strict;
use warnings;
use JSON::PP;
use IO::Select;
use POSIX ();
use Fcntl qw(:flock);

my ($log, $step, $limit, $raw, $prompt, $sep, @cmd) = @ARGV;
die "usage: probe-stream.pl LOG STEP LIMIT RAW PROMPT -- COMMAND...\n"
  unless defined $sep && $sep eq '--' && @cmd && defined $limit && $limit =~ /\A[0-9]{1,5}\z/;
my $json = JSON::PP->new->utf8->canonical(1);
$SIG{CHLD} = 'DEFAULT';

sub word { my ($v) = @_; defined $v && !ref $v && $v =~ /\A[A-Za-z0-9._:\/-]{1,100}\z/ ? $v : undef }

sub record {
  my (%f) = @_;
  eval {
    open(my $fh, '>>', $log) or die;
    flock($fh, LOCK_EX);
    print $fh $json->encode({ src => 'stream', step => $step, t => time(), %f }), "\n";
    close($fh);
  };
}

pipe(my $in_r, my $in_w) or die "pipe: $!\n";
pipe(my $out_r, my $out_w) or die "pipe: $!\n";
my $pid = fork() // die "fork: $!\n";
if (!$pid) {
  # a process group of its own, so that what it starts can be ended with it
  setpgrp(0, 0);
  close $in_w;
  close $out_r;
  open(STDIN, '<&', $in_r) or POSIX::_exit(127);
  open(STDOUT, '>&', $out_w) or POSIX::_exit(127);
  { no warnings 'exec'; exec @cmd; }
  POSIX::_exit(127);
}
close $in_r;
close $out_w;
open(my $rawfh, '>', $raw) or die "$raw: $!\n";
$rawfh->autoflush(1);

record(event => 'stream_start');
{
  my $line = $json->encode({ event => 'user', message => { content => $prompt } }) . "\n";
  local $SIG{PIPE} = 'IGNORE';
  syswrite($in_w, $line);
}

my $sel = IO::Select->new($out_r);
my $buf = '';
my $open = 1;
my $closed_at;
my $until = time() + $limit;

sub event {
  my ($text) = @_;
  print $rawfh $text, "\n";
  my $e = eval { $json->decode($text) };
  if (ref $e ne 'HASH') { record(event => 'unreadable'); return }
  my $name = word($e->{event}) // '(odd)';
  my %f = (event => $name);
  if ($name eq 'step_update' && ref $e->{step_update} eq 'HASH') {
    my $s = $e->{step_update};
    $f{$_} = word($s->{$_}) for qw(step_type state tool_name);
    $f{step_index} = $s->{step_index} if defined $s->{step_index} && $s->{step_index} =~ /\A[0-9]{1,6}\z/;
    $f{tool_error} = JSON::PP::true if ref $s->{tool_info} eq 'HASH' && $s->{tool_info}{error};
  } elsif ($name eq 'result' && ref $e->{result} eq 'HASH') {
    my $r = $e->{result};
    $f{status} = word($r->{status});
    $f{conversation_id} = word($r->{conversation_id});
    $f{num_turns} = $r->{num_turns} if defined $r->{num_turns} && $r->{num_turns} =~ /\A[0-9]{1,6}\z/;
  } elsif ($name eq 'init') {
    $f{conversation_id} = word($e->{conversation_id});
  }
  record(%f);
}

while (1) {
  my $now = time();
  if ($open && $now >= $until) {
    close $in_w;
    $open = 0;
    $closed_at = $now;
    record(event => 'input_closed');
  }
  last if !$open && $now >= $closed_at + 60;
  my @ready = $sel->can_read(1);
  next unless @ready;
  my $n = sysread($out_r, my $chunk, 65536);
  next if !defined $n && $!{EINTR};
  if (!$n) {    # the process closed its output: a last line without its newline counts too
    event($buf) if $buf =~ /\S/;
    last;
  }
  $buf .= $chunk;
  while ($buf =~ s/\A([^\n]*)\n//) {
    my $text = $1;
    event($text) if $text =~ /\S/;
  }
}

# ended: by itself, or TERM and then KILL to its group
my ($how, $st) = ('exited', undef);
my $gone = 0;    # waitpid -1: not ours to wait for any more, so not ours to signal either
my $reaped = sub {
  my $r = waitpid($pid, POSIX::WNOHANG());
  $st = $? if $r == $pid;
  $gone = 1 if $r < 0;
  return $r != 0;
};
if (!$reaped->()) {
  close $in_w if $open;
  my $t = time() + 5;
  select(undef, undef, undef, 0.2) until $reaped->() || time() >= $t;
}
if (!defined $st && !$gone) {
  kill 'TERM', -$pid;
  sleep 2;
  kill 'KILL', -$pid;
  waitpid($pid, 0);
  $st = $?;
  $how = 'ended by the runner';
}
record(event => 'stream_end', how => $how,
  !defined $st ? (exit => undef) : ($st & 127) ? (signal => $st & 127) : (exit => $st >> 8));
