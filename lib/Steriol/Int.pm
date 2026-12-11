package Steriol::Int;

use v5.36;
use strict;
use warnings;
use Math::BigInt ();
use Steriol::Registry ();

our $VERSION = '0.003_001';
$VERSION =~ tr/_//d;    # 0.003_001 is a developer release; numeric 0.003001
our @ISA     = ('Math::BigInt');

# The integer $b (a Math::BigInt) as a decoder gives it: a native integer
# when it fits this perl's, a Steriol::Int when it fits 64 bits (only on a
# perl with 32-bit integers), else a Math::BigInt.
sub _of ($b) {
    my ($max, $min) = Steriol::Registry::INT32 ? (4294967295, -2147483648) : (~0, -(~0 >> 1) - 1);
    return 0 + $b->bstr if $b->bcmp($max) <= 0 && $b->bcmp($min) >= 0;
    my $class = $b->bcmp('18446744073709551615') <= 0 && $b->bcmp('-9223372036854775808') >= 0
        ? __PACKAGE__ : 'Math::BigInt';
    return ref $b eq $class ? $b : bless $b->copy, $class;
}

# Whether it fits 64 bits, what a Sereal document holds.
sub _fits64 ($self) {
    return $self->is_int && $self->bcmp('18446744073709551615') <= 0 && $self->bcmp('-9223372036854775808') >= 0;
}

1;

__END__

=encoding utf8

=head1 NAME

Steriol::Int - a 64-bit integer on a perl whose integers have 32 bits

=head1 SYNOPSIS

    # On a perl with 32-bit integers ($Config{ivsize} == 4):
    my $back = decode_steriol(encode_steriol([ 5, 4294967295 ]));
    # [ 5, 4294967295 ]: these fit the native integers
    my $big = decode_steriol($doc_from_a_64_bit_perl);
    # [ Steriol::Int 6000000000 ]: an exact Math::BigInt
    my $again = encode_steriol($big);    # the same bytes as $doc_from_a_64_bit_perl

=head1 DESCRIPTION

A perl whose integers (IV, UV) have 32 bits cannot hold an integer item
of up to 64 bits natively, which a 64-bit perl writes as a plain number.
There, such an integer decodes as a C<Steriol::Int>: a L<Math::BigInt>
(a subclass of it, so it is exact and does all a Math::BigInt does),
in Steriol and Sereal documents alike.

A C<Steriol::Int> encodes as the plain integer (VARINT, NEG_VARINT,
ZIGZAG), in Steriol documents and also under C<< format => 'sereal' >>,
so a document from a 64-bit perl decodes on a 32-bit perl and encodes
back to the same bytes. In a Sereal document it must fit 64 bits
(Sereal's limit), or encoding fails. A Math::BigInt of your own is not
touched: in a Steriol document it is the plain integer as always, in a
Sereal document an object, as Sereal writes it.

On a perl with 64-bit integers nothing decodes as a C<Steriol::Int>; one
made there encodes in the same way.

=head1 SEE ALSO

L<Steriol/"32-BIT PERLS">, L<Math::BigInt>.

=head1 AUTHOR

Ruud H.G. van Tol E<lt>druud@cpan.orgE<gt>

=head1 COPYRIGHT AND LICENSE

Copyright (c) 2026 Ruud H.G. van Tol. Released under the MIT License; see
the F<LICENSE> file in this distribution.

=cut
