use v5.36;
use Test::More;
use Steriol::Encoder::PP;
use Steriol::Decoder::PP;
use Steriol::Compress ();

# Document compression (Snappy, zlib, Zstandard), in Steriol's documents
# and in Sereal's, on every backend. A method whose library (XS) or module
# (pure Perl) is missing must be an error that names it; its tests are
# skipped with a note.

my @enc = ([ PP => 'Steriol::Encoder::PP' ]);
my @dec = ([ PP => 'Steriol::Decoder::PP' ]);
if (!$ENV{STERIOL_PP} && eval { require Steriol::Encoder::XS; require Steriol::Decoder::XS; 1 }) {
    push @enc, [ XS => 'Steriol::Encoder::XS' ];
    push @dec, [ XS => 'Steriol::Decoder::XS' ];
}
my %OPT  = (snappy => 1, zlib => 2, zstd => 3);     # Sereal's compress option
my %TYPE = (snappy => 2, zlib => 3, zstd => 4);     # the document type
my %NAME = (snappy => 'Snappy', zlib => 'zlib', zstd => 'Zstandard');
my %have;
for my $m (sort keys %TYPE) {
    my $why = Steriol::Compress::unavailable($TYPE{$m});
    $have{$m} = !$why;
    note($why ? "$m: skipped: $why" : "$m: available");
}

sub hex2 ($h) { pack 'H*', $h }

# a varint of a compression framing: (value, its length in bytes)
sub frame_varint ($s, $at) {
    my ($v, $sh, $p) = (0, 0, $at);
    while (1) {
        my $b = ord substr($s, $p++, 1);
        $v |= ($b & 0x7f) << $sh;
        $sh += 7;
        last unless $b & 0x80;
    }
    return ($v, $p - $at);
}

my $data = { map { ("key$_" => "value number $_ " x 3) } 1 .. 200 };
my @rows = (['abc' x 40, { k => 'v' x 30 }], [ (1 .. 500) ], "x" x 5000);

# --- options, whatever is built ---------------------------------------------
for my $e (@enc) {
    my ($b, $class) = @$e;
    for ([ { compress => 4 },        qr/compress is 0 \(SRL_UNCOMPRESSED\), 1 \(SRL_SNAPPY\), 2 \(SRL_ZLIB\) or 3 \(SRL_ZSTD\)/ ],
         [ { compress => 'zstd' },   qr/compress is 0/ ],
         [ { compress => -1 },       qr/compress is 0/ ],
         [ { compress_threshold => -1 }, qr/compress_threshold is a whole number/ ],
         [ { snappy_threshold => 'x' },  qr/snappy_threshold is a whole number/ ],
         [ { compress => 0, compress_level => 'x' }, qr/compress_level is a whole number/ ]) {
        my ($o, $re) = @$_;
        for my $fmt (qw(steriol sereal)) {
            my $err = eval { $class->new({ %$o, format => $fmt }); 1 } ? '' : $@;
            like($err, $re, "$b $fmt: refused: " . join ',', %$o);
        }
    }
    for my $fmt (qw(steriol sereal)) {
        ok(eval { $class->new({ format => $fmt, compress => 0, compress_threshold => 10, compress_level => 50 }); 1 },
            "$b $fmt: compress => 0: the other options are accepted");
        ok(eval { $class->new({ format => $fmt, compress => undef, snappy => 1 }); 1 },
            "$b $fmt: compress => undef wins over snappy");
        my $raw = $class->new({ format => $fmt })->encode($data);
        is($class->new({ format => $fmt, compress => undef, snappy => 1 })->encode($data), $raw,
            "$b $fmt: compress given, as undef: no compression, snappy ignored (as in Sereal)");
    }
}

