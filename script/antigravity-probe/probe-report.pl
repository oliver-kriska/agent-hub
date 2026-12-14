#!/usr/bin/perl
# Reads the probe's log and prints what the trial asks:
#   - one block per MCP process (its marker): pid, ancestors, folder, client, sentinels and
#     environment names, how many tools/call it got, and which conversations and notes;
#   - every tools/call with no current conversation id;
#   - for each conversation id seen by a hook, which MCP processes served calls for it;
#   - for each tools/call, whether a tool hook (PreToolUse or PostToolUse) with the same
#     conversation id came within 30 seconds of it;
#   - the terminal probe's lines (probe-env.pl), the wake test's lines and the runner's steps;
#   - one plain line per question, P1 to P9.
#
#   perl probe-report.pl /absolute/path/probe.jsonl
use strict;
use warnings;
use JSON::PP;

my $log = shift @ARGV or die "usage: probe-report.pl LOG_FILE\n";
open(my $fh, '<', $log) or die "cannot open $log: $!\n";
my $json = JSON::PP->new;
my @lines = grep { ref $_ eq 'HASH' } map { eval { $json->decode($_) } } <$fh>;

sub list { my ($l) = @_; ref $l eq 'ARRAY' && @$l ? join(', ', @$l) : 'none' }
sub chain { my ($l) = @_; ref $l eq 'ARRAY' && @$l ? join(' < ', @$l) : '?' }
# the known variables that are set, by name
sub known {
  my ($k) = @_;
  return '?' unless ref $k eq 'HASH';
  my @set = grep { $k->{$_} } sort keys %$k;
  return @set ? join(', ', @set) : 'none of ' . join(', ', sort keys %$k);
}

# how a send ended: " (exit N)", " (signal N)" or nothing
sub ended {
  my ($w) = @_;
  return defined $w->{exit} ? " (exit $w->{exit})" : defined $w->{signal} ? " (signal $w->{signal})" : '';
}

# the client's capabilities, as `name (sub, sub)`
sub caps {
  my ($c) = @_;
  return '?' unless ref $c eq 'HASH';
  return 'nothing' unless %$c;
  return join(', ', map { ref $c->{$_} eq 'ARRAY' && @{$c->{$_}} ? "$_ (" . join(', ', @{$c->{$_}}) . ')' : $_ } sort keys %$c);
}

