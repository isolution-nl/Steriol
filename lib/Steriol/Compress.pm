package Steriol::Compress;

use v5.36;
use strict;
use warnings;
use Carp ();

our $VERSION = '0.003_002';
$VERSION =~ tr/_//d;    # 0.003_002 is a developer release; numeric 0.003002
$Carp::Internal{ +__PACKAGE__ }++;

# Document compression: the methods by their document type (Sereal's
# numbering), their names, and the libraries that do the work. The C
# backend's own functions (the system's libsnappy, zlib and libzstd, as
# found when Steriol was built) are used when Steriol::XS is loaded; else
# Compress::Snappy, Compress::Zlib and Compress::Zstd, when installed.
# Nothing is bundled.

use constant {
    SNAPPY => 2,
    ZLIB   => 3,
    ZSTD   => 4,
};

our %NAME   = (SNAPPY, 'Snappy', ZLIB, 'zlib', ZSTD, 'Zstandard');
our %LIB    = (SNAPPY, 'snappy', ZLIB, 'zlib', ZSTD, 'zstd');
our %MODULE = (SNAPPY, 'Compress::Snappy', ZLIB, 'Compress::Zlib', ZSTD, 'Compress::Zstd');

# Sereal's compress option (SRL_UNCOMPRESSED 0, SRL_SNAPPY 1, SRL_ZLIB 2,
# SRL_ZSTD 3) to the document type.
our %BY_OPTION = (0 => 0, 1 => SNAPPY, 2 => ZLIB, 3 => ZSTD);

# The levels: the default and the range, as in Sereal.
our %LEVEL = (ZLIB, [ 6, 1, 9 ], ZSTD, [ 3, 1, 22 ]);

sub _xs () { defined &Steriol::XS::_z_built }

# '' when the method can be used, else why not.
sub unavailable ($method) {
    my $name = $NAME{$method} // return "unknown compression method $method";
    if (_xs()) {
        return '' if Steriol::XS::_z_built($method);
        return "$name compression is not available: Steriol was built without the $LIB{$method} library";
    }
    my $mod = $MODULE{$method};
    state %ok;
    $ok{$method} //= eval "require $mod; 1" ? 1 : 0;    ## no critic (StringyEval)
    return '' if $ok{$method};
    return "$name compression is not available: the pure-Perl backend needs $mod, which is not installed";
}

sub _need ($method) {
    my $why = unavailable($method);
    Carp::croak("Steriol: $why") if $why;
    return;
}

# The compressed form of $bytes.
sub compress ($method, $level, $bytes) {
    _need($method);
    return Steriol::XS::_z_compress($method, $level, $bytes) if _xs();
    if ($method == SNAPPY) {
        my $z = Compress::Snappy::compress($bytes);
        Carp::croak('Steriol: Snappy compression failed') unless defined $z;
        return $z;
    }
    if ($method == ZLIB) {
        my $z = Compress::Zlib::compress($bytes, $level);
        Carp::croak('Steriol: zlib compression failed') unless defined $z;
        return $z;
    }
    my $z = Compress::Zstd::compress($bytes, $level);
    Carp::croak('Steriol: Zstandard compression failed') unless defined $z;
    return $z;
}

# The most bytes $clen compressed bytes can give: past it a stated length
# is a lie (Snappy: a 3-byte copy gives at most 64 bytes; deflate at most
# 258 bytes per 2 bits; zstd: a 4-byte RLE block at most 128 KiB).
sub most ($method, $clen) {
    return ($method == SNAPPY ? 22 : $method == ZLIB ? 1032 : 32768) * $clen + 64;
}

# The content length a Snappy blob (its preamble) or a zstd frame (its
# header) states: (length) or (undef, why).
sub content_size ($method, $blob) {
    if ($method == SNAPPY) {
        my ($v, $shift, $i) = (0, 0, 0);
        while (1) {
            return (undef, 'corrupt') if $i >= length($blob) || $i >= 5;
            my $b = ord substr($blob, $i++, 1);
            $v |= ($b & 0x7f) << $shift;
            $shift += 7;
            last unless $b & 0x80;
        }
        return (undef, 'corrupt') if $v > 0xffffffff;
        return ($v);
    }
    if ($method == ZSTD) {
        # the frame header (RFC 8878, 3.1.1): magic, descriptor, window
        # descriptor unless single-segment, dictionary id, content size
        return (undef, 'corrupt') if length($blob) < 5 || substr($blob, 0, 4) ne "\x28\xb5\x2f\xfd";
        my $fhd    = ord substr($blob, 4, 1);
        my $fcsf   = $fhd >> 6;
        my $single = ($fhd >> 5) & 1;
        return (undef, 'corrupt') if $fhd & 0x08;    # reserved bit
        my $at = 5 + ($single ? 0 : 1) + (0, 1, 2, 4)[ $fhd & 3 ];
        my $n  = (($single ? 1 : 0), 2, 4, 8)[$fcsf];
        return (undef, 'nosize') unless $n;
        return (undef, 'corrupt') if length($blob) < $at + $n;
        my $f = substr($blob, $at, $n);
        return (unpack 'C', $f)        if $n == 1;
        return (unpack('v', $f) + 256) if $n == 2;
        return (unpack 'V', $f)        if $n == 4;
        my ($lo, $hi) = unpack 'VV', $f;
        return (undef, 'corrupt') if $hi > 0x1fffff;    # beyond what a double holds exactly
        return ($hi * 4294967296 + $lo);
    }
    return (undef, 'nosize');
}

