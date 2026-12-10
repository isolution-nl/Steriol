package Steriol::Encoder::XS;

use v5.36;
use Steriol::Encoder::PP;
use Steriol::XS;

our $VERSION = '0.001';
our @ISA = ('Steriol::Encoder::PP');
$Carp::Internal{ +__PACKAGE__ }++;

# The options as the C code reads them, kept in the object; encode is in
# XS.xs, and hands anything it does not do itself to the reference code.
sub new ($class, $opt = undef) {
    my $self = Steriol::Encoder::PP::new($class, $opt);
    $self->{_xs} = Steriol::XS::_enc_opts($self);
    return $self;
}

1;

__END__

=encoding utf8

=head1 NAME

Steriol::Encoder::XS - the XS backend of the Steriol encoder

=head1 SYNOPSIS

    use Steriol::Encoder;    # uses this backend when it is built

=head1 DESCRIPTION

The C backend behind L<Steriol::Encoder>. Its interface and results are
those of L<Steriol::Encoder::PP>, the reference implementation: what the
C code does not do itself (objects with C<FREEZE> under
C<freeze_callbacks>, regexps, v-strings, L<Math::BigInt> and
L<Math::BigRat> values, the rud1 page's exact numbers, states and packed
arrays, third-party plugins, tied containers, magic) and every error go
to the reference code, so messages are the same too.

=head1 METHODS

=head2 new, encode

See L<Steriol::Encoder>.

=head1 SEE ALSO

L<Steriol::Encoder>, L<Steriol::XS>.

=head1 AUTHOR

Ruud H.G. van Tol E<lt>druid62@isolution.nlE<gt>

=head1 COPYRIGHT AND LICENSE

Copyright (c) 2026 Ruud H.G. van Tol. Released under the MIT License; see
the F<LICENSE> file in this distribution.

=cut