# --- per method ---------------------------------------------------------------
for my $m (qw(snappy zlib zstd)) {
    my ($opt, $type, $name) = ($OPT{$m}, $TYPE{$m}, $NAME{$m});
    unless ($have{$m}) {
        for my $e (@enc) {
            my $err = eval { $e->[1]->new({ compress => $opt }); 1 } ? '' : $@;
            like($err, qr/\ASteriol: $name compression is not available/, "$e->[0] $m: missing, an error naming it");
        }
        my $doc = hex2('3df3746c' . sprintf('%x1', $type) . '0000' . '0100');
        for my $d (@dec) {
            my $err = eval { $d->[1]->new->decode($doc); 1 } ? '' : $@;
            like($err, qr/\ASteriol: $name decompression is not available.* at byte offset 4/, "$d->[0] $m: missing, an error naming it");
        }
        next;
    }
    for my $e (@enc) {
        my ($b, $class) = @$e;
        for my $fmt (qw(steriol sereal)) {
            my $sereal = $fmt eq 'sereal';
            my $hl = $sereal ? 6 : 7;    # with an empty header suffix
            my $doc = $class->new({ format => $fmt, compress => $opt, sort_keys => 1 })->encode($data);
            is(ord(substr($doc, 4, 1)) >> 4, $type, "$b $fmt $m: document type $type");
            my $body = substr($class->new({ format => $fmt, sort_keys => 1 })->encode($data), $hl);
            my $p = $hl;
            if ($m eq 'zlib') {
                my ($n, $w) = frame_varint($doc, $p);
                is($n, length $body, "$b $fmt $m: the body's length");
                $p += $w;
            }
            my ($clen, $w) = frame_varint($doc, $p);
            is($clen, length($doc) - $p - $w, "$b $fmt $m: the compressed length");
            if ($sereal) {
                is($w, Steriol::Encoder::PP::_sereal_width($type, length $body), "$b $fmt $m: Sereal's width");
            }
            else {
                is($w, length Steriol::Registry::varint($clen), "$b $fmt $m: shortest form");
            }
            for my $d (@dec) {
                is_deeply($d->[1]->new->decode($doc), $data, "$b $fmt $m: read by $d->[0]");
            }
            # the threshold: the body's length, as in Sereal
            my $len = length $body;
            is(ord(substr($class->new({ format => $fmt, compress => $opt, compress_threshold => $len + 1 })->encode($data), 4, 1)) >> 4,
                0, "$b $fmt $m: below compress_threshold: raw");
            is(ord(substr($class->new({ format => $fmt, compress => $opt, compress_threshold => $len })->encode($data), 4, 1)) >> 4,
                $type, "$b $fmt $m: at compress_threshold: compressed");
            # not shorter: raw, even with threshold 0
            my $tiny = $class->new({ format => $fmt, compress => $opt, compress_threshold => 0 })->encode(1);
            is(ord(substr($tiny, 4, 1)) >> 4, 0, "$b $fmt $m: a tiny body stays raw");
            # with a header and on the rud1 page
            for my $d (@dec) {
                my $hd = $class->new({ format => $fmt, compress => $opt, compress_threshold => 0 })->encode(\@rows, { h => 'x' x 50 });
                my ($v, $h) = $d->[1]->new->decode_with_header($hd);
                is_deeply([ $v, $h ], [ \@rows, { h => 'x' x 50 } ], "$b $fmt $m: with a header, read by $d->[0]");
                is_deeply($d->[1]->new->decode_only_header($hd), { h => 'x' x 50 }, "$b $fmt $m: only the header, $d->[0]");
                next if $sereal;
                my $r = $class->new({ plugin => 'rud1', compress => $opt, compress_threshold => 0 })->encode(\@rows);
                is(ord(substr($r, 5, 1)), 0x04, "$b $m: rud1 page");
                is_deeply($d->[1]->new->decode($r), \@rows, "$b $m: rud1 page, read by $d->[0]");
            }
        }
        # Snappy by Sereal's older options
        if ($m eq 'snappy') {
            for my $o ({ snappy => 1 }, { snappy_incr => 1 }) {
                my $s = $class->new({ %$o, sort_keys => 1 })->encode($data);
                is(ord(substr($s, 4, 1)) >> 4, 2, "$b: " . join(',', %$o) . ' is Snappy');
                is(ord(substr($class->new({ %$o, snappy_threshold => 1_000_000 })->encode($data), 4, 1)) >> 4, 0,
                    "$b: snappy_threshold");
                is(ord(substr($class->new({ %$o, snappy_threshold => 1_000_000, compress_threshold => 0 })->encode($data), 4, 1)) >> 4, 2,
                    "$b: compress_threshold wins over snappy_threshold");
            }
        }
        # levels
        if ($m ne 'snappy') {
            my $max = $m eq 'zlib' ? 9 : 22;
            for my $l (1, $max, 0) {
                my $doc = $class->new({ compress => $opt, compress_level => $l })->encode($data);
                is_deeply(Steriol::Decoder::PP->new->decode($doc), $data, "$b $m: level $l");
            }
            my $err = eval { $class->new({ compress => $opt, compress_level => $max + 1 }); 1 } ? '' : $@;
            like($err, qr/compress_level is 1 to $max for $name/, "$b $m: level " . ($max + 1) . ' refused');
            is($class->new({ compress => $opt, compress_level => 0 })->encode($data),
               $class->new({ compress => $opt })->encode($data), "$b $m: level 0 is the default");
        }
    }
    # both backends write the same bytes
    if (@enc > 1) {
        for my $fmt (qw(steriol sereal)) {
            is(unpack('H*', $enc[1][1]->new({ format => $fmt, compress => $opt, compress_threshold => 0 })->encode(\@rows, 'h')),
               unpack('H*', $enc[0][1]->new({ format => $fmt, compress => $opt, compress_threshold => 0 })->encode(\@rows, 'h')),
               "$fmt $m: XS and PP write the same bytes");
        }
    }
}

