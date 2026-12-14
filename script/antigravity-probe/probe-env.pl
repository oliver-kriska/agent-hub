#!/usr/bin/perl
# The terminal probe: the agent runs it from its own terminal tool, as a program the agent's
# shell starts (later, the `hub` client is such a program). It appends one JSON line to the
# log and prints one line saying it did.
#
# Its question: can a program started by the agent's shell learn which conversation it runs
# for, and is an `agy` (or the App's) ancestor recognisable by its program name?
#
# It logs the program names of up to four ancestors (no folder, no argument), its working
# folder, the note word, the NAMES of the environment variables that look like Antigravity's
# (`ProbeCommon::$ENV_PATTERN`), and which of those hold a value shaped like a UUID. Given a
# conversation id as the second argument, it logs the names of the variables whose value
# equals it. Never a variable's value, never anything else.
#
# It writes only to `probe.jsonl` beside itself, and only if that file exists (the runner makes
# it): the permission rule that lets the agent run it matches a command prefix, so any further
# argument is the agent's to choose, and none of them may name a file to write.
#
#   perl probe-env.pl NOTE [CONVERSATION_ID]
use strict;
use warnings;
use JSON::PP;
use Cwd ();
use Fcntl qw(:flock);
use FindBin ();
require "$FindBin::RealBin/probe-common.pl";

# refused: exit 2, nothing written
sub refuse { print STDERR "probe-env: $_[0]\n"; exit 2 }

my ($note, $id) = @ARGV;
refuse('usage: probe-env.pl NOTE [CONVERSATION_ID]') unless defined $note && @ARGV <= 2;
my $log = "$FindBin::RealBin/probe.jsonl";
refuse("$log does not exist: the runner makes it") unless -f $log && !-l $log;

$note = $note =~ /\A[A-Za-z0-9_-]{1,40}\z/ ? $note : '(not a short word)';
my $cwd = Cwd::getcwd();
$cwd = ProbeCommon::folder($cwd);

my $line = JSON::PP->new->utf8->canonical(1)->encode({
  src => 'env',
  t => time(),
  pid => $$,
  ppid => getppid(),
  ancestors => ProbeCommon::ancestors(),
  cwd => $cwd,
  note => $note,
  env_names => ProbeCommon::env_names(),
  env_uuid_names => ProbeCommon::env_uuid_names(),
  # set or not; `agentapi` would find its server through LS_ADDRESS, CSRF_TOKEN, AGENTAPI_EXE
  known_env => ProbeCommon::known_env(),
  # null: no id given (or not shaped like one); [] given, and no variable holds it
  env_equals => ProbeCommon::env_equals($id),
});

open(my $fh, '>>', $log) or die "cannot write $log: $!\n";
flock($fh, LOCK_EX);
print $fh "$line\n";
close($fh);
print "probe-env: logged note $note\n";
