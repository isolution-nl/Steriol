use v5.36;
use Test::More;

my @modules = qw(
    Steriol Steriol::Encoder Steriol::Decoder Steriol::Encoder::PP Steriol::Decoder::PP
    Steriol::Registry Steriol::Reader Steriol::Writer Steriol::Plugin Steriol::Exact
    Steriol::Packed Steriol::Typed Steriol::State Steriol::Bytes Steriol::Hash::Ordered
    Steriol::Dump
);
use_ok($_) for @modules;
is($_->VERSION, '0.001', "$_ version") for @modules;

like(Steriol::Encoder->backend, qr/\ASteriol::Encoder::(?:PP|XS)\z/, 'encoder backend');
like(Steriol::Decoder->backend, qr/\ASteriol::Decoder::(?:PP|XS)\z/, 'decoder backend');
diag('backends: ' . Steriol::Encoder->backend . ', ' . Steriol::Decoder->backend);
is(Steriol::Registry::MAGIC(), "=\xF3tl", 'magic');
is(Steriol::Registry::PROTOCOL_VERSION(), 1, 'protocol version');

done_testing;
