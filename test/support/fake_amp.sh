#!/usr/bin/perl
# Test-only Amp command double: the test config's `amp_bin`, so a hub test that runs an Amp
# thread endpoint without its own fake never reaches a real `amp`. It accepts only what
# Hub.Adapter.AmpThread runs, `threads continue SID --execute --stream-json` (the prompt on
# stdin, read and dropped), and prints ../fixtures/amp/done.jsonl with every `session_id` set
# to SID. Anything else exits 2. See ../fixtures/amp/README.md.
use strict;
use warnings;
use JSON::PP qw(encode_json decode_json);
use FindBin qw($RealBin);

if (@ARGV != 5 || $ARGV[0] ne 'threads' || $ARGV[1] ne 'continue' ||
    $ARGV[3] ne '--execute' || $ARGV[4] ne '--stream-json') {
    print STDERR "Unsupported fake Amp invocation\n";
    exit 2;
}
my $sid = $ARGV[2];
{ local $/; <STDIN> }

# Re-encode the fixture, stamping even nested session IDs without interpolating input.
sub stamp {
    my ($value) = @_;
    if (ref($value) eq 'HASH') {
        for my $key (keys %$value) {
            if ($key eq 'session_id') { $value->{$key} = $sid }
            else { stamp($value->{$key}) }
        }
    } elsif (ref($value) eq 'ARRAY') {
        stamp($_) for @$value;
    }
}
open my $events, '<', "$RealBin/../fixtures/amp/done.jsonl" or die "$!";
while (<$events>) {
    my $event = decode_json($_);
    stamp($event);
    print encode_json($event), "\n";
}
close $events;
exit 0;