my (%proc, @calls, @hooks, @envs, @runner, @wakes, @wake_refused);
for my $l (@lines) {
  my $src = $l->{src} // '';
  if ($src eq 'mcp') {
    my $p = $proc{$l->{marker}} //= { pid => $l->{pid}, ppid => $l->{ppid}, parent => $l->{parent},
      cwd => $l->{cwd}, env => $l->{sentinel_env}, shell => $l->{sentinel_shell}, calls => 0, ids => {},
      notes => [] };
    if (($l->{event} // '') eq 'start') {
      $p->{ancestors} = $l->{ancestors};
      $p->{env_names} = $l->{env_names};
      $p->{env_uuid_names} = $l->{env_uuid_names};
      $p->{known_env} = $l->{known_env};
    }
    if (($l->{method} // '') eq 'initialize') {
      $p->{client} = join(' ', grep { defined } $l->{client_name}, $l->{client_version});
      $p->{protocol} = $l->{protocol_version};
      $p->{caps} = $l->{client_capabilities};
    }
    push @wakes, $l if ($l->{event} // '') eq 'wake';
    push @wake_refused, $l if ($l->{event} // '') eq 'wake_refused';
    if (($l->{method} // '') eq 'tools/call') {
      $p->{calls}++;
      $p->{ids}{$l->{conversation_id} // '(none)'}++;
      push @{$p->{notes}}, $l->{note} // '-';
      push @calls, $l;
    }
  } elsif ($src eq 'hook') {
    push @hooks, $l;
  } elsif ($src eq 'env') {
    push @envs, $l;
  } elsif ($src eq 'runner') {
    push @runner, $l;
  }
}

print "MCP processes: ", scalar(keys %proc), "\n";
for my $m (sort keys %proc) {
  my $p = $proc{$m};
  printf "  %s pid %s (parent %s, %s) in %s; env sentinel %s, shell sentinel %s; %d call(s)\n",
    $m, $p->{pid}, $p->{ppid}, $p->{parent} // '?', $p->{cwd} // '?', $p->{env} ? 'set' : 'unset',
    $p->{shell} ? 'set' : 'unset', $p->{calls};
  printf "    ancestors %s; client %s, protocol %s\n", chain($p->{ancestors}), $p->{client} || '?',
    $p->{protocol} // '?';
  printf "    environment names: %s; holding a UUID: %s\n", list($p->{env_names}), list($p->{env_uuid_names});
  printf "    set: %s\n", known($p->{known_env});
  printf "    client offers: %s\n", caps($p->{caps}) if $p->{caps};
  print "    conversation $_: $p->{ids}{$_} call(s)\n" for sort keys %{$p->{ids}};
  print "    notes: ", join(', ', @{$p->{notes}}), "\n" if @{$p->{notes}};
}

my @bare = grep { !defined $_->{conversation_id} } @calls;
print "\ntools/call without a current conversation id: ", scalar(@bare), " of ", scalar(@calls), "\n";
printf "  note %s, meta keys [%s]\n", $_->{note} // '-', join(', ', @{$_->{meta_keys} // []}) for @bare;

my %hook_ids;
$hook_ids{$_->{conversation_id}}{$_->{event} // '?'}++ for grep { defined $_->{conversation_id} } @hooks;
print "\nConversation ids seen by hooks: ", scalar(keys %hook_ids), "\n";
for my $id (sort keys %hook_ids) {
  my @served = grep { $proc{$_}{ids}{$id} } sort keys %proc;
  printf "  %s: events %s; served by MCP process(es) %s\n", $id,
    join(', ', map { "$_ x$hook_ids{$id}{$_}" } sort keys %{$hook_ids{$id}}),
    @served ? join(', ', @served) : 'none';
}

# A tool hook is PreToolUse (before the call) or PostToolUse (after it): either side, 30 s.
my @tool_hooks = grep { ($_->{event} // '') =~ /\A(?:PreToolUse|PostToolUse)\z/ } @hooks;
my %match;
print "\nEach tools/call against the tool hooks within 30 s of it:\n";
for my $c (@calls) {
  my @near = grep { abs($_->{t} - $c->{t}) <= 30 } @tool_hooks;
  my $id = $c->{conversation_id};
  my $m = !defined $id ? 'no id on the call'
    : (grep { ($_->{conversation_id} // '') eq $id } @near) ? 'a hook had the same id'
    : @near ? 'hooks came, none with this id' : 'no hook near it';
  $match{$m}++;
  my $env = ref $c->{env_equals} eq 'ARRAY' && @{$c->{env_equals}} ? '; held by ' . list($c->{env_equals}) : '';
  my $has = ref $c->{meta_has} eq 'HASH' ? join(', ', grep { $c->{meta_has}{$_} } sort keys %{$c->{meta_has}}) : '';
  printf "  note %s, process %s, id %s, root %s, parent %s, agent %s: %s%s\n", $c->{note} // '-', $c->{marker},
    $id // '-', $c->{root_conversation_id} // '-', $c->{parent_conversation_id} // '-', $c->{agent_name} // '-', $m, $env;
  printf "    _meta has %s (key %s)\n", $has || 'none of the known keys', $c->{conversation_id_key} // '-';
}

print "\nTerminal probe (probe-env.pl): ", scalar(@envs), " line(s)\n";
for my $e (@envs) {
  my $eq = !defined $e->{env_equals} ? 'no id given' : @{$e->{env_equals}} ? 'held by ' . list($e->{env_equals}) : 'held by none';
  printf "  note %s in %s; ancestors %s\n    environment names: %s; holding a UUID: %s; the id: %s\n",
    $e->{note} // '-', $e->{cwd} // '?', chain($e->{ancestors}), list($e->{env_names}),
    list($e->{env_uuid_names}), $eq;
  printf "    set: %s\n", known($e->{known_env});
}

print "\nWake test (agentapi send-message from inside the MCP server): ", scalar(@wakes), " sent\n";
for my $w (@wakes) {
  printf "  %s from process %s to %s via %s: %s%s%s%s\n", $w->{wake} // '?', $w->{marker} // '?',
    $w->{conversation_id} // '?', $w->{via} // '?', $w->{outcome} // '?', ended($w), defined $w->{error} ? "; error: $w->{error}" : '',
    ref $w->{output_keys} eq 'ARRAY' ? '; output keys ' . list($w->{output_keys}) : '';
}
printf "  not sent: %s (%s)\n", $_->{wake} // '?', $_->{reason} // '?' for @wake_refused;

if (@runner) {
  print "\nRunner steps:\n";
  printf "  %s: %s%s\n", $_->{step} // '?', $_->{ok} ? 'ok' : 'failed',
    defined $_->{exit} ? " (exit $_->{exit})" : '' for @runner;
}

# The answers.
print "\nAnswers\n";

{
  my @several = grep { scalar(grep { $_ ne '(none)' } keys %{$proc{$_}{ids}}) > 1 } sort keys %proc;
  my %by_id;
  for my $m (keys %proc) { $by_id{$_}{$m} = 1 for grep { $_ ne '(none)' } keys %{$proc{$m}{ids}} }
  my @spread = grep { keys %{$by_id{$_}} > 1 } sort keys %by_id;
  my $line = !@calls ? 'not tried: no tools/call in the log'
    : !%by_id ? 'unknown: no call carried a conversation id'
    : (@several ? 'a process served several conversations: '
        . join('; ', map { "$_ (notes " . join(', ', @{$proc{$_}{notes}}) . ')' } @several)
        : 'no process served more than one conversation')
      . ' (' . scalar(keys %proc) . ' process(es), ' . scalar(keys %by_id) . ' conversation(s))'
      . (@spread ? '; ' . scalar(@spread) . ' conversation(s) served by several processes (a restart, or '
        . 'one server per `agy -p` run)' : '');
  print "P1 one MCP process per what: $line\n";
}

my @odd = grep { ($_->{conversation_id} // '') =~ /\A\(odd/ } @calls;
print "P2 the current id on every call: ",
  (!@calls ? 'not tried'
    : (!@bare ? 'yes, all ' . scalar(@calls) . ' call(s)'
      : 'no: ' . scalar(@bare) . ' of ' . scalar(@calls) . ' without (notes ' . join(', ', map { $_->{note} // '-' } @bare) . ')')
      . (@odd ? '; ' . scalar(@odd) . ' with an id of an odd shape' : '')),
  "\n";

print "P3 the hook's id equals the call's id: ",
  (!@calls ? 'not tried' : !@tool_hooks ? 'unknown: no tool hook was logged'
    : ($match{'a hook had the same id'} // 0) == @calls ? 'yes, every call'
    : 'no: ' . join(', ', map { "$match{$_} $_" } sort keys %match)),
  "\n";

{
  my %chains = map { chain($_->{ancestors}) => 1 } grep { $_->{ancestors} } values %proc;
  my %names = map { $_ => 1 } map { @{$_->{env_names} // []} } values %proc;
  my @agy = grep { /agy|antigravity/i } map { @{$_->{ancestors} // []} } values %proc;
  my %agy = map { $_ => 1 } @agy;
  print "P4 the MCP server's ancestors and environment: ",
    (!%proc ? 'not tried'
      : 'ancestors ' . join(' | ', sort keys %chains) . '; named like Antigravity: '
        . (%agy ? 'yes (' . join(', ', sort keys %agy) . ')' : 'no')
        . '; environment names ' . (%names ? join(', ', sort keys %names) : 'none')),
    "\n";
}

{
  my @known = grep { ref $_->{env_equals} eq 'ARRAY' && @{$_->{env_equals}} } @envs;
  my @asked = grep { ref $_->{env_equals} eq 'ARRAY' } @envs;
  my %held = map { $_ => 1 } map { @{$_->{env_equals}} } @known;
  my %uuid = map { $_ => 1 } map { @{$_->{env_uuid_names} // []} } @envs;
  print "P5 the terminal's environment knows the conversation: ",
    (!@envs ? 'not tried'
      : @known ? 'yes, ' . join(', ', sort keys %held)
      : @asked ? 'no: no variable held the id given'
      : 'unknown: no id was given; variables holding a UUID: ' . (%uuid ? join(', ', sort keys %uuid) : 'none')),
    "\n";
}

{
  my ($sent) = grep { ($_->{step} // '') eq 'send-message W1' } @runner;
  my ($w1) = grep { ($_->{note} // '') eq 'W1' } @calls;
  my $exit = $sent && defined $sent->{exit} ? " (send-message exited $sent->{exit})" : '';
  print "P6 a message from an outside shell into a conversation that is not open starts a turn: ",
    (!$sent ? 'not tried'
      : $w1 ? 'yes: a tools/call with note W1 came ' . ($w1->{t} - $sent->{t}) . " s after the message was sent$exit"
      : !$sent->{ok} ? "unknown: the message could not be sent$exit"
      : 'no: no tools/call with note W1 came within the runner\'s wait'),
    "\n";
}

{
  my @all = grep { $_->{known_env} } map { $proc{$_} } sort keys %proc;
  my @with = grep { $_->{known_env}{ANTIGRAVITY_LS_ADDRESS} && $_->{known_env}{ANTIGRAVITY_CSRF_TOKEN} } @all;
  my %by = map { $proc{$_} => $_ } keys %proc;
  my $notes = sub { join('; ', map { $by{$_} . ' (notes ' . (@{$_->{notes}} ? join(', ', @{$_->{notes}}) : 'none') . ')' } @_) };
  print "P7 the MCP server has the language server's address and token: ",
    (!@all ? 'not tried'
      : !@with ? 'no: in none of ' . scalar(@all) . ' process(es)'
      : scalar(@with) . ' of ' . scalar(@all) . ' process(es): ' . $notes->(@with)),
    "\n";
}

print "P8 send-message from inside the MCP server is accepted: ",
  (!@wakes ? 'not tried'
    : join('; ', map { ($_->{wake} // '?') . ' ' . ($_->{outcome} // '?') . ended($_) } @wakes)),
  "\n";

{
  # a send that timed out may have been delivered all the same: it is looked for too
  my @sent = grep { ($_->{outcome} // '') =~ /\A(?:accepted|timed out)\z/ } @wakes;
  # the call that answers a send: its note, in its conversation, within 2 minutes of it (the
  # same note asked for again later in the log, by hand, is not taken for it)
  my @lines = map {
    my $w = $_;
    my $at = $w->{sent_at} // 0;
    my ($c) = grep {
      ($_->{note} // '') eq ($w->{wake_note} // '') && ($_->{conversation_id} // '') eq ($w->{conversation_id} // '')
        && $_->{t} >= $at && $_->{t} <= $at + 120
    } @calls;
    ($w->{wake} // '?') . ($w->{outcome} eq 'timed out' ? ' (timed out)' : '')
      . ($c ? ': a turn, note ' . $c->{note} . ' came ' . ($c->{t} - $at) . ' s after it'
        : ': no call with note ' . ($w->{wake_note} // '?') . ' in that conversation within 120 s')
  } @sent;
  print "P9 an accepted message starts a turn: ",
    (!@wakes ? 'not tried' : !@sent ? 'unknown: no message was accepted' : join('; ', @lines)),
    "\n";
}
