package Steriol::XS;

use v5.36;

our $VERSION = '0.001';

require XSLoader;
XSLoader::load('Steriol::XS', $VERSION);

# How often the C code handed a call to the reference code: (encoder,
# encoder errors, decoder, decoder errors). For tests and benchmarks.
sub stats () { _stats() }
sub reset_stats () { _reset_stats(); return }
sub threads_built () { _threads_built() }

1;

__END__

=encoding utf8

=head1 NAME

Steriol::XS - the C part of Steriol's XS backend

=head1 SYNOPSIS

    use Steriol;    # picks the XS backend when it is built

    my ($enc, $enc_err, $dec, $dec_err) = Steriol::XS::stats();

=head1 DESCRIPTION

The C code behind L<Steriol::Encoder::XS> and L<Steriol::Decoder::XS>.
Nothing here is for direct use, except the counters below, which tests
and benchmarks read.

=head1 FUNCTIONS

=head2 stats

    my ($enc, $enc_errors, $dec, $dec_errors) = Steriol::XS::stats();

How many calls the C code handed to the pure-Perl reference code since
the process started (or since L</reset_stats>): encoder calls it does not
handle itself, encoder calls with input that is an error, and the same
for the decoder. An error is always reported by the reference code, so
messages are the same with either backend.

=head2 reset_stats

Sets the counters to 0.

=head2 threads_built

True when the C code was built with worker threads (POSIX threads).

=head1 SEE ALSO

L<Steriol::Encoder>, L<Steriol::Decoder>.

=head1 AUTHOR

Ruud H.G. van Tol E<lt>druid62@isolution.nlE<gt>

=head1 COPYRIGHT AND LICENSE

Copyright (c) 2026 Ruud H.G. van Tol. Released under the MIT License; see
the F<LICENSE> file in this distribution.

=cut