# --- pinned documents: Sereal::Encoder 7.012's and Steriol's ----------------
my $pin = ['abc' x 40, { k => 'v' x 30 }];
my @pinned = (
    [ snappy => 'Sereal snappy', '3df3726c2705016368647298009d0114422678616263fe0300d203001051616b7e76720100', 'hdr' ],
    [ zlib   => 'Sereal zlib', '3df3726c370501636864729d01a600789cc5c2310d00000803303708c1011206273fe1423b0ef6aea9db224b32d037d40388f83e40', 'hdr' ],
    [ zstd   => 'Sereal zstd', '3df3726c470501636864729d0028b52ffd209da500005842267861626351616b7e760200b85b4b535704', 'hdr' ],
    [ snappy => 'Sereal 1, type 1', '3d73726c11009d0114422678616263fe0300d203001051616b7e76720100' ],
    [ snappy => 'Sereal 2, type 2', '3d73726c220098009d0114422678616263fe0300d203001051616b7e76720100' ],
    [ snappy => 'Steriol snappy', '3df3746c2100050163686472189d0114422678616263fe0300d203001051616b7e76720100', 'hdr' ],
    [ zlib   => 'Steriol zlib', '3df3746c31000501636864729d0117789c7352ab484c4a1e101498985d578617000088f83e40', 'hdr' ],
    [ zstd   => 'Steriol zstd', '3df3746c41000501636864721d28b52ffd209da500005842267861626351616b7e760200b85b4b535704', 'hdr' ],
);
for my $d (@dec) {
    my ($b, $class) = @$d;
    for my $p (@pinned) {
        my ($m, $what, $hex, $h) = @$p;
        SKIP: {
            skip("$m is not available", 1) unless $have{$m};
            my ($v, $hv) = $class->new->decode_with_header(hex2($hex));
            is_deeply([ $v, $hv ], [ $pin, $h ], "$b: $what");
        }
    }
    SKIP: {
        skip('zstd is not available', 1) unless $have{zstd};
        my $r = $class->new->decode(hex2('3df3746c4104001f28b52ffd209fb50000684227786162635127016b271e760200b8db48535704'));
        is_deeply($r, $pin, "$b: Steriol zstd, rud1 page");
    }
}

# --- errors: the reference code's messages and offsets on every backend ------
my @bad = (
    [ zstd => 'refused', '3df3746c41000501636864721d28b52ffd209da500005842267861626351616b7e760200b85b4b535704',
        { refuse_zstd => 1 }, 'the document is compressed with Zstandard, which this decoder refuses (refuse_zstd)', 4 ],
    [ zlib => 'refused', '3df3746c31000501636864729d0117789c7352ab484c4a1e101498985d578617000088f83e40',
        { refuse_zlib => 1 }, 'the document is compressed with zlib, which this decoder refuses (refuse_zlib)', 4 ],
    [ snappy => 'refused', '3df3726c2705016368647298009d0114422678616263fe0300d203001051616b7e76720100',
        { refuse_snappy => 1 }, 'the document is compressed with Snappy, which this decoder refuses (refuse_snappy)', 4 ],
    [ zstd => 'max_uncompressed_size', '3df3746c41000501636864721d28b52ffd209da500005842267861626351616b7e760200b85b4b535704',
        { max_uncompressed_size => 100 }, 'the uncompressed body of 157 bytes is larger than max_uncompressed_size 100', 13 ],
    [ zlib => 'max_uncompressed_size', '3df3746c31000501636864729d0117789c7352ab484c4a1e101498985d578617000088f83e40',
        { max_uncompressed_size => 156 }, 'the uncompressed body of 157 bytes is larger than max_uncompressed_size 156', 12 ],
    [ zstd => 'trailing byte', '3df3746c41000501636864721d28b52ffd209da500005842267861626351616b7e760200b85b4b53570400',
        {}, 'bytes after the compressed body', 42 ],
    [ zstd => 'compressed length past the end', '3df3746c41000501636864721e28b52ffd209da500005842267861626351616b7e760200b85b4b535704',
        {}, 'compressed length 30 does not fit in the 29 bytes left', 12 ],
    [ zstd => 'corrupt', '3df3746c41000501636864721d28b52ffd209da500005842267861626351616b7e760200b85b4b535705',
        {}, 'the Zstandard-compressed body is corrupt', 13 ],
    [ zstd => 'no content size', '3df3746c410000062' . '8b52ffd0058',
        {}, 'the Zstandard frame does not state its content size', 8 ],
    [ zlib => 'wrong length', '3df3746c31000501636864729e0117789c7352ab484c4a1e101498985d578617000088f83e40',
        {}, 'the zlib-compressed body does not have its stated length of 158 bytes', 15 ],
    [ zlib => 'shortest form', '3df3746c31000501636864729d019700789c7352ab484c4a1e101498985d578617000088f83e40',
        {}, 'overlong varint', 14 ],
    [ zlib => 'trailing in the stream', '3df3746c310000040d789c4b4e4c4a060003da018a00',
        {}, 'bytes after the end of the zlib-compressed stream', 9 ],
    [ snappy => 'more than it can hold', '3df3746c2100000affffff0f000000000000',
        {}, 'the Snappy-compressed body of 10 bytes cannot hold its stated length of 33554431 bytes', 8 ],
    [ snappy => 'type 1 in a Steriol document', '3df3746c110000',
        {}, 'document type 1 (reserved) is not supported by this implementation', 4 ],
    [ snappy => 'Sereal 2, type 1', '3d73726c120000',
        {}, 'Sereal document type 1 (compressed (Snappy)) is only defined for protocol version 1', 4 ],
    [ zlib => 'Sereal 2, type 3', '3d73726c320000',
        {}, 'Sereal document type 3 (compressed (zlib)) needs protocol version 3 or later', 4 ],
    [ zstd => 'Sereal 3, type 4', '3df3726c430000',
        {}, 'Sereal document type 4 (compressed (Zstandard)) needs protocol version 4 or later', 4 ],
);
for my $d (@dec) {
    my ($b, $class) = @$d;
    for my $c (@bad) {
        my ($m, $what, $hex, $opt, $msg, $at) = @$c;
        SKIP: {
            skip("$m is not available", 1) unless $have{$m} || $msg =~ /type|refuses/;
            my $err = eval { $class->new($opt)->decode(hex2($hex)); 1 } ? '' : $@;
            like($err, qr/\ASteriol: \Q$msg\E at byte offset $at /, "$b: $m: $what");
        }
    }
}

