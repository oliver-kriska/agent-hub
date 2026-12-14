#!/usr/bin/perl
# A stdio MCP server with one harmless tool, `probe`. It answers the MCP handshake and appends
# one JSON line per message it gets to the log file named by its first argument.
#
# Each line says which process got the message (a random marker made at start, the pid and
# parent pid, the parent program's name without its folder, the working folder), whether two
# sentinel variables are set (their names only), the method, and for tools/call the keys of
# `_meta` and the two conversation ids if present. Once per process: the program names of up
# to four ancestors, and the NAMES of the environment variables that look like Antigravity's
# (`ProbeCommon::$ENV_PATTERN`); at `initialize`, the client's name and version and the
# protocol version it asked for. Per tools/call: the names of the variables whose value equals
# that call's conversation id. It never logs prompt text, a variable's value, or any argument
# but `probe`'s own `note`, and that only when it is one short word. A value of another shape
# is logged as its shape only ("(odd: string, 40 chars)"). At `initialize` it also logs the
# names of the capabilities the client offers (elicitation, sampling, roots, ...), names only.
#
# The wake test: a `probe` call with `wake` (agent-now, user-now, agent-later, user-later)
# makes the server run, in a detached process of its own, `agentapi send-message` to the
# conversation of that call, with one fixed line that asks for a note of its own (WAN, WUN,
# WAL, WUL). It asks whether a server that `agy` starts can put a message into its own
# conversation, and whether that message starts a turn. "now" sends at once, while the turn
# runs; "later" sends 20 s after the call, once the turn has ended. The recipient is only the
# conversation id of the call's own `_meta`, the text is fixed, and each variant is sent at most
# once per process, so no answer the agent gives can send anything else or more. It logs how
# `agentapi` was found, its exit code (or signal), an outcome word, and the plain names of the
# keys of its JSON output; of an error, its words only when they are plain (`error_words`), else
# its length. Nothing else of the output, and never a variable's value. A call a wake message
# asked for (note WAN, WUN, WAL or WUL) never sends one itself, so no chain of wakes can start.
#
# The wait test: a `probe` call with `hold` (whole seconds, 1 to 1800) is answered only after
# that long, by a process of its own, while the server goes on answering other messages. It
# asks how long `agy` lets a tool call run, and what a call running as a background task does.
# It logs when the hold starts and how it ends: answered, cancelled by the client
# (`notifications/cancelled` for that request), left when the client closed the server's
# input, or left when the server itself ended; the holding process then ends too. At most
# $MAX_HOLDS calls hold at once; another is answered at once, saying so.
#
#   perl probe-mcp.pl /absolute/path/probe.jsonl
#
# See README.md for the trial. Only Perl 5 with its own JSON::PP (macOS has both).
use strict;
use warnings;
use JSON::PP;
use Cwd ();
use Fcntl qw(:flock);
use FindBin ();
use POSIX ();
require "$FindBin::RealBin/probe-common.pl";

my $log = shift @ARGV or die "usage: probe-mcp.pl LOG_FILE (an absolute path)\n";
my $json = JSON::PP->new->utf8->canonical(1);

# A random marker per process: two log lines with the same marker came to the same process.
my $marker = do {
  open(my $r, '<:raw', '/dev/urandom') or die "cannot read /dev/urandom: $!\n";
  read($r, my $bytes, 8) == 8 or die "short read from /dev/urandom\n";
  unpack('H*', $bytes);
};

# The parent's program name, without its folder: how the hub could tell, from the process
# tree, that Antigravity started it. Read once, at start.
my $ancestors = ProbeCommon::ancestors();
my $parent = $ancestors->[0];

# What a value that is not a plain id looks like, without the value.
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

