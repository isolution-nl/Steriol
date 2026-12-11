package Steriol::Packed;

use v5.36;
use strict;
use warnings;
use Carp ();
use Steriol::Registry ();
use Steriol::Int ();
use Math::BigInt ();

our $VERSION = '0.003_002';
$VERSION =~ tr/_//d;    # 0.003_002 is a developer release; numeric 0.003002

# Element type => [pack format, byte size, minimum, maximum] (integers).
our %TYPES = (
    u8  => [ 'C',  1, 0, 255 ],
    i8  => [ 'c',  1, -128, 127 ],
    u16 => [ 'S<', 2, 0, 65535 ],
    i16 => [ 's<', 2, -32768, 32767 ],
    u32 => [ 'L<', 4, 0, 4294967295 ],
    i32 => [ 'l<', 4, -2147483648, 2147483647 ],
    u64 => [ 'Q<', 8, 0, '18446744073709551615' ],    # strings: exact on any perl
    i64 => [ 'q<', 8, '-9223372036854775808', '9223372036854775807' ],
    f32 => [ 'f<', 4 ],
    f64 => [ 'd<', 8 ],
);

# On a perl with 32-bit integers, u64 and i64 elements go as two 32-bit
# halves, low first, never with pack's 'Q' (which such a perl lacks); an
# element beyond the native integers is a Steriol::Int.
sub _halves ($type) {
    return Steriol::Registry::INT32 && ($type eq 'u64' || $type eq 'i64');
}

my $TWO64 = Math::BigInt->new('18446744073709551616');

sub _pack64 (@values) {
    return join q(), map {
        my $b = Math::BigInt->new("$_");
        $b->badd($TWO64) if $b->is_neg;
        my ($hi, $lo) = $b->copy->bdiv(4294967296);
        pack('V2', $lo->numify, $hi->numify);
    } @values;
}

sub _unpack64 ($signed, $bytes) {
    my @w = unpack('V*', $bytes);
    my @out;
    while (my ($lo, $hi) = splice @w, 0, 2) {
        my $b = Math::BigInt->new($hi)->blsft(32)->badd($lo);
        $b->bsub($TWO64) if $signed && $hi >= 2147483648;
        push @out, Steriol::Int::_of($b);
    }
    return @out;
}

sub _type ($t) {
    return $TYPES{ $t // '' }
        // Carp::croak("Steriol::Packed: unknown element type '" . ($t // 'undef') . "' (one of "
            . join(', ', sort keys %TYPES) . ')');
}

sub new ($class, $type, @values) {
    my $ty = _type($type);
    my ($fmt, $size, $min, $max) = @$ty;
    my $halves = _halves($type);
    for my $i (0 .. $#values) {
        my $v = $values[$i];
        Carp::croak("Steriol::Packed: element $i is undef") unless defined $v;
        if (defined $min) {
            Carp::croak("Steriol::Packed: element $i ('$v') is not an integer in the range of $type")
                unless $v =~ /\A-?[0-9]+\z/
                && ($halves ? Math::BigInt->new("$v")->bcmp("$min") >= 0 && Math::BigInt->new("$v")->bcmp("$max") <= 0
                            : $v >= $min && $v <= $max);
        }
        elsif ($v == $v) {    # not NaN: must survive the round trip
            my $back = unpack($fmt, pack($fmt, $v));
            Carp::croak("Steriol::Packed: element $i ($v) is not exactly representable as $type")
                unless $back == $v;
        }
    }
    my $bytes = $halves ? _pack64(@values) : pack("($fmt)*", @values);
    # every NaN as the canonical one, the quiet positive NaN (Steriol::Spec)
    if (!defined $min && grep { $_ != $_ } @values) {
        my $nan = $size == 4 ? "\x00\x00\xc0\x7f" : "\x00\x00\x00\x00\x00\x00\xf8\x7f";
        $bytes = join q(), map { $_ != $_ ? $nan : pack($fmt, $_) } @values;
    }
    return bless { type => $type, count => scalar(@values), bytes => $bytes }, $class;
}

sub from_bytes ($class, $type, $bytes) {
    my $ty = _type($type);
    Carp::croak('Steriol::Packed: the bytes must be a byte string, not characters above 0xFF')
        unless utf8::downgrade($bytes, 1);
    Carp::croak("Steriol::Packed: " . length($bytes) . " bytes are no whole number of $type elements")
        if length($bytes) % $ty->[1];
    return bless { type => $type, count => length($bytes) / $ty->[1], bytes => $bytes }, $class;
}

sub type  ($self) { $self->{type} }
sub count ($self) { $self->{count} }
sub bytes ($self) { $self->{bytes} }

sub list ($self) {
    return _unpack64($self->{type} eq 'i64', $self->{bytes}) if _halves($self->{type});
    my $fmt = $TYPES{ $self->{type} }[0];
    return unpack("($fmt)*", $self->{bytes});
}

sub element_size ($self) { $TYPES{ $self->{type} }[1] }

1;

__END__

=encoding utf8

=head1 NAME

Steriol::Packed - a packed array of fixed-size numbers, the value of C<array.packed>

=head1 SYNOPSIS

    use Steriol::Packed;

    my $p = Steriol::Packed->new(u16 => 1, 2, 65535);
    say $p->type;             # u16
    say $p->count;            # 3
    say length $p->bytes;     # 6
    say join ',', $p->list;   # 1,2,65535

    my $q = Steriol::Packed->from_bytes(f64 => $raw_bytes);

=head1 DESCRIPTION

A C<Steriol::Packed> holds a run of numbers of one machine type as their
little-endian bytes: the compact way to send a long numeric vector. The
element types are C<u8>, C<i8>, C<u16>, C<i16>, C<u32>, C<i32>, C<u64>,
C<i64> (two's complement integers) and C<f32>, C<f64> (IEEE 754 binary32
and binary64).

L</new> refuses a value that the element type cannot hold exactly: an
integer out of range, a fraction for an integer type, or a number that
C<f32> would round. Float elements are raw IEEE data, so infinities and
NaN are allowed in them (unlike C<DOUBLE> on the rud1 page, see
L<Steriol::Spec/"THE RUD1 PAGE (plugin 1)">). L</new> writes every NaN as
the one canonical NaN, the quiet positive one (C<0x7FC00000> as C<f32>,
C<0x7FF8000000000000> as C<f64>), whatever bits the platform gave it;
L</from_bytes> keeps the bytes as they are.

=head1 METHODS

=head2 new

    Steriol::Packed->new($type, @values)

=head2 from_bytes

    Steriol::Packed->from_bytes($type, $bytes)

Takes the little-endian bytes as they are; croaks when their length is no
multiple of the element size.

=head2 type

The element type name.

=head2 count

The number of elements.

=head2 bytes

The little-endian bytes.

=head2 list

The elements as Perl numbers. On a perl whose integers have 32 bits, a
C<u64> or C<i64> element beyond them is a L<Steriol::Int> (an exact
L<Math::BigInt>), and L</new> takes one as well; these elements are read
and written as two 32-bit halves there, without C<pack>'s C<Q>.

=head2 element_size

The size of one element in bytes.

=head1 SEE ALSO

L<Steriol>, L<Steriol::Spec/"THE RUD1 PAGE (plugin 1)">.

=head1 AUTHOR

Ruud H.G. van Tol E<lt>druud@cpan.orgE<gt>

=head1 COPYRIGHT AND LICENSE

Copyright (c) 2026 Ruud H.G. van Tol. Released under the MIT License; see
the F<LICENSE> file in this distribution.

=cut