# --- streams: consecutive documents, offsets, incremental --------------------
for my $m (grep { $have{$_} } qw(snappy zlib zstd)) {
    my $e = Steriol::Encoder::PP->new({ compress => $OPT{$m}, compress_threshold => 0 });
    my @docs = map { $e->encode([ ($_) x 300 ]) } 1 .. 3;
    my $all = join '', @docs;
    for my $d (@dec) {
        my ($b, $class) = @$d;
        my $dec = $class->new;
        is_deeply($dec->decode_with_offset($all, length $docs[0]), [ (2) x 300 ], "$b $m: decode_with_offset");
        my $inc = $class->new({ incremental => 1 });
        my $buf = $all;
        my @got;
        push @got, $inc->decode($buf)->[0] while length $buf;
        is_deeply(\@got, [ 1, 2, 3 ], "$b $m: incremental");
        is($inc->bytes_consumed, length $docs[2], "$b $m: bytes_consumed is the compressed document's");
        my $err = eval { $dec->decode($docs[0] . 'x'); 1 } ? '' : $@;
        like($err, qr/bytes after the compressed body at byte offset @{[ length $docs[0] ]} /, "$b $m: trailing byte");
    }
}

# looks_like_*
SKIP: {
    skip('zstd is not available', 2) unless $have{zstd};
    is(Steriol::Decoder::PP->looks_like_steriol(hex2('3df3746c41000501636864721d28b52ffd209da500005842267861626351616b7e760200b85b4b535704')),
        1, 'looks_like_steriol: compressed');
    is(Steriol::Decoder::PP->looks_like_sereal(hex2('3df3726c470501636864729d0028b52ffd209da500005842267861626351616b7e760200b85b4b535704')),
        7, 'looks_like_sereal: compressed');
}
is(Steriol::Decoder::PP->looks_like_steriol(hex2('3df3746c11000001')), '', 'looks_like_steriol: type 1 is not');
is(Steriol::Decoder::PP->looks_like_sereal(hex2('3df3726c430000')), '', 'looks_like_sereal: zstd before protocol 4 is not');

# the dumper shows the framing, then the body decompressed
SKIP: {
    skip('zlib is not available', 2) unless $have{zlib};
    require Steriol::Dump;
    my $doc = Steriol::Encoder::PP->new({ compress => 2, compress_threshold => 0 })->encode([ "abc" x 40 ], { h => 1 });
    my ($text, $err) = Steriol::Dump::dump_steriol($doc);
    is($err, undef, "dump: a zlib document");
    like($text, qr/UNCOMPRESSED-LENGTH 123\n.*COMPRESSED-LENGTH \d+\n.* bytes compressed with zlib\n.*-- decompressed: 123 bytes.*\n.*-- body\n00000c  41 .* ARRAYREF_1/s, "dump: framing and body");
}

done_testing;