# Decompresses the whole of $blob, which must give exactly $size bytes:
# (bytes) or (undef, why), why one of corrupt, length, trailing.
sub decompress ($method, $blob, $size) {
    _need($method);
    if (_xs()) {
        my ($out, $why) = Steriol::XS::_z_decompress($method, $blob, $size);
        return defined $out ? ($out) : (undef, $why);
    }
    if ($method == SNAPPY) {
        my $out = Compress::Snappy::decompress($blob);
        return (undef, 'corrupt') unless defined $out;
        return (undef, 'length') unless length($out) == $size;
        return ($out);
    }
    if ($method == ZLIB) {
        require Compress::Raw::Zlib;
        my ($i, $st) = Compress::Raw::Zlib::Inflate->new(-ConsumeInput => 1, -LimitOutput => 1,
            -Bufsize => $size < 65536 ? ($size || 1) : 65536);
        return (undef, 'corrupt') unless $i;
        my $out = '';
        my $in  = $blob;
        while (1) {
            my $part;
            $st = $i->inflate($in, $part);
            $out .= $part // '';
            return (undef, 'length') if length($out) > $size;
            last if $st == Compress::Raw::Zlib::Z_STREAM_END();
            next if $st == Compress::Raw::Zlib::Z_OK() && (length $in || length($part // ''));
            next if $st == Compress::Raw::Zlib::Z_BUF_ERROR() && length $in;
            return (undef, 'corrupt');
        }
        return (undef, 'length') unless length($out) == $size;
        return (undef, 'trailing') if length $in;
        return ($out);
    }
    my $out = Compress::Zstd::decompress($blob);
    return (undef, 'corrupt') unless defined $out;
    return (undef, 'length') unless length($out) == $size;
    return ($out);
}

1;

__END__

=encoding utf8

=head1 NAME

Steriol::Compress - document compression for Steriol's encoders and decoders

=head1 SYNOPSIS

    # internal: Steriol::Encoder and Steriol::Decoder use it
    use Steriol::Compress;
    my $why = Steriol::Compress::unavailable(Steriol::Compress::ZSTD);

=head1 DESCRIPTION

The three methods of document compression, by the document type that
names them (Sereal's numbering): C<SNAPPY> (2), C<ZLIB> (3), C<ZSTD> (4).
The XS backend uses the system's libraries (libsnappy, zlib, libzstd) as
Makefile.PL found them when Steriol was built; the pure-Perl backend uses
L<Compress::Snappy>, L<Compress::Zlib> and L<Compress::Zstd> when they are
installed. Nothing is bundled. A method that is not there is an error
that names it, raised when an encoder asks for it or a decoder meets it.

Nothing here is for direct use.

=head1 FUNCTIONS

=head2 unavailable

    my $why = Steriol::Compress::unavailable($method);

The empty string when the method can be used, else the reason.

=head2 compress

    my $blob = Steriol::Compress::compress($method, $level, $bytes);

=head2 content_size

    my ($size, $why) = Steriol::Compress::content_size($method, $blob);

The length that a Snappy blob or a Zstandard frame states for its
content.

=head2 most

    my $n = Steriol::Compress::most($method, $clen);

The most bytes that C<$clen> compressed bytes of the method can give.

=head2 decompress

    my ($bytes, $why) = Steriol::Compress::decompress($method, $blob, $size);

The content, which must be exactly C<$size> bytes; else undef and
C<corrupt>, C<length> or C<trailing>.

=head1 SEE ALSO

L<Steriol::Encoder>, L<Steriol::Decoder>, L<Steriol::Spec>.

=head1 AUTHOR

Ruud H.G. van Tol E<lt>druud@cpan.orgE<gt>

=head1 COPYRIGHT AND LICENSE

Copyright (c) 2026 Ruud H.G. van Tol. Released under the MIT License; see
the F<LICENSE> file in this distribution.

=cut
