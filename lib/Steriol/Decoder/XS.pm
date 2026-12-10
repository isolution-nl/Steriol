package Steriol::Decoder::XS;

use v5.36;
use Steriol::Decoder::PP;
use Steriol::XS;

our $VERSION = '0.001';
our @ISA = ('Steriol::Decoder::PP');
$Carp::Internal{ +__PACKAGE__ }++;

# The options as the C code reads them, kept in the object; decode and
# _decode are in XS.xs, and hand anything they do not do themselves to
# the reference code.
sub new ($class, $opt = undef) {
    my $self = Steriol::Decoder::PP::new($class, $opt);
    $self->{_xs} = Steriol::XS::_dec_opts($self);
    return $self;
}

1;

__END__

=encoding utf8

=head1 NAME

Steriol::Decoder::XS - the XS backend of the Steriol decoder

=head1 SYNOPSIS

    use Steriol::Decoder;    # uses this backend when it is built

=head1 DESCRIPTION

The C backend behind L<Steriol::Decoder>. Its interface and results are
those of L<Steriol::Decoder::PP>, the reference implementation: what the
C code does not do itself (FREEZE/THAW, regexps, v-strings, long
doubles, integers above 64 bits, the rud1 page's rationals, exact
numbers, states and packed arrays, third-party plugins, incremental
decoding) and every error go to the reference code, so messages and
offsets are the same too.

=head1 METHODS

=head2 new, decode

See L<Steriol::Decoder>.

=head1 SEE ALSO

L<Steriol::Decoder>, L<Steriol::XS>.

=head1 AUTHOR

Ruud H.G. van Tol E<lt>druid62@isolution.nlE<gt>

=head1 COPYRIGHT AND LICENSE

Copyright (c) 2026 Ruud H.G. van Tol. Released under the MIT License; see
the F<LICENSE> file in this distribution.

=cut
