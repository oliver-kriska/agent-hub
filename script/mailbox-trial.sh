# shellcheck shell=sh
# Shared by the archive trials. mail_exec runs its arguments in the trial's clean
# environment; plain runs the client outside any agent running the trial.
mail_hub() { mail_exec "${mail_root:?}/bin/hub" "$@"; }

# Check the row, not just a word somewhere in the JSON (other calls can be open).
listed() {
  printf '%s' "$1" | /usr/bin/perl -MJSON::PP -0777 -e '
    my ($id, $text) = @ARGV;
    my $rows = decode_json(<STDIN>)->{asked};
    exit !grep { $_->{call_id} eq $id && $_->{from} eq "t-a" && $_->{request} eq $text } @$rows;
  ' "$2" "$3"
}

# On the trial's existing t-a -> t-b request, before inbox takes it.
ordinary_mail() {
  if reply=$(mail_hub --as t-b asked --json 2>&1) && listed "$reply" "$1" "$2"; then
    ok asked "t-b's asked lists call $1 from t-a"
  else
    fail asked "t-b, call $1: $(first "$reply")"
  fi
  if reply=$(mail_hub --as t-a agents --json 2>&1) && printf '%s' "$reply" | /usr/bin/perl -MJSON::PP -0777 -e '
    exit !grep { $_->{name} eq "t-b" && $_->{waiting} > 0 &&
      $_->{waiting_since} =~ /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z$/ } @{decode_json(<>)->{endpoints}};
  '; then
    ok waiting "agents --json: mail waiting for t-b, with waiting_since"
  else
    fail waiting "no waiting_since for t-b: $(first "$reply")"
  fi
  if reply=$(mail_hub --as t-b progress "$1" started 2>&1) &&
    reply=$(mail_hub --as t-b progress "$1" checked 2>&1) &&
    reply=$(mail_hub --as t-a status "$1" 2>&1) && printf '%s' "$reply" | /usr/bin/perl -MJSON::PP -0777 -e '
      my $s = decode_json(<STDIN>);
      my $history = $s->{progress_history};
      exit !($s->{call_id} eq $ARGV[0] && @$history == 2 &&
        $history->[0]->{text} eq "checked" && $history->[1]->{text} eq "started");
    ' "$1"; then
    ok progress "status $1: both progress lines in progress_history, newest first"
  else
    fail progress "call $1: $(first "$reply")"
  fi
}

# Check for an actual person (or no registration at all), not merely a secret file.
person_row() {
  directory=$(mail_hub --as t-a agents --json --all 2>&1) &&
    printf '%s' "$directory" | /usr/bin/perl -MJSON::PP -0777 -e '
      my $rows = decode_json(<STDIN>)->{endpoints};
      exit 1 unless ref($rows) eq "ARRAY";
      my @rows = grep { $_->{name} eq $ARGV[0] } @$rows;
      exit !($ARGV[1] eq "absent" ? !@rows : @rows == 1 && JSON::PP::is_bool($rows[0]->{person}) && $rows[0]->{person});
    ' "$1" "$2"
}

person_mail() {
  secret=${data:?}/hub/names/t-reader
  if reply=$(plain person add t-reader --dry-run 2>&1) && [ ! -e "$secret" ] && [ ! -L "$secret" ] &&
    person_row t-reader absent; then
    ok person.dry "person add t-reader --dry-run: no secret and no registration"
  else
    fail person.dry "expected no secret or registration: $(first "$reply")"
  fi
  if reply=$(plain person add t-reader 2>&1) && [ -s "$secret" ] && person_row t-reader present; then
    ok person.add "t-reader registered as a person, secret in the trial's names folder"
  else
    fail person.add "expected a person and a secret: $(first "$reply")"
    return
  fi

  for spelling in t-reader T-Reader; do
    case $spelling in t-reader) row=person.dup ;; *) row=person.case ;; esac
    rc=0
    reply=$(plain person add "$spelling" 2>&1) || rc=$?
    if [ "$rc" = 1 ] && printf '%s' "$reply" | grep -qF 'already registered'; then
      ok "$row" "person add $spelling refused: already registered"
    else
      fail "$row" "person add $spelling exit $rc: $(first "$reply")"
    fi
  done

  # A real parent visible to ps, like cli_auto_name_test.exs. Use the same
  # client, name and secret as the successful plain attach below.
  rc=0
  reply=$(ln -s /usr/bin/perl "$data/claude" && mail_exec "$data/claude" -e 'exit(system(@ARGV) >> 8)' \
    "$mail_root/bin/hub" --as t-reader asked --json 2>&1) || rc=$?
  if [ "$rc" = 1 ] && printf '%s' "$reply" | grep -qF 'outside an agent session'; then
    ok person.guard "attach as t-reader under the claude stand-in refused"
  else
    fail person.guard "attach under claude exit $rc: $(first "$reply")"
  fi

  if reply=$(printf 'Which day?\nFull question\n' | mail_hub --as t-a ask t-reader - 2>&1) &&
    id=$(printf '%s\n' "$reply" | sed -n 's/^call \([0-9][0-9]*\) sent to t-reader\..*/\1/p') && [ -n "$id" ]; then
    ok person.ask "t-a sent call $id to t-reader"
  else
    fail person.ask "t-a to t-reader: $(first "$reply")"
    return
  fi
  if reply=$(plain --as t-reader asked --json 2>&1) && listed "$reply" "$id" 'Which day?'; then
    ok person.list "t-reader's asked lists call $id and its first line"
  else
    fail person.list "asked, call $id: $(first "$reply")"
  fi
  if reply=$(plain --as t-reader status "$id" 2>&1) && printf '%s' "$reply" | /usr/bin/perl -MJSON::PP -0777 -e '
    my $s = decode_json(<STDIN>);
    exit !($s->{call_id} eq $ARGV[0] && $s->{status} eq "pending" && $s->{request} =~ /^Which day\?\nFull question$/);
  ' "$id"; then
    ok person.read "status $id: the whole request, still pending"
  else
    fail person.read "status $id: $(first "$reply")"
  fi
  if reply=$(printf 'Tuesday for call %s\n' "$id" | plain --as t-reader answer "$id" - 2>&1) &&
    reply=$(mail_hub --as t-a inbox 2>&1) && printf '%s' "$reply" | grep -qE "\"answer\": *\"Tuesday for call $id"; then
    ok person.ans "t-reader answered $id; t-a got the answer in inbox"
  else
    fail person.ans "answer $id: $(first "$reply")"
  fi
}

before_person() {
  if printf '%s\n' "$1" | awk -F. '{exit !($1+0 > 0 || $2+0 > 1 || ($2+0 == 1 && $3+0 >= 20))}'; then
    if reply=$(plain person add t-before 2>&1) && person_row t-before present; then
      person_before=yes
    else
      person_before=no
      fail person.kept "person add t-before on $1: $(first "$reply")"
    fi
  else
    person_before=skip
  fi
}

after_person() {
  case $person_before in
    skip) skip person.kept "skipped ($1 predates person add, introduced in 0.1.20)" ;;
    yes)
      if person_row t-before present; then
        ok person.kept "t-before registered as a person on $1, still a person after handover"
      else
        fail person.kept "t-before not a person after handover from $1: $(first "$directory")"
      fi ;;
  esac
}
