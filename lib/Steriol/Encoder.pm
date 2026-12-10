package Steriol::Encoder;

use v5.36;

our $VERSION = '0.001';
$Carp::Internal{ +__PACKAGE__ }++;

# The backend: an XS one when it loads, unless STERIOL_PP is set; else PP.
our $BACKEND;
BEGIN {
    if (!$ENV{STERIOL_PP} && eval { require Steriol::Encoder::XS; 1 }) {
        $BACKEND = 'Steriol::Encoder::XS';
    }
    else {
        require Steriol::Encoder::PP;
        $BACKEND = 'Steriol::Encoder::PP';
    }
}
our @ISA = ($BACKEND);

sub backend ($) { $BACKEND }

1;

__END__

=encoding utf8

=head1 NAME

Steriol::Encoder - the Steriol encoder, object interface

=head1 SYNOPSIS

    use Steriol::Encoder;

    my $enc = Steriol::Encoder->new({ canonical => 1 });
    my $doc = $enc->encode($data);
    my $doc = $enc->encode($data, $header_data);

    my $rud1 = Steriol::Encoder->new({ plugin => "rud1" })->encode($value);

=head1 DESCRIPTION

The object interface to the Steriol encoder. The option names are
Sereal's where Sereal has the same option. The work is done by a backend:
C<Steriol::Encoder::XS> when it was built (a C compiler at install time), else the
pure-Perl reference implementation L<Steriol::Encoder::PP>. Setting
C<STERIOL_PP=1> in the environment before the module loads forces the
pure-Perl backend. Both backends give the same results.

=head1 METHODS

=head2 new

    my $obj = Steriol::Encoder->new(\%options);

An unknown option is an error.

=head2 encode

    my $doc = $enc->encode($data);
    my $doc = $enc->encode($data, $header_data);

Returns the document as a byte string. With C<$header_data>, that value
is written as the user-metadata header, on the same page.

=head2 page

The page offset the encoder writes.

=head2 backend

The class doing the work: C<Steriol::Encoder::PP> or C<Steriol::Encoder::XS>.

=head1 OPTIONS

=over 4

=item C<plugin>

The plugin the document is written for: C<perl> (page byte 0x00, the
default), C<rud1> (0x04), or the name, or the page byte, of a plugin
registered with L<Steriol::Plugin>.
On the rud1 page the encoder writes the Perl values that have a rud1 form
and refuses the rest with an error naming the place in the data: see
L<Steriol/"THE RUD1 PAGE">.

=item C<croak_on_bless>

Refuse blessed references (Math::BigInt and regexps, which
are values, excepted).

=item C<refuse_objects>

The same as C<croak_on_bless>, under the name the decoder uses too.

=item C<no_bless_objects>

Write objects as the plain data inside them, without their class (and
without calling C<FREEZE>).

=item C<freeze_callbacks>

Call C<< $obj->FREEZE("Steriol") >> on objects whose class has a
C<FREEZE> method, and write the class and the results as
OBJECT_FREEZE. The decoder calls C<< Class->THAW("Steriol", @results) >>.

=item C<max_recursion_depth>

The deepest nesting written, in references followed (C<[[1]]> is 2 deep); default 10000.

=item C<canonical>

Write plain hashes with their keys sorted, so equal data gives equal
documents. Hashes tied to L<Steriol::Hash::Ordered> keep their order. The
rud1 page always sorts plain hashes.

=item C<no_shared_hashkeys>

Write every hash key in full instead of as a COPY of an earlier one.

=back

=head1 SEE ALSO

L<Steriol>, L<Steriol::Spec>.

=head1 AUTHOR

Ruud H.G. van Tol E<lt>druid62@isolution.nlE<gt>

=head1 COPYRIGHT AND LICENSE

Copyright (c) 2026 Ruud H.G. van Tol. Released under the MIT License; see
the F<LICENSE> file in this distribution.

=cut
