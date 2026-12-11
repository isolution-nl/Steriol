<!-- Generated from lib/Steriol.pm by maint/pod2readme.pl: edit the POD, not this file. -->

# NAME

Steriol - compact, exact, strict binary serialization for Perl and rud1

# SYNOPSIS

```perl
use Steriol qw(encode_steriol decode_steriol looks_like_steriol);

my $config = { name => "demo", sizes => [ 1, 2, 3 ], ratio => 0.5 };
my $doc    = encode_steriol($config, { canonical => 1 });
my $back   = decode_steriol($doc);

# The object interface, with options:
use Steriol::Encoder;
use Steriol::Decoder;

my $enc = Steriol::Encoder->new({ freeze_callbacks => 1 });
my $dec = Steriol::Decoder->new({ max_num_array_entries => 10_000 });
my $data = $dec->decode($enc->encode($config));

# Exact numbers, written for rud1:
use Math::BigRat;
use Steriol::Exact;

my $values = [ Math::BigRat->new('1/3'), Steriol::Exact->sqrt(2) ];
my $rud1   = Steriol::Encoder->new({ plugin => 'rud1' })->encode($values);
```

# DESCRIPTION

Steriol is a binary serialization format with two built-in pages. Every document names its page in the header:

- the Perl page (plugin 0, page byte 0x00), for Perl data as it is: numbers, strings, booleans, references, shared and cyclic structure, weak references, aliases, blessed objects with FREEZE/THAW hooks, regexps and v-strings;

- the rud1 page (plugin 1, page byte 0x04), for the values of the rud1 programming language: integers of any size, rationals, exact numbers as expression trees, infinities, typed values, states, strings, bytes, lists, ordered records and packed arrays.

Numbers travel exactly. An integer of any size is a varint, so a Math::BigInt beyond 64 bits keeps every digit; on the rud1 page a Math::BigRat is a RATIONAL in lowest terms; a Perl float is an IEEE double. Text is strict UTF-8 both ways: strings with the UTF-8 flag are written as text and must be valid Unicode scalar values (no surrogates, nothing above U+10FFFF); other strings are binary. The decoder checks every length against the bytes left before it allocates anything, rejects overlong varints, duplicate hash keys, trailing bytes and dangling offsets, and croaks with `Steriol: ` and the byte offset of the problem. Nothing is dropped silently: a value Steriol cannot write is an error, not a gap.

A document's body may be compressed with Snappy, zlib or Zstandard, with Sereal's options (`compress`, `compress_threshold`, `compress_level`), through the system's libraries; see ["COMPRESSION" in Steriol::Encoder](https://metacpan.org/pod/Steriol::Encoder#compression).