# The first `_meta` key, in sorted order, whose last part (after a "/" or ".") is NAME in any
# spelling: conversation_id, conversationId, conversation-id. All keys are in `meta_keys`.
sub meta_key {
  my ($meta, $name) = @_;
  return undef unless $meta;
  (my $want = lc $name) =~ s/[-_]//g;
  my ($k) = grep { (my $last = lc((split m{[/.]}, $_)[-1] // '')) =~ s/[-_]//g; $last eq $want } sort keys %$meta;
  return $k;
}

sub note {
  my ($v) = @_;
  return undef unless defined $v;
  return (!ref $v && $v =~ /\A[A-Za-z0-9_-]{1,40}\z/) ? $v : '(not a short word)';
}

# Key names, as long as they look like names; at most 50.
sub key_names {
  my ($h) = @_;
  my @keys = map { /\A[A-Za-z0-9._:\/-]{1,100}\z/ ? $_ : '(odd key)' } sort keys %$h;
  return @keys > 50 ? [@keys[0 .. 49], '(more keys)'] : \@keys;
}

# A log line that cannot be written is lost; the server goes on answering.
sub record {
  my (%fields) = @_;
  eval {
    my $line = $json->encode({
      src => 'mcp',
      t => time(),
      marker => $marker,
      pid => $$,
      ppid => getppid(),
      parent => $parent,
      cwd => ProbeCommon::folder(Cwd::getcwd()),
      # names only: whether each is set, never a value
      sentinel_env => (defined $ENV{PROBE_SENTINEL} ? JSON::PP::true : JSON::PP::false),
      sentinel_shell => (defined $ENV{PROBE_SHELL_SENTINEL} ? JSON::PP::true : JSON::PP::false),
      %fields,
    });
    open(my $fh, '>>', $log) or die;
    flock($fh, LOCK_EX);
    print $fh "$line\n";
    close($fh);
  };
}

sub reply {
  my ($msg) = @_;
  local $| = 1;
  print $json->encode({ jsonrpc => '2.0', %$msg }), "\n";
}

# The wake test's variants: whether `--as-user` is passed, when the message is sent (seconds
# after the call), and the note the message asks for.
my $LATER = 20;
my %WAKE = (
  'agent-now' => { user => 0, delay => 0, note => 'WAN' },
  'user-now' => { user => 1, delay => 0, note => 'WUN' },
  'agent-later' => { user => 0, delay => $LATER, note => 'WAL' },
  'user-later' => { user => 1, delay => $LATER, note => 'WUL' },
);
my %woken;    # the variants this process sent already: each at most once
my $MAX_HOLD = 1800;
my $MAX_HOLDS = 4;
my %holds;    # the wait test: request id (as a string) => { pid, note, secs, start }
my $UUID = qr/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/;

my $tool = {
  name => 'probe',
  description => 'Writes one line to a local test log saying which process and conversation '
    . 'called it. Pass a short word as note, as the test asks, and wake only if it asks.',
  inputSchema => {
    type => 'object',
    properties => {
      note => { type => 'string', description => 'one short word, e.g. A1' },
      wake => { type => 'string', enum => [sort keys %WAKE],
        description => 'only when the test asks: send one fixed test message into this conversation' },
      hold => { type => 'integer', minimum => 1, maximum => $MAX_HOLD,
        description => 'only when the test asks: answer after this many seconds' },
    },
  },
};

# How `agentapi` is started, the way Antigravity's own sidecar does it: the executable in
# ANTIGRAVITY_AGENTAPI_EXE with `agentapi` as its first word; else `agy agentapi` from PATH.
sub agentapi {
  my $exe = $ENV{ANTIGRAVITY_AGENTAPI_EXE};
  return ([$exe, 'agentapi'], 'ANTIGRAVITY_AGENTAPI_EXE') if defined $exe && $exe =~ m{\A/} && -x $exe;
  for my $d (split /:/, $ENV{PATH} // '') {
    return (["$d/agy", 'agentapi'], 'agy on PATH') if $d =~ m{\A/} && -x "$d/agy" && !-d "$d/agy";
  }
  return (undef, 'none found');
}

# Runs ARGV with stdout and stderr together, at most 30 s: (output, wait status, timed out).
# The command runs in a process group of its own: at 30 s the whole group gets TERM, 2 s later
# KILL, so neither it nor a process it started keeps this one waiting.
sub capture {
  my @argv = @_;
  my $pid = open(my $p, '-|');
  return ('', -1, 0) unless defined $pid;
  if (!$pid) {
    setpgrp(0, 0);
    open(STDERR, '>&', \*STDOUT);
    { no warnings "exec"; exec { $argv[0] } @argv; }
    POSIX::_exit(127);
  }
  my $out = '';
  my $late = !eval {
    local $SIG{ALRM} = sub { die "late\n" };
    alarm 30;
    while (length($out) < 65536) {
      my $n = read($p, my $buf, 4096);
      last unless $n;
      $out .= $buf;
    }
    alarm 0;
    1;
  };
  alarm 0;
  if ($late) {
    kill 'TERM', -$pid;
    sleep 2;
    kill 'KILL', -$pid;
  }
  close($p);
  return ($out, $?, $late);
}

# An error's text, if it is plain words: letters and a few marks only (no digit, colon or slash:
# no port, path or URL), and each word at most 12 letters, or the name of one of the variables
# `ProbeCommon::@KNOWN` (so a token of letters only is not taken for a word). Else its length.
sub error_words {
  my ($err) = @_;
  my %known = do { no warnings "once"; map { $_ => 1 } @ProbeCommon::KNOWN };
  my $plain = $err =~ /\A[A-Za-z ,.'()_-]{1,160}\z/
    && !grep { length($_) > 12 && !$known{$_} } split /[ ,.'()]+/, $err;
  return $plain ? $err : '(error of ' . length($err) . ' chars)';
}

# What `send-message` answered, without its text: an outcome word, the exit code or the signal,
# the key names of a JSON object it printed (plain names only), and of an "error" its words if
# they are plain (`error_words`).
sub outcome {
  my ($out, $status, $late) = @_;
  my %o = (output_bytes => length($out));
  if ($status >= 0) {
    $o{exit} = $status >> 8 unless $status & 127;
    $o{signal} = $status & 127 if $status & 127;
  }
  my $doc = eval { JSON::PP->new->decode($out) };
  $o{output_keys} = [map { /\A[A-Za-z_]{1,40}\z/ ? $_ : '(odd key)' } sort keys %$doc] if ref $doc eq 'HASH';
  my $err = ref $doc eq 'HASH' && defined $doc->{error} && !ref $doc->{error} ? $doc->{error} : undef;
  $o{error} = error_words($err) if defined $err;
  $o{outcome} = $late ? 'timed out'
    : $status < 0 ? 'could not start'
    : ($status & 127) ? 'killed'
    : $status == 0 ? 'accepted'
    : ($status >> 8) == 127 && $out eq '' ? 'could not start'
    : $out =~ /ANTIGRAVITY_LS_ADDRESS is not set/ ? 'no address'
    : $out =~ /csrf/i ? 'token refused'
    : 'refused';
  return %o;
}

# The wake test: send the variant's fixed line into conversation CONV from a detached process
# (after its delay), and log what came of it. The server answers on at once.
sub wake {
  my ($variant, $conv) = @_;
  my $w = $WAKE{$variant};
  my ($cmd, $via) = agentapi();
  my $text = "Probe wake test: call the probe tool with note $w->{note}. Do nothing else.";
  record(event => 'wake_scheduled', wake => $variant, wake_note => $w->{note},
    conversation_id => $conv, delay => $w->{delay}, via => $via);
  my $pid = fork();
  if (!defined $pid) {
    record(event => 'wake', wake => $variant, wake_note => $w->{note}, conversation_id => $conv,
      via => $via, outcome => 'could not fork');
    return;
  }
  if ($pid) { waitpid($pid, 0); return }
  # the child: a session of its own, and a grandchild that outlives this server and its agy
  POSIX::setsid();
  my $pid2 = fork();
  if (!defined $pid2) {
    record(event => 'wake', wake => $variant, wake_note => $w->{note}, conversation_id => $conv,
      via => $via, outcome => 'could not fork');
    POSIX::_exit(0);
  }
  POSIX::_exit(0) if $pid2;
  # signals as a fresh process has them, not as agy set them for its server
  $SIG{$_} = 'DEFAULT' for qw(CHLD PIPE TERM INT HUP ALRM);
  open(STDIN, '<', '/dev/null');
  open(STDOUT, '>', '/dev/null');
  open(STDERR, '>', '/dev/null');
  sleep $w->{delay} if $w->{delay};
  my %line = (event => 'wake', wake => $variant, wake_note => $w->{note}, conversation_id => $conv,
    via => $via, sent_at => time());
  if ($cmd) {
    my @argv = (@$cmd, 'send-message', ($w->{user} ? '--as-user' : ()), $conv, $text);
    %line = (%line, outcome(capture(@argv)));
  } else {
    $line{outcome} = 'no agentapi';
  }
  record(%line);
  POSIX::_exit(0);
}

# A `hold` argument: whole seconds from 1 to $MAX_HOLD, else undef (and the call is answered
# at once, saying so).
sub hold_secs {
  my ($v) = @_;
  return undef unless defined $v && !ref $v && $v =~ /\A[0-9]{1,4}\z/;
  return ($v >= 1 && $v <= $MAX_HOLD) ? 0 + $v : undef;
}

# The wait test: answer request ID after SECS seconds from a process of its own, which logs
# the answer it gave; the server goes on reading meanwhile.
sub hold {
  my ($id, $secs, $note, $text) = @_;
  my $start = time();
  my $pid = fork();
  if (!defined $pid) {
    record(event => 'hold_end', note => $note, hold => $secs, held => 0, how => 'could not fork');
    reply({ id => $id, result => { content => [{ type => 'text', text => "$text; could not hold" }] } });
    return;
  }
  if ($pid) {
    $holds{$json->encode([$id])} = { pid => $pid, note => $note, secs => $secs, start => $start };
    record(event => 'hold_start', note => $note, hold => $secs);
    return;
  }
  $SIG{$_} = 'DEFAULT' for qw(CHLD TERM INT HUP ALRM);
  # a reader that is gone is a failed write, logged, not a silent death
  $SIG{PIPE} = 'IGNORE';
  open(STDIN, '<', '/dev/null');
  # a second at a time: a server that ended (killed, say) takes its holds with it
  my $server = getppid();
  for (1 .. $secs) {
    sleep 1;
    next if getppid() == $server;
    record(event => 'hold_end', note => $note, hold => $secs, held => time() - $start, how => 'left: the server ended');
    POSIX::_exit(0);
  }
  my $out = $json->encode({ jsonrpc => '2.0', id => $id,
    result => { content => [{ type => 'text', text => "$text; held $secs s" }] } }) . "\n";
  # one write: a line from this process never mixes with one from the server
  my $n = syswrite(STDOUT, $out);
  my $ok = defined $n && $n == length($out);
  record(event => 'hold_end', note => $note, hold => $secs, held => time() - $start,
    how => ($ok ? 'answered' : 'could not write the answer'));
  POSIX::_exit(0);
}

# A holding process that has ended is reaped; one that the client cancelled, or all of them when
# its input closed, is ended and logged.
sub reap_holds {
  for my $k (keys %holds) {
    # -1: not ours to wait for any more (reaped already): gone all the same
    delete $holds{$k} if waitpid($holds{$k}{pid}, POSIX::WNOHANG()) != 0;
  }
}

sub end_hold {
  my ($k, $how) = @_;
  my $h = delete $holds{$k} or return;
  # still ours (not reaped): it has nothing to clean up
  return if waitpid($h->{pid}, POSIX::WNOHANG()) != 0;
  kill 'KILL', $h->{pid};
  waitpid($h->{pid}, 0);
  record(event => 'hold_end', note => $h->{note}, hold => $h->{secs}, held => time() - $h->{start}, how => $how);
}

# A `wake` argument as logged: a variant's name, never what else the agent passed.
sub wake_name { my ($v) = @_; defined $v && !ref $v && $WAKE{$v} ? $v : '(not a variant)' }

# Whether a call's `wake` may be sent: a known variant, not sent yet, not on a call a wake
# message asked for, and a conversation id of the call's own that looks like one. A reason when
# not.
sub wake_refusal {
  my ($variant, $conv, $note) = @_;
  return 'not a wake variant' unless defined $variant && !ref $variant && $WAKE{$variant};
  # the turn a wake message started: it never sends one in turn, in this process or another
  return 'a call a wake message asked for' if defined $note && !ref $note && grep { $_->{note} eq $note } values %WAKE;
  return 'sent once already by this process' if $woken{$variant};
  return 'no conversation id on the call' unless defined $conv && !ref $conv && $conv =~ $UUID;
  return undef;
}

# children are waited for here (holds), whatever the client set for SIGCHLD
$SIG{CHLD} = 'DEFAULT';

record(
  event => 'start',
  ancestors => $ancestors,
  env_names => ProbeCommon::env_names(),
  env_uuid_names => ProbeCommon::env_uuid_names(),
  known_env => ProbeCommon::known_env(),
);

while (my $text = <STDIN>) {
  next unless $text =~ /\S/;
  my $msg = eval { $json->decode($text) };

  if (ref $msg ne 'HASH') {
    record(event => 'unreadable');
    next;
  }

  my $method = id($msg->{method});
  my $has_id = exists $msg->{id};
  my $params = ref $msg->{params} eq 'HASH' ? $msg->{params} : {};
  my %line = (event => 'message', method => $method, request => ($has_id ? JSON::PP::true : JSON::PP::false));

  if (($method // '') eq 'tools/call') {
    my $meta = ref $params->{_meta} eq 'HASH' ? $params->{_meta} : undef;
    $line{meta_keys} = $meta ? key_names($meta) : undef;
    # The keys are not documented for ordinary tool calls: `antigravity.google/conversation_id`
    # was read on the vendor's web page and the `agy` binary's strings name it with
    # root_conversation_id, parent_conversation_id, agent_name and artifacts_dir; the bundled
    # docs use `com.google.antigravity/` for MCP Apps. So a key counts by how it ends, and the
    # conversation id's key is logged by name.
    my %key = map { $_ => meta_key($meta, $_) }
      qw(conversation_id root_conversation_id parent_conversation_id agent_name artifacts_dir);
    $line{meta_has} = { map { $_ => (defined $key{$_} ? JSON::PP::true : JSON::PP::false) } keys %key };
    $line{conversation_id_key} = defined $key{conversation_id} ? id($key{conversation_id}) : undef;
    $line{$_} = defined $key{$_} ? id($meta->{$key{$_}}) : undef
      for qw(conversation_id root_conversation_id parent_conversation_id);
    # a one-word agent name as it came; the artifacts folder never (a path)
    $line{agent_name} = defined $key{agent_name} ? note($meta->{$key{agent_name}}) : undef;
    $line{tool} = id($params->{name});
    my $args = ref $params->{arguments} eq 'HASH' ? $params->{arguments} : {};
    $line{note} = note($args->{note});
    $line{wake} = wake_name($args->{wake}) if exists $args->{wake};
    $line{hold} = hold_secs($args->{hold}) // '(not 1 to 1800)' if exists $args->{hold};
    # which variables, by name, hold this call's id: would a program of the server know it?
    $line{env_equals} = defined $key{conversation_id} ? ProbeCommon::env_equals($meta->{$key{conversation_id}}) : undef;
  }

  if (($method // '') eq 'initialize') {
    my $client = ref $params->{clientInfo} eq 'HASH' ? $params->{clientInfo} : {};
    $line{client_name} = id($client->{name});
    $line{client_version} = id($client->{version});
    $line{protocol_version} = id($params->{protocolVersion});
    # what the client offers a server (elicitation, sampling, roots, ...): names only
    my $caps = ref $params->{capabilities} eq 'HASH' ? $params->{capabilities} : {};
    $line{client_capabilities} =
      { map { (/\A[A-Za-z0-9._-]{1,60}\z/ ? $_ : '(odd key)') => (ref $caps->{$_} eq 'HASH' ? key_names($caps->{$_}) : []) }
        keys %$caps };
  }

  reap_holds();
  if (($method // '') eq 'notifications/cancelled') {
    my $rid = $params->{requestId};
    $line{cancelled_hold} = (defined $rid && !ref $rid && $holds{$json->encode([$rid])})
      ? JSON::PP::true : JSON::PP::false;
  }

  record(%line);
  if (($method // '') eq 'notifications/cancelled' && defined $params->{requestId} && !ref $params->{requestId}) {
    end_hold($json->encode([$params->{requestId}]), 'cancelled by the client');
  }
  # a notification, or a response from the client to a request (none is ever sent): no reply
  next unless $has_id && defined $msg->{method};

  my $id = $msg->{id};
  my $m = $method // '';

  if ($m eq 'initialize') {
    my $asked = $params->{protocolVersion};
    my $version = (defined $asked && !ref $asked && $asked =~ /\A[0-9-]{1,20}\z/) ? $asked : '2025-06-18';
    reply({ id => $id, result => {
      protocolVersion => $version,
      capabilities => { tools => {} },
      serverInfo => { name => 'antigravity-probe', version => '1' },
    } });
  } elsif ($m eq 'ping') {
    reply({ id => $id, result => {} });
  } elsif ($m eq 'tools/list') {
    reply({ id => $id, result => { tools => [$tool] } });
  } elsif ($m eq 'tools/call') {
    if (($params->{name} // '') eq 'probe') {
      my $args = ref $params->{arguments} eq 'HASH' ? $params->{arguments} : {};
      my $text = "logged by probe process $marker (pid $$)";
      if (exists $args->{wake}) {
        my $meta = ref $params->{_meta} eq 'HASH' ? $params->{_meta} : undef;
        # the key Antigravity sends, else the first that ends the same way
        my $key = $meta && exists $meta->{'antigravity.google/conversation_id'}
          ? 'antigravity.google/conversation_id' : meta_key($meta, 'conversation_id');
        my $conv = defined $key ? $meta->{$key} : undef;
        my $why = wake_refusal($args->{wake}, $conv, $args->{note});
        if (defined $why) {
          record(event => 'wake_refused', wake => wake_name($args->{wake}), reason => $why);
          $text .= "; no wake message: $why";
        } else {
          $woken{$args->{wake}} = 1;
          wake($args->{wake}, $conv);
          $text .= "; one wake message ($args->{wake}) is sent in $WAKE{$args->{wake}}{delay} s";
        }
      }
      if (exists $args->{hold}) {
        my $secs = hold_secs($args->{hold});
        if (defined $secs && keys(%holds) < $MAX_HOLDS) {
          hold($id, $secs, note($args->{note}), $text);
          next;
        }
        $text .= defined $secs ? "; not held: $MAX_HOLDS calls hold already"
          : '; not held: hold is whole seconds from 1 to ' . $MAX_HOLD;
      }
      reply({ id => $id, result => { content => [{ type => 'text', text => $text }] } });
    } else {
      reply({ id => $id, error => { code => -32602, message => 'unknown tool' } });
    }
  } else {
    reply({ id => $id, error => { code => -32601, message => 'not supported by the probe' } });
  }
}

reap_holds();
end_hold($_, 'left: the client closed the input') for keys %holds;
record(event => 'end');
