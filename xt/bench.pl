#!/usr/bin/env perl
# Compares Steriol with Sereal on a few data sets, when Sereal can be
# loaded (for example via -I); skips cleanly otherwise.
#
#   perl -Ilib xt/bench.pl [seconds]
#   perl -Ilib -I/path/to/Sereal/blib/lib -I/path/to/Sereal/blib/arch xt/bench.pl
#
# Steriol's backend is reported: the pure-Perl reference implementation
# is not meant to compete with Sereal's XS; the XS backend is.
use v5.36;
use Benchmark qw(cmpthese timethese);
use Steriol::Encoder;
use Steriol::Decoder;

my $seconds = shift // 1;
my $have_sereal = eval { require Sereal::Encoder; require Sereal::Decoder; 1 };
unless ($have_sereal) {
    say 'Sereal::Encoder and Sereal::Decoder are not available: benchmark skipped.';
    exit 0;
}

my %data = (
    small  => { id => 42, name => 'Steriol', tags => [qw(a b c)], ok => !!1, ratio => 0.25 },
    ints   => [ map { $_ * 7919 } -500 .. 500 ],
    strs   => [ map { "string number $_" } 1 .. 500 ],
    nested => [ map { { id => $_, kids => [ map { { v => $_ } } 1 .. 5 ] } } 1 .. 100 ],
);

my $se = Sereal::Encoder->new({ canonical => 1 });
my $sd = Sereal::Decoder->new;
my $te = Steriol::Encoder->new({ canonical => 1 });
my $td = Steriol::Decoder->new;
say 'Steriol backend: ', Steriol::Encoder->backend, ', ', Steriol::Decoder->backend;
say 'Sereal ', Sereal::Encoder->VERSION;

for my $name (sort keys %data) {
    my $d = $data{$name};
    my ($sdoc, $tdoc) = ($se->encode($d), $te->encode($d));
    printf "\n%s: Sereal %d bytes, Steriol %d bytes\n", $name, length $sdoc, length $tdoc;
    cmpthese(timethese(-$seconds, {
        sereal_encode  => sub { $se->encode($d) },
        steriol_encode => sub { $te->encode($d) },
    }, 'none'));
    cmpthese(timethese(-$seconds, {
        sereal_decode  => sub { $sd->decode($sdoc) },
        steriol_decode => sub { $td->decode($tdoc) },
    }, 'none'));
}
