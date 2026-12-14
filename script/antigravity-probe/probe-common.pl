#!/usr/bin/perl
# What the probe's three loggers share: the process tree as program names, and the
# environment as variable names. Never a value: a variable is named, and at most said to hold
# the given conversation id or a value shaped like a UUID.
#
# Loaded by probe-mcp.pl, probe-hook.pl and probe-env.pl from their own folder.
use strict;
use warnings;
use JSON::PP ();

package ProbeCommon;

# Variable names that could tell a program which Antigravity conversation, project or
# workspace it runs for. Matched against the name only.
our $ENV_PATTERN = qr/ANTIGRAVITY|AGY|GEMINI|CONVERSATION|CASCADE|SESSION|WORKSPACE|PROJECT/i;

my $NAME = qr/\A[A-Za-z0-9_]{1,80}\z/;
my $UUID = qr/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/;

# A program name as `ps` gives it, without its folder; undef when it looks like anything else.
sub program_name {
  my ($comm) = @_;
  return undef unless defined $comm;
  $comm =~ s{.*/}{};
  # a name, not a process title that carries arguments (` -x`, ` --flag`)
  return ($comm =~ /\A[A-Za-z0-9 ._+()-]{1,80}\z/ && $comm !~ /\s-/) ? $comm : undef;
}

# The program names of up to four ancestors, parent first: names only, no folder, no argument.
sub ancestors {
  my @names;
  my $pid = getppid();
  for (1 .. 4) {
    last unless $pid && $pid =~ /\A[0-9]+\z/ && $pid > 1;
    my $out = `/bin/ps -o ppid= -o comm= -p $pid 2>/dev/null` // '';
    chomp $out;
    my ($ppid, $comm) = $out =~ /\A\s*([0-9]+)\s+(.*)\z/ or last;
    push @names, program_name($comm) // '(odd name)';
    $pid = $ppid;
  }
  return \@names;
}

# A folder as it is if it has only plain characters; its shape if not (a name like `$(…)`).
sub folder {
  my ($f) = @_;
  return undef unless defined $f;
  return $f =~ m{\A[A-Za-z0-9 ._/+@,-]{1,1000}\z} ? $f : '(odd folder: ' . length($f) . ' chars)';
}

sub safe_name { $_[0] =~ $NAME ? $_[0] : '(odd name)' }

# The variables the `agy` binary's strings name: for each, whether it is set (never its value).
our @KNOWN = qw(ANTIGRAVITY_CONVERSATION_ID ANTIGRAVITY_PROJECT_ID ANTIGRAVITY_AGENTAPI_EXE
  ANTIGRAVITY_LS_ADDRESS ANTIGRAVITY_CSRF_TOKEN);

sub known_env {
  return { map { $_ => (defined $ENV{$_} ? JSON::PP::true : JSON::PP::false) } @KNOWN };
}

# The names of the variables that match the pattern, sorted; at most 50.
sub env_names {
  my @names = map { safe_name($_) } sort grep { $_ =~ $ENV_PATTERN } keys %ENV;
  return @names > 50 ? [@names[0 .. 49], '(more names)'] : \@names;
}

# Of those, the names whose value is shaped like a UUID (the shape of a conversation id).
sub env_uuid_names {
  return [map { safe_name($_) } sort grep { $_ =~ $ENV_PATTERN && ($ENV{$_} // '') =~ $UUID } keys %ENV];
}

# The names of all variables whose value equals `id` exactly; undef when there is no usable id.
sub env_equals {
  my ($id) = @_;
  return undef unless defined $id && !ref $id && $id =~ /\A[A-Za-z0-9._:\/-]{8,100}\z/;
  return [map { safe_name($_) } sort grep { ($ENV{$_} // '') eq $id } keys %ENV];
}

1;
