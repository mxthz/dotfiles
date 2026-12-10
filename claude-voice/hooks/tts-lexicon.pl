#!/usr/bin/perl
# Pronunciation fixes applied to the text koko speaks (never to what history or labels show).
# Usage: tts-lexicon.pl [USERFILE] < in > out
# Whole words only, case-sensitive: "Mr. Smith", MRI, HMR and SMR are left alone.
# Rules are backed by espeak-ng phonemes: MR is read "mister".
use strict; use warnings; use utf8;
binmode STDIN, ':utf8'; binmode STDOUT, ':utf8';
my ($user) = @ARGV;
my $B = qr/(?<![\p{L}\p{N}_])/;
my $E = qr/(?![\p{L}\p{N}_])/;

my @user;
# User file: one "WORD<TAB>replacement" per line, applied before the built-ins so it can override them; blank lines and lines starting with # are ignored.
if (defined $user && open my $fh, '<:utf8', $user) {
  while (my $l = <$fh>) {
    chomp $l; $l =~ s/\r$//;
    next if $l =~ /^\s*(#|$)/;
    my ($w, $r) = split /\t/, $l, 2;
    next unless defined $w && length $w && defined $r;
    push @user, [ qr/${B}\Q$w\E${E}/, $r ];
  }
}

my @rules = (
  @user,
  [ qr/${B}MR(?:'s|’s|s)${E}/, "M R's" ],
  [ qr/${B}MR${E}/, 'M R' ],
);

while (my $line = <STDIN>) {
  for my $rule (@rules) {
    my ($re, $rep) = @$rule;
    $line =~ s/$re/$rep/g;
  }
  print $line;
}
