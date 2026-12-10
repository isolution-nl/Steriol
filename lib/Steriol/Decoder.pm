package Steriol::Decoder;

use v5.36;
use strict;
use warnings;

our $VERSION = '0.001';
$Carp::Internal{ +__PACKAGE__ }++;

# The backend: an XS one when it loads, unless STERIOL_PP is set; else PP.
our $BACKEND;
BEGIN {
    if (!$ENV{STERIOL_PP} && eval { require Steriol::Decoder::XS; 1 }) {
        $BACKEND = 'Steriol::Decoder::XS';
    }
    else {
        require Steriol::Decoder::PP;
        $BACKEND = 'Steriol::Decoder::PP';
    }
}
our @ISA = ($BACKEND);

sub backend ($) { $BACKEND }

1;

__END__

=encoding utf8

=head1 NAME

Steriol::Decoder - the Steriol decoder, object interface

=head1 SYNOPSIS

    use Steriol::Decoder;

    my $dec  = Steriol::Decoder->new({ max_recursion_depth => 100 });
    my $data = $dec->decode($doc);
    my ($data, $header) = $dec->decode_with_header($doc);
    my $header = $dec->decode_only_header($doc);

=head1 DESCRIPTION

The object interface to the Steriol decoder. The option names are
Sereal's where Sereal has the same option. The work is done by a backend:
C<Steriol::Decoder::XS> when it was built (a C compiler at install time), else the
pure-Perl reference implementation L<Steriol::Decoder::PP>. Setting
C<STERIOL_PP=1> in the environment before the module loads forces the
pure-Perl backend. Both backends give the same results.

=head1 METHODS

=head2 new

    my $obj = Steriol::Decoder->new(\%options);

An unknown option is an error.

=head2 decode

    my $data = $dec->decode($doc);

Decodes a whole document, on any page this perl knows. Every error
croaks with a message starting with C<Steriol: > and ending with the byte
offset where the problem was found.

=head2 decode_with_header

    my ($data, $header) = $dec->decode_with_header($doc);

=head2 decode_only_header

    my $header = $dec->decode_only_header($doc);

Reads only the header; the body is not looked at.

=head2 looks_like_steriol

    Steriol::Decoder->looks_like_steriol($blob)

The protocol version (1) when C<$blob> starts like a raw Steriol 1
document, else the empty string. A cheap check, not a validation.

=head2 backend

The class doing the work: C<Steriol::Decoder::PP> or C<Steriol::Decoder::XS>.

=head1 OPTIONS

=over 4

=item C<refuse_objects>

Refuse documents holding objects (OBJECT, OBJECTV and their FREEZE forms).

=item C<no_bless_objects>

Decode objects without blessing them; frozen objects decode as the array
of their FREEZE results, without calling THAW.

=item C<max_recursion_depth>

The deepest nesting accepted (C<[[1]]> is 2 deep); default 10000.

=item C<max_num_hash_entries>, C<max_num_array_entries>, C<max_string_length>

Limits on hash and array sizes and string lengths in bytes; 0, the
default, means no limit beyond the document's own length: a count larger
than the bytes left is always refused before anything is allocated.

=item C<ordered_hashes>

Decode hashes as hashes tied to L<Steriol::Hash::Ordered>, keeping the
written order. On by default for the rud1 page, whose records are
ordered; off by default for the Perl page.

=back

=head1 SEE ALSO

L<Steriol>, L<Steriol::Spec>.

=head1 AUTHOR

Ruud H.G. van Tol E<lt>druud@cpan.orgE<gt>

=head1 COPYRIGHT AND LICENSE

Copyright (c) 2026 Ruud H.G. van Tol. Released under the MIT License; see
the F<LICENSE> file in this distribution.

=cut
