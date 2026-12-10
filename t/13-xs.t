use v5.36;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/lib";
use Scalar::Util qw(weaken);
no warnings qw(experimental::builtin);
use Steriol::Encoder;
use Steriol::Decoder;
use Steriol::Encoder::PP;
use Steriol::Decoder::PP;
use Steriol::Bytes;
use Steriol::Sint;
use Steriol::Test qw(read_hex_file);

# The XS backend against the reference code: the same documents from the
# same data, the same data from the same documents, the same errors. And
# the C code does the common cases itself, without handing them off.

plan skip_all => 'the XS backend is not in use' unless Steriol::Encoder->backend eq 'Steriol::Encoder::XS';

my $seed = $ENV{STERIOL_FUZZ_SEED} // 20261210;
srand($seed);
note("seed $seed");

my @ints = (0, 1, 15, 16, 127, 128, 255, 256, 65535, 2**31, 2**32, 2**53, 9223372036854775807,
    18446744073709551615, -1, -16, -17, -128, -2**31, -2**53, -9223372036854775807 - 1);
my @floats = (0.5, -0.5, 1.25, 3.141592653589793, 1e300, -1e-300, 2**60 + 0.0, 9**9**9, -9**9**9, 0.1);
# the floats the C code reads itself on the rud1 page: 64-bit numerators and denominators
my @rud1_floats = (0.5, -0.5, 1.25, 3.141592653589793, -9**9**9, 0.1, 2**60 + 0.0);
my @strings = ('', 'a', 'abc', 'abcd', 'hello world', "caf\xe9", "caf\x{e9}x", "\x{263a}\x{1F600}",
    'x' x 40, "\x00\xff" x 20, 'shared string', "text \x{3b1}\x{3b2}\x{3b3}", 'aaaa');
utf8::upgrade(my $up = 'upgraded ascii');
push @strings, $up;

package Fz {
    sub FREEZE ($self, $s) { ($self->{x}, $s) }
    sub THAW ($class, $s, $x, @) { bless { x => $x }, $class }
}

sub rnd_scalar ($floats = \@floats) {
    my $k = int rand 6;
    return $ints[ rand @ints ]                         if $k == 0;
    return $floats->[ rand @$floats ]                   if $k == 1;
    return $strings[ rand @strings ]                   if $k == 2;
    return (undef, !!1, !!0)[ rand 3 ]                 if $k == 3;
    return int(rand 2**40) - 2**39                     if $k == 4;
    return '' . int rand 1000;
}

my @keys = ('a', 'bb', 'key', 'long key', "k\x{e9}y", "\x{263a}key", 'name', 'value', "\xe9t\xe9", 'id');

sub rnd_perl ($depth, $pool) {
    my $k = $depth > 4 ? 0 : int rand 9;
    return rnd_scalar() if $k <= 2;
    if ($k == 3) { return [ map { rnd_perl($depth + 1, $pool) } 1 .. int rand 5 ] }
    if ($k == 4) { return { map { ($keys[ rand @keys ] => rnd_perl($depth + 1, $pool)) } 1 .. int rand 6 } }
    if ($k == 5) {
        my $v = rnd_perl($depth + 1, $pool);
        push @$pool, \$v;
        return \$v;
    }
    if ($k == 6 && @$pool) { return $pool->[ rand @$pool ] }    # shared
    if ($k == 7) {
        my $o = bless { x => rnd_perl($depth + 1, $pool) }, (qw(Foo Bar Foo::Baz Fz))[ rand 4 ];
        push @$pool, $o;
        return $o;
    }
    my $a = [ map { rnd_perl($depth + 1, $pool) } 1 .. 1 + int rand 3 ];
    weaken($a->[0]) if ref $a->[0] && rand() < 0.2;    # weak: held elsewhere, or not
    push @$pool, $a;
    return $a;
}

