#!/usr/bin/perl
# A hook command for the probe. It reads the hook's JSON input on stdin and appends one JSON
# line to the log file named by its first argument: the event name, the conversation id, the
# agent's working folder, the tool call's id and tool name (for the tool events), the names
# of the input's keys, and the names of the hook's own environment variables whose value
# equals the conversation id; for `Stop`, also `fullyIdle` and `continuationActive` (true or
# false) and `terminationReason` (a plain word). No other value is logged (no prompt, no
# transcript path, no tool arguments, no variable's value). A value of another shape is logged
# as its shape only.
#
# It changes nothing in the conversation. It prints {} for every event, before it writes the
# log, and always exits 0, also when the log cannot be written. Under Antigravity CLI 1.5.25's
# hooks.md, {} is the "change nothing" answer of SessionStart (no injectSteps), PreInvocation
# and PostInvocation (no injectSteps, default terminationBehavior), PostToolUse (no
# overwriteResult) and Stop (a decision other than "continue" lets the agent stop).
# PreToolUse has no such answer: its `decision` is required, "allow" approves the call
# outright and "ask" prompts, so the probe's hook file does not register PreToolUse at all.
#
#   perl probe-hook.pl /absolute/path/probe.jsonl
use strict;
use warnings;
use JSON::PP;
use Fcntl qw(:flock);
use FindBin ();
require "$FindBin::RealBin/probe-common.pl";

my $log = shift @ARGV;
my $json = JSON::PP->new->utf8->canonical(1);

{
  local $| = 1;
  print "{}\n";
}

my $text = do { local $/; <STDIN> } // '';
my $input = eval { $json->decode($text) };
$input = {} unless ref $input eq 'HASH';

sub shape {
  my ($v) = @_;
  return ref $v ? '(odd: ' . lc(ref $v) . ')' : '(odd: string, ' . length($v) . ' chars)';
}

# An id as it came if it looks like one; its shape if not; null only when it is absent.
sub id {
  my ($v) = @_;
  return undef unless defined $v;
  return (!ref $v && $v =~ /\A[A-Za-z0-9._:\/-]{1,100}\z/) ? $v : shape($v);
}

my $cwd = $input->{cwd};
$cwd = ref $cwd ? shape($cwd) : ProbeCommon::folder($cwd);

my @keys = map { /\A[A-Za-z0-9._:\/-]{1,100}\z/ ? $_ : '(odd key)' } sort keys %$input;
@keys = (@keys[0 .. 49], '(more keys)') if @keys > 50;

my $call = ref $input->{toolCall} eq 'HASH' ? $input->{toolCall} : undef;

# A JSON true or false as it came; anything else as its shape; null when absent.
sub flag {
  my ($v) = @_;
  return undef unless defined $v;
  return JSON::PP::is_bool($v) ? ($v ? JSON::PP::true : JSON::PP::false) : shape($v);
}
my %stop = (($input->{hookEventName} // '') eq 'Stop')
  ? (fully_idle => flag($input->{fullyIdle}), continuation_active => flag($input->{continuationActive}),
    termination_reason => id($input->{terminationReason}))
  : ();

eval {
  my $line = $json->encode({
    src => 'hook',
    t => time(),
    pid => $$,
    ppid => getppid(),
    event => id($input->{hookEventName}),
    conversation_id => id($input->{conversationId}),
    cwd => $cwd,
    keys => \@keys,
    # the tool events: which call (its id, as in PreToolUse and PostToolUse) and which tool
    tool_call_id => $call ? id($call->{id}) : undef,
    tool => $call ? id($call->{name}) : undef,
    env_equals => ProbeCommon::env_equals($input->{conversationId}),
    known_env => ProbeCommon::known_env(),
    %stop,
  });
  open(my $fh, '>>', $log) or die;
  flock($fh, LOCK_EX);
  print $fh "$line\n";
  close($fh);
} if defined $log;

exit 0;
