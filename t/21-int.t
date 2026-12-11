use v5.36;
use Test::More;
use Steriol qw(encode_steriol decode_steriol encode_sereal);
use Steriol::Encoder;
use Steriol::Decoder;
use Steriol::Registry qw(varint);
use Steriol::Packed;
use Steriol::Int;
use Math::BigInt;

# Integers of up to 64 bits on a perl whose integers have 32: they decode
# as Steriol::Int values and encode back to the same bytes. On a 64-bit
# perl the same documents give native integers, and a Steriol::Int made
# there encodes the same way.
my $int32 = Steriol::Registry::INT32;
diag($int32 ? 'this perl has 32-bit integers' : 'this perl has 64-bit integers');

ok(Steriol::Int->new(5)->isa('Math::BigInt'), 'a Steriol::Int is a Math::BigInt');

# --- Steriol::Int::_of: what a decoder makes of an integer ------------------------
{
    my $of = sub ($s) { Steriol::Int::_of(Math::BigInt->new($s)) };
    for my $s ('0', '-1', '4294967295', '-2147483648') {
        my $v = $of->($s);
        ok(!ref $v && $v == $s, "$s is native everywhere");
    }
    for my $s ('4294967296', '-2147483649', '18446744073709551615', '-9223372036854775808') {
        my $v = $of->($s);
        if ($int32) { isa_ok($v, 'Steriol::Int', $s); is("$v", $s, "$s exact") }
        else        { ok(!ref $v && "$v" eq $s, "$s is native") }
    }
    for my $s ('18446744073709551616', '-9223372036854775809') {
        my $v = $of->($s);
        is(ref $v, 'Math::BigInt', "$s: beyond 64 bits a Math::BigInt");
    }
}

# --- the same bytes as a 64-bit perl writes -------------------------------------
my %item = (    # the integer item, as a 64-bit perl writes it
    '4294967296'           => '20' . unpack('H*', varint(Math::BigInt->new('4294967296'))),
    '-2147483649'          => '3c' . unpack('H*', varint(Math::BigInt->new('2147483649'))),
    '9223372036854775807'  => '20ffffffffffffffff7f',
    '-9223372036854775808' => '3c80808080808080808001',
    '18446744073709551615' => '20ffffffffffffffffff01',
);
my %head = (steriol => unpack('H*', substr(encode_steriol(0), 0, -1)),
            sereal  => unpack('H*', substr(encode_sereal(0), 0, -1)));
my %enc = (steriol => Steriol::Encoder->new, sereal => Steriol::Encoder->new({ format => 'sereal' }));
my $dec = Steriol::Decoder->new;

for my $s (sort keys %item) {
    for my $f (sort keys %enc) {
        my $doc = pack('H*', $head{$f} . $item{$s});
        is(unpack('H*', $enc{$f}->encode(Steriol::Int->new($s))), unpack('H*', $doc), "$f: Steriol::Int $s");
        my $v = $dec->decode($doc);
        if ($int32) { isa_ok($v, 'Steriol::Int', "$f: $s decodes as") }
        else        { ok(!ref $v, "$f: $s decodes as a native integer") }
        is("$v", $s, "$f: $s decodes exactly");
        is(unpack('H*', $enc{$f}->encode($v)), unpack('H*', $doc), "$f: $s encodes back to the same bytes");
        my $deep = $dec->decode($enc{$f}->encode([ $v, { k => $v } ]));
        is("$deep->[0] $deep->[1]{k}", "$s $s", "$f: $s in an array and a hash");
    }
}

# --- Sereal: a Math::BigInt of one's own stays an object -----------------------
{
    my $doc = encode_sereal(Math::BigInt->new('4294967296'));
    like($doc, qr/Math::BigInt/, 'sereal: a Math::BigInt is an object');
    my $big = Steriol::Int->new('18446744073709551616');
    eval { encode_sereal([$big]) };
    like($@, qr/\ASteriol: the Steriol::Int 18446744073709551616 does not fit 64 bits, Sereal's limit/,
        'sereal: a Steriol::Int beyond 64 bits is an error');
    is(unpack('H*', substr(encode_steriol($big), length(encode_steriol(0)) - 1)), '2080808080808080808002',
        'steriol: a Steriol::Int beyond 64 bits is the plain integer');
}

# --- the rud1 page and Steriol::Packed ------------------------------------------
{
    my $r1 = Steriol::Encoder->new({ plugin => 'rud1' });
    my $doc = $r1->encode([ 0.1, Steriol::Int->new('6000000000') ]);
    my $v = $dec->decode($doc);
    is($v->[0], 0.1, 'rud1: f64 0.1, a numerator beyond 32 bits');
    is("$v->[1]", '6000000000', 'rud1: an integer beyond 32 bits');
    is(unpack('H*', $r1->encode($v)), unpack('H*', $doc), 'rud1: the same bytes again');

    my $p = Steriol::Packed->new('u64', 1, Steriol::Int->new('6000000000'));
    is(unpack('H*', $p->bytes), '0100000000000000' . '00bc a0 65 01 00 00 00' =~ s/ //gr, 'u64 bytes');
    my @l = $p->list;
    is("@l", '1 6000000000', 'u64 elements');
    if ($int32) { isa_ok($l[1], 'Steriol::Int', 'a u64 element beyond 32 bits') }
    else        { ok(!ref $l[1], 'a u64 element is native') }
    my $q = Steriol::Packed->from_bytes('i64', "\xff" x 8 . "\x00\x00\x00\x00\x00\x00\x00\x80");
    is(join(' ', $q->list), '-1 -9223372036854775808', 'i64 elements from bytes');
}

done_testing;
