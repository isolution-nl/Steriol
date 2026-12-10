package Steriol::Writer;

use v5.36;
use Carp ();
use Steriol::Registry ();

our $VERSION = '0.001';
$Carp::Internal{ +__PACKAGE__ }++;

sub new ($class) { bless { buf => '' }, $class }

sub byte   ($self, $b) { $self->{buf} .= chr($b); return $self }
sub bytes  ($self, $s) {
    Carp::croak('Steriol: Writer->bytes takes bytes, not characters above 0xFF')
        unless utf8::downgrade($s, 1);
    $self->{buf} .= $s;
    return $self;
}
sub varint ($self, $n) { $self->{buf} .= Steriol::Registry::varint($n); return $self }
sub zigzag ($self, $n) { $self->{buf} .= Steriol::Registry::zigzag($n); return $self }

sub utf8 ($self, $s) {
    Carp::croak('Steriol: a string with a surrogate or a code point above U+10FFFF is not UTF-8')
        if $s =~ /[\x{D800}-\x{DFFF}]|[^\x{0}-\x{10FFFF}]/;
    utf8::encode($s);
    $self->{buf} .= $s;
    return $self;
}

sub length ($self) { CORE::length($self->{buf}) }
sub buffer ($self) { $self->{buf} }

1;

__END__

=encoding utf8

=head1 NAME

Steriol::Writer - collects the bytes of a Steriol document body

=head1 SYNOPSIS

    # in the encode handler of a Steriol::Plugin page:
    encode => sub ($w, $value) {
        my $text = "$value";
        utf8::encode(my $bytes = $text);
        $w->byte(0x01)->varint(length $bytes)->utf8($text);
    },

=head1 DESCRIPTION

The byte sink of the pure-Perl encoder, and what a L<Steriol::Plugin> page
encodes into. Every method returns the writer, so calls chain.

=head1 METHODS

=head2 new

An empty writer.

=head2 byte

Appends one byte.

=head2 bytes

Appends a byte string; croaks on characters above 0xFF.

=head2 varint

Appends the shortest varint of a non-negative integer (native or
L<Math::BigInt>).

=head2 zigzag

Appends the zigzag varint of any integer.

=head2 utf8

Appends a string as UTF-8; croaks on a surrogate or a code point above
U+10FFFF.

=head2 length

The number of bytes so far.

=head2 buffer

The bytes.

=head1 SEE ALSO

L<Steriol::Reader>, L<Steriol::Plugin>, L<Steriol::Encoder>.

=head1 AUTHOR

Ruud H.G. van Tol E<lt>druid62@isolution.nlE<gt>

=head1 COPYRIGHT AND LICENSE

Copyright (c) 2026 Ruud H.G. van Tol. Released under the MIT License; see
the F<LICENSE> file in this distribution.

=cut