sub rnd_rud1 ($depth) {
    my $k = $depth > 4 ? int rand 3 : int rand 7;
    return rnd_scalar(\@rud1_floats) if $k == 0;
    return Steriol::Bytes->new("\x00\x01" x int rand 3)   if $k == 1;
    return Steriol::Sint->new(int(rand 2**33) - 2**32)    if $k == 2;
    return [ map { rnd_rud1($depth + 1) } 1 .. int rand 5 ] if $k == 3;
    return { map { ($keys[ rand @keys ] => rnd_rud1($depth + 1)) } 1 .. int rand 6 } if $k == 4;
    return 2**60 + 0.0 if $k == 5;
    return [ rnd_rud1($depth + 1), 1.5, -0.125 ];
}

# An error without the line it was raised at.
sub nl ($e) { $e =~ s/ at \S+ line \d+\.\n\z//r }

# A canonical view of decoded data: the reference encoder with sorted keys.
my $canon_perl = Steriol::Encoder::PP->new({ sort_keys => 1 });
my $canon_rud1 = Steriol::Encoder::PP->new({ sort_keys => 1, plugin => 'rud1' });
sub canon ($page, $v) { unpack 'H*', ($page ? $canon_rud1 : $canon_perl)->encode($v) }

my @perl_opts = ({}, { canonical => 1 }, { sort_keys => 1 }, { sort_keys => 3 }, { dedupe_strings => 1 },
    { canonical_refs => 1 }, { no_shared_hashkeys => 1 }, { no_bless_objects => 1 },
    { dedupe_strings => 1, sort_keys => 2, canonical_refs => 1 }, { aliased_dedupe_strings => 1 },
    { freeze_callbacks => 1 });
my @rud1_opts = ({ plugin => 'rud1' }, { plugin => 'rud1', dedupe_strings => 1 }, { plugin => 'rud1', chunk_size => 4 });

my ($enc_bad, $dec_bad, $n) = (0, 0, 0);
my %pp_dec = (plain => Steriol::Decoder::PP->new, ordered => Steriol::Decoder::PP->new({ ordered_hashes => 1 }));
my %xs_dec = (plain => Steriol::Decoder->new,     ordered => Steriol::Decoder->new({ ordered_hashes => 1 }));

Steriol::XS::reset_stats();
for my $i (1 .. 600) {
    my $rud1 = $i % 3 == 0;
    my $data;
    my @pool;
    if ($rud1) { $data = rnd_rud1(0) }
    else {
        $data = rnd_perl(0, \@pool);
        if ($i % 7 == 0 && ref $data eq 'ARRAY') { push @$data, $data; weaken($data->[-1]) }    # a weak cycle
    }
    for my $o ($rud1 ? @rud1_opts : @perl_opts) {
        my $pp = eval { Steriol::Encoder::PP->new($o)->encode($data) };
        my $pe = nl($@);
        my $xs = eval { Steriol::Encoder->new($o)->encode($data) };
        my $xe = nl($@);
        $n++;
        if (($pp // '') ne ($xs // '') || $pe ne $xe) {
            $enc_bad++;
            diag('encode differs: ' . explain($o) . ' ' . unpack('H*', $pp // '') . " $pe vs " . unpack('H*', $xs // '') . " $xe")
                if $enc_bad <= 5;
            next;
        }
        next unless defined $pp;
        for my $d (qw(plain ordered)) {
            my $pv; eval { $pv = $pp_dec{$d}->decode($pp); 1 } or do { diag("PP decode: $@ " . explain($o) . unpack('H*', $pp)); $dec_bad++; next };
            my $xv = $xs_dec{$d}->decode($pp);
            if (canon($rud1, $pv) ne canon($rud1, $xv)) {
                $dec_bad++;
                diag("decode differs ($d): " . unpack('H*', $pp)) if $dec_bad <= 5;
            }
        }
    }
}
is($enc_bad, 0, "the same documents ($n encodings)");
is($dec_bad, 0, 'the same data');
my ($eh, $ee, $dh, $de) = Steriol::XS::stats();
is($eh, 0, 'the encoder handed nothing off');
is($dh, 0, 'the decoder handed nothing off');
note("errors: encoder $ee, decoder $de");

# Every golden document decodes alike; the C code hands off only what it
# does not do itself.
for my $f (sort glob "$FindBin::Bin/data/*.hex") {
    my $doc = read_hex_file($f)->{doc};
    my $page = ord(substr($doc, 5, 1)) == 4;
    my $pv = eval { $pp_dec{plain}->decode($doc) };
    my $pe = $@;
    my $xv = eval { $xs_dec{plain}->decode($doc) };
    my $xe = $@;
    is(nl($xe), nl($pe), "$f: the same error") if $pe || $xe;
    is(canon($page, $xv), canon($page, $pv), "$f: the same data") unless $pe;
}

# Mutated documents: the same data or the same error.
my @seeds = map { read_hex_file($_)->{doc} } sort glob "$FindBin::Bin/data/*.hex";
my $bad = 0;
for (1 .. 3000) {
    my $doc = $seeds[ rand @seeds ];
    for (1 .. 1 + int rand 3) {
        my $at = 7 + int rand(length($doc) - 7 || 1);
        my $how = int rand 4;
        if    ($how == 0) { substr($doc, $at, 1) = chr(int rand 256) if $at < length $doc }
        elsif ($how == 1) { substr($doc, $at, 0) = chr(int rand 256) }
        elsif ($how == 2) { substr($doc, $at, 1) = '' if $at < length $doc }
        else              { substr($doc, $at) = '' }
    }
    my $page = ord(substr($doc, 5, 1)) == 4;
    local $SIG{__WARN__} = sub { $bad++; diag("warning: @_") };
    my $pv = eval { $pp_dec{plain}->decode($doc) };
    my $pe = $@;
    my $xv = eval { $xs_dec{plain}->decode($doc) };
    my $xe = $@;
    my $same = $pe || $xe ? nl($pe) eq nl($xe) : canon($page, $pv) eq canon($page, $xv);
    unless ($same) {
        $bad++;
        diag('differs: ' . unpack('H*', $doc) . ": $pe vs $xe") if $bad <= 5;
    }
}
is($bad, 0, 'mutated documents: the same data or the same error');

# Strings long enough for the worker threads, with and without them.
{
    my $long = "\x{263a}abc" x 400_000;
    my $bytes = "\xff\x00" x 1_000_000;
    for my $t (0, 4) {
        my $enc = Steriol::Encoder->new({ threads => $t });
        my $doc = $enc->encode([ $long, $bytes ]);
        is($doc, Steriol::Encoder::PP->new->encode([ $long, $bytes ]), "long strings, threads $t: encoded alike");
        my $back = Steriol::Decoder->new({ threads => $t })->decode($doc);
        ok($back->[0] eq $long && $back->[1] eq $bytes, "long strings, threads $t: decoded");
        my $broken = $doc;
        substr($broken, 7 + 1 + 4 + 600_000, 1) = "\xff";    # inside the text
        my $pe = eval { Steriol::Decoder::PP->new->decode($broken); '' } // $@;
        my $xe = eval { Steriol::Decoder->new({ threads => $t })->decode($broken); '' } // $@;
        like($xe, qr/invalid UTF-8/, "long strings, threads $t: invalid UTF-8 found");
        is(nl($xe), nl($pe), "long strings, threads $t: the same error");
    }
}

# Deep nesting, to the default max_recursion_depth: the C stack holds it.
{
    my $h = {};
    my $p = $h;
    for (2 .. 10000) { $p->{a} = {}; $p = $p->{a} }
    my $doc = Steriol::Encoder->new->encode($h);
    is($doc, Steriol::Encoder::PP->new->encode($h), 'nesting 10000 deep: encoded alike');
    my $back = Steriol::Decoder->new({ max_recursion_depth => 20000 })->decode($doc);
    my $n = 0;
    while (ref $back) { $back = $back->{a}; $n++ }
    is($n, 10000, 'nesting 10000 deep: decoded');
    $p->{a} = {};
    eval { Steriol::Encoder->new->encode($h) };
    like($@, qr/\ASteriol: nesting deeper than max_recursion_depth \(10000\)/, 'nesting 10001 deep: refused');
}

done_testing;
