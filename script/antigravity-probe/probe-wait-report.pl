#!/usr/bin/perl
# Reads the wait trials' log (run-wait-trials.sh) and answers P10 to P13 in one line each:
#
#   perl probe-wait-report.pl /absolute/path/probe.jsonl
#
# P10 how long a tool call may run by default (T60, T300); P11 whether `timeoutSeconds` lifts
# that (T900); P12 whether a probe call run as a background task starts a turn of its own when
# it returns (WB); P13 the same for Antigravity's own timer, the control (K), and for a
# background terminal command (WR); P14 whether `timeoutSeconds` -1 is taken and turns the
# limit off (TU); P15 what happens to a background call held past the default limit (WBC).
# Times are seconds after the step started.
use strict;
use warnings;
use JSON::PP;

my $log = shift @ARGV or die "usage: probe-wait-report.pl LOG_FILE\n";
open(my $fh, '<', $log) or die "$log: $!\n";
my @lines;
for (<$fh>) {
  my $l = eval { JSON::PP->new->decode($_) } or next;
  push @lines, $l if ref $l eq 'HASH';
}

sub first { my ($want) = @_; (grep { $want->($_) } @lines)[0] }
sub all { my ($want) = @_; grep { $want->($_) } @lines }
sub src { my ($l, $s) = @_; ($l->{src} // '') eq $s }

sub call { my ($note) = @_; first(sub { src($_[0], 'mcp') && ($_[0]{method} // '') eq 'tools/call' && ($_[0]{note} // '') eq $note }) }
sub hold_end { my ($note) = @_; first(sub { src($_[0], 'mcp') && ($_[0]{event} // '') eq 'hold_end' && ($_[0]{note} // '') eq $note }) }
sub runner { my ($step) = @_; first(sub { src($_[0], 'runner') && ($_[0]{step} // '') eq $step }) }
sub stream { my ($step, $event) = @_; all(sub { src($_[0], 'stream') && ($_[0]{step} // '') eq $step && ($_[0]{event} // '') eq $event }) }

# A hold step: how the call ended and what the turn's output said.
sub held {
  my ($step) = @_;
  my $r = runner($step) or return "$step not run";
  my $c = call($step) or return "$step: no call with note $step (exit $r->{exit}; $r->{detail})";
  my $started = first(sub { src($_[0], 'mcp') && ($_[0]{event} // '') eq 'hold_start' && ($_[0]{note} // '') eq $step });
  my $h = hold_end($step);
  my $how = !exists $c->{hold} ? 'the call asked for no hold (answered at once)'
    : !$started ? "the call was not held (hold $c->{hold}; answered at once)"
    : $h ? "the call held $h->{held} s, then: $h->{how}"
    : 'the call never ended within the trial';
  return "$step: $how; " . ($r->{detail} // "exit $r->{exit}");
}

my $p10 = join('; ', held('T60'), held('T300'));
my $p11 = held('T900');

# The steps after a turn's end at FROM (seconds after T0): when the first step of any kind came
# (a background tool turning DONE is one, and is not the model), and when the first model step
# came (`step_type` agent_response: the model answering, which only a turn does).
sub quiet {
  my ($step, $t0, $from) = @_;
  my @after = sort { $a->{t} <=> $b->{t} } grep { $_->{t} - $t0 > $from } stream($step, 'step_update');
  return "no step after $from s" unless @after;
  my $first = $after[0];
  my ($model) = grep { ($_->{step_type} // '') eq 'agent_response' } @after;
  my $kind = join(' ', grep { defined && length } $first->{step_type}, $first->{tool_name}, $first->{state});
  my $what = "no step from $from s until " . ($first->{t} - $t0) . " s ($kind)";
  return $what . ($model ? ", the first model step at " . ($model->{t} - $t0) . " s" : ", and no model step after it");
}

# A wake step: did a turn of the session's own call the probe with NOTE after the first turn
# ended? The turn's end is the session conversation's first Stop hook: stream-json shows one
# `result` for the whole session (agy 1.5.26: a turn the session starts by itself adds none),
# so results are not counted. RETURNED is when what it waited for came back, when the log
# knows it.
sub woke {
  my ($step, $note, $returned, $first) = @_;
  my ($start) = stream($step, 'stream_start') or return "$step not run";
  my $t0 = $start->{t};
  my $w = call($note);
  my @results = stream($step, 'result');
  my ($init) = stream($step, 'init');
  my $conv = $init ? $init->{conversation_id} : undef;
  my @stops = defined $conv ? sort { $a->{t} <=> $b->{t} } all(sub { src($_[0], 'hook') && ($_[0]{event} // '') eq 'Stop'
    && ($_[0]{conversation_id} // '') eq $conv && $_[0]{t} >= $t0 }) : ();
  # every result an ERROR, no turn ended and nothing called: the session never ran a turn (a
  # quota error, say)
  return "$step: not tried: the session's only result" . (@results == 1 ? ' was' : 's were') .
    " an ERROR, and no turn ended or called the probe"
    if !$w && !@stops && !(defined $first && call($first)) && @results
      && !grep { ($_->{status} // '') ne 'ERROR' } @results;
  return "$step: unclear: the stream gave no init event, so the session's conversation is unknown"
    unless defined $conv;
  my $back = defined $returned ? ", what it waited for came back at " . ($returned - $t0) . " s" : '';
  my $count = scalar(@stops) . ' Stop' . (@stops == 1 ? '' : 's');
  $count .= '; the first said fullyIdle ' . ($stops[0]{fully_idle} ? 'true' : 'false')
    if @stops && JSON::PP::is_bool($stops[0]{fully_idle});
  return "$step: no: no call with note $note within the session ($count$back" .
    (@stops > 1 ? '; more than one turn ended, so a turn ran without calling it' : '') . ')' unless $w;
  my $wt = $w->{t} - $t0;
  return "$step: no: the call with note $note came from another conversation ($w->{conversation_id}, the session's is $conv)"
    if defined $conv && defined $w->{conversation_id} && $w->{conversation_id} ne $conv;
  return "$step: unclear: the call with note $note came at $wt s, but no Stop of the session's conversation was logged"
    unless @stops;
  my $ts = $stops[0]{t} - $t0;
  if ($ts < $wt) {
    my ($next) = grep { $_->{t} - $t0 >= $wt } @stops;
    my $then = $next ? ", and that turn ended at " . ($next->{t} - $t0) . " s" : ", and no Stop came after it";
    return "$step: yes: the first turn ended at $ts s$back; " . quiet($step, $t0, $ts) .
      "; a turn the session started by itself called the probe with note $note at $wt s$then ($count)";
  }
  return "$step: unclear: the first Stop and the call with note $note came in the same second ($wt s; $count)"
    if $ts == $wt;
  return "$step: not shown: the first turn waited$back and called the probe with note $note itself at $wt s; it ended at $ts s ($count)";
}

my $wb1 = hold_end('WB1');
my $p12 = call('WB1') ? woke('WB', 'WB2', $wb1 ? $wb1->{t} : undef, 'WB1')
  : (stream('WB', 'stream_start') ? "WB: no call with note WB1 within the session" : "WB not run");
my $p13 = join('; ', woke('K', 'K2'), woke('WR', 'WR2'));

# P15: a background call under the default limits, held past them: how its hold ended, and
# whether that end started model steps
sub cut {
  my ($step, $first, $note) = @_;
  my ($start) = stream($step, 'stream_start') or return "$step not run";
  my $t0 = $start->{t};
  my $c = call($first) or return "$step: no call with note $first within the session";
  my $h = hold_end($first);
  my ($init) = stream($step, 'init');
  my $conv = $init ? $init->{conversation_id} : undef;
  return "$step: unclear: the stream gave no init event, so the session's Stops are unknown" unless defined $conv;
  my @stops = sort { $a->{t} <=> $b->{t} } all(sub { src($_[0], 'hook') && ($_[0]{event} // '') eq 'Stop'
    && ($_[0]{conversation_id} // '') eq $conv && $_[0]{t} >= $t0 });
  my $how = $h ? "the call held $h->{held} s, then: $h->{how}, at " . ($h->{t} - $t0) . " s" : 'the call never ended within the trial';
  my $stop = @stops ? "; the first turn ended at " . ($stops[0]{t} - $t0) . " s, " . quiet($step, $t0, $stops[0]{t} - $t0) : '; no Stop logged';
  my $w = call($note);
  my $then = $w ? "; a turn called the probe with note $note at " . ($w->{t} - $t0) . " s" : "; no call with note $note";
  my @later = map { ($_->{t} - $t0) . ' s' . (JSON::PP::is_bool($_->{fully_idle}) ? ' (fullyIdle ' . ($_->{fully_idle} ? 'true' : 'false') . ')' : '') } @stops[1 .. $#stops];
  my $more = @later ? "; later Stops at " . join(', ', @later) : '';
  return "$step: $how$stop$then$more";
}

print "P10 a tool call may run by default: $p10\n";
print "P11 timeoutSeconds lifts the limit: $p11\n";
print "P12 a background probe call starts a turn when it returns: $p12\n";
print "P13 the timer (control) and a background terminal command: $p13\n";
print "P14 timeoutSeconds -1 turns the limit off: " . held('TU') . "\n";
print "P15 a background call under the default limits: " . cut('WBC', 'WBC1', 'WBC2') . "\n";