The format is specified in [Steriol::Spec](https://metacpan.org/pod/Steriol::Spec). [Steriol::Encoder](https://metacpan.org/pod/Steriol::Encoder) and [Steriol::Decoder](https://metacpan.org/pod/Steriol::Decoder) use the XS backend when it was built, else the pure-Perl reference implementation; both give the same results.

# COMPATIBILITY

Every later Steriol decoder reads every earlier protocol version; a later encoder may write a newer one. So upgrade the readers first, then the writers.

What changed, and what is not there yet but comes soon (its "Not yet, coming soon" list): see *Changes*.

# SEREAL DOCUMENTS

Steriol also writes and reads Sereal documents, as an independent conforming implementation of the Sereal format, which the Sereal Specification and Format License allows (its sections 1 and 4). With `format => 'sereal'` (or ["encode\_sereal"](#encode-sereal)) the encoder writes Sereal protocol 7, byte for byte what Sereal::Encoder 7.012 writes with the same options: Sereal's magic, no page byte, a Math::BigInt as an object, a regexp as an object of class Regexp, FREEZE called with `"Sereal"`, and Sereal's choice between the string and the number of a scalar that has both. The decoders read Sereal documents of protocols 1 to 7 and return what Sereal::Decoder returns. Sereal's compression (Snappy, zlib, Zstandard) works both ways, with Sereal's options and framing, through the system's libraries (see ["COMPRESSION" in Steriol::Encoder](https://metacpan.org/pod/Steriol::Encoder#compression)). Keyed checksums are not supported yet: such a document is an error naming its type. A Sereal document carries Perl data only: the rud1 page and third-party pages are Steriol's.

# FUNCTIONS

Nothing is exported by default.

## encode\_steriol

```perl
my $doc = encode_steriol($data);
my $doc = encode_steriol($data, \%encoder_options);
```

## decode\_steriol

```perl
my $data = decode_steriol($doc);
my $data = decode_steriol($doc, \%decoder_options);
```

## looks\_like\_steriol

```perl
if (looks_like_steriol($blob)) { ... }
```

The protocol version (1) when `$blob` starts like a raw Steriol document, else the empty string.

## encode\_sereal

```perl
my $doc = encode_sereal($data);
my $doc = encode_sereal($data, \%encoder_options);
```

A Sereal document: `encode_steriol` with `format => 'sereal'` (see ["SEREAL DOCUMENTS"](#sereal-documents)).

## looks\_like\_sereal

```perl
if (looks_like_sereal($blob)) { ... }
```

The Sereal protocol version (1 to 7) when `$blob` starts like a raw Sereal document, else the empty string.

# THE PERL MAPPING

- **Integers**

  A number Perl holds as an integer (IV or UV) is written as an integer; a Math::BigInt as an integer of any size. Integers decode as native integers when they fit, else as Math::BigInt (see ["32-BIT PERLS"](#32-bit-perls) for a perl whose integers have 32 bits). A scalar that is both a string and a number (a string used as a number, a number used as a string, a dualvar) is written as its integer when the string is exactly that signed integer's decimal text (`"42"` with 42), else as its string, as Sereal writes them.

- **Rationals**

  On the Perl page a Math::BigRat is an object like any other class (the Perl page keeps to Sereal's tags). On the rud1 page it is written as a RATIONAL, or as an integer when its denominator is 1, and decodes as a Math::BigRat.

- **Floats**

  A number Perl holds only as a float (NV) is written as a DOUBLE and decodes as one, infinities and NaN included on the Perl page, and `-0.0` with its sign.

- **Booleans**

  The builtin booleans (`!!1`, `!!0`, `builtin::true`) are written as YES and NO and decode as builtin booleans.

- **Strings**

  A string with the UTF-8 flag is STR\_UTF8, validated strictly; any other string is BINARY.

- **References**

  Array, hash and scalar references, references to references, shared references (REFP), aliases (ALIAS), weak references, cycles and blessed objects are kept. Regexps keep their pattern and flags; v-strings keep their spelling. Code references and globs are refused.

# 32-BIT PERLS

On a perl whose integers (IV, UV) have 32 bits (`$Config{ivsize}` is 4) Steriol builds and works as everywhere else, and a document means the same. An integer item that does not fit the native integers but fits 64 bits decodes as a [Steriol::Int](https://metacpan.org/pod/Steriol::Int), an exact [Math::BigInt](https://metacpan.org/pod/Math::BigInt), in Steriol and Sereal documents alike. A Steriol::Int encodes as the plain integer, also under `format => 'sereal'` (where a Math::BigInt of your own stays an object, as Sereal writes it), so a document from a 64-bit perl decodes there and encodes back to the same bytes. Beyond 64 bits an integer is a Math::BigInt, as on any perl. The u64 and i64 elements of a [Steriol::Packed](https://metacpan.org/pod/Steriol::Packed) are read and written as two 32-bit halves, without `pack`'s `Q`, which such a perl lacks.

# THE RUD1 PAGE

With `plugin => 'rud1'` the encoder writes rud1 values. rud1 is value-semantic, so the page has no references: shared data is written once per use, and a cycle, a scalar reference or a weak reference is an error. Plain hashes become records with their keys sorted; hashes tied to [Steriol::Hash::Ordered](https://metacpan.org/pod/Steriol::Hash::Ordered) keep their order. Perl strings are rud1 strings (`str`); [Steriol::Bytes](https://metacpan.org/pod/Steriol::Bytes) objects are `bytes`. A Perl float becomes rud1's `f64` typed value holding its exact rational, and decodes back to the same float; a Perl `-0.0` has no rational and is written as a DOUBLE, with its sign (a rud1 reader reads it as 0). [Steriol::Exact](https://metacpan.org/pod/Steriol::Exact), [Steriol::Typed](https://metacpan.org/pod/Steriol::Typed), [Steriol::State](https://metacpan.org/pod/Steriol::State) and [Steriol::Packed](https://metacpan.org/pod/Steriol::Packed) carry rud1's exact numbers, typed values, states and packed arrays. Anything else is refused with an error naming where it is in the data.

# INSPIRED BY SEREAL

Steriol stands on the shoulders of [Sereal](https://metacpan.org/pod/Sereal), the binary serialization format created at Booking.com by Yves Orton and Steffen Mueller, with contributions from many Sereal contributors. Its tag layout, the varint and zigzag encodings, the track flag with REFP, ALIAS and COPY, the header with its user-metadata suffix, and the encoder and decoder option names all come from Sereal's specification (protocol 7.00), used under its licence. Thanks to Yves, Steffen and everyone who built Sereal.

Steriol keeps Sereal's design for Perl data and adds: pages, so a document is written for one plugin (Perl, rud1 or a registered third party); integers of any size; strict UTF-8 in both directions; and the rud1 page's rationals, exact numbers, typed values, states and packed arrays. A Steriol document is not a Sereal document: Steriol has its own name and its own magic, `=\xF3tl` (for Sereal's own documents see ["SEREAL DOCUMENTS"](#sereal-documents)).

Steriol is an independent project. It is not Sereal, and it is not maintained or endorsed by the Sereal project or its authors. Bugs in Steriol are Steriol's. [Steriol::Spec](https://metacpan.org/pod/Steriol::Spec) lists every difference from Sereal 7.00.

# HOW IT WAS MADE

Steriol was written with AI tools: Claude (Anthropic), working through Claude Code as the coding agent, wrote most of the code, the tests and the documentation. The author designed it, directed the work and reviewed the results.

# RUD1

rud1 is a mostly functional programming language with exact numbers; see [https://rud1-lang.org](https://rud1-lang.org). Steriol is the way rud1 values travel between rud1 programs, and between rud1 and Perl.

# SEE ALSO

[Steriol::Spec](https://metacpan.org/pod/Steriol::Spec), [Steriol::Encoder](https://metacpan.org/pod/Steriol::Encoder), [Steriol::Decoder](https://metacpan.org/pod/Steriol::Decoder), [Steriol::Plugin](https://metacpan.org/pod/Steriol::Plugin), [Steriol::Exact](https://metacpan.org/pod/Steriol::Exact), [Sereal](https://metacpan.org/pod/Sereal).

# SUPPORT

The source: [https://github.com/isolution-nl/Steriol](https://github.com/isolution-nl/Steriol) (git: [https://github.com/isolution-nl/Steriol.git](https://github.com/isolution-nl/Steriol.git)). Report bugs at [https://github.com/isolution-nl/Steriol/issues](https://github.com/isolution-nl/Steriol/issues); a security problem privately by email, as *SECURITY.md* says.

# AUTHOR

Ruud H.G. van Tol \<druud@cpan.org\>

# COPYRIGHT AND LICENSE

Copyright (c) 2026 Ruud H.G. van Tol.

The code is released under the MIT License; see the *LICENSE* file in this distribution. The specification in [Steriol::Spec](https://metacpan.org/pod/Steriol::Spec) is a modified version of the Sereal specification and is distributed under the Sereal Specification and Format License 1.0; see *LICENSE.Sereal-specification*.
