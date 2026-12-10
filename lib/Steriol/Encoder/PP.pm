package Steriol::Encoder::PP;

use v5.36;
no warnings qw(recursion experimental::builtin);
use B ();
use Carp ();
use POSIX ();
use Scalar::Util qw(blessed reftype refaddr isweak);
use overload ();
use Math::BigInt ();
use Math::BigRat ();
use Steriol::Registry qw(:all);
use Steriol::Writer;

our $VERSION = '0.001';
$Carp::Internal{ +__PACKAGE__ }++;

my %OPTION = map { $_ => 1 } qw(
    plugin croak_on_bless refuse_objects no_bless_objects freeze_callbacks
    max_recursion_depth canonical no_shared_hashkeys sort_keys canonical_refs
    dedupe_strings aliased_dedupe_strings undef_unknown stringify_unknown warn_unknown
    threads
);

# The immortals: a reference to one of them is written as such.
my $UNDEF_ADDR = refaddr(\undef);
my $YES_ADDR   = refaddr(\!!1);
my $NO_ADDR    = refaddr(\!!0);

sub new ($class, $opt = undef) {
    $opt //= {};
    Carp::croak('Steriol: the options are a hash reference') unless ref $opt eq 'HASH';
    for my $k (sort keys %$opt) {
        Carp::croak("Steriol: unknown encoder option '$k'") unless $OPTION{$k};
    }
    my %self = (max_recursion_depth => 10000, %$opt);
    my $plugin = $self{plugin} // 'perl';
    if ($plugin eq 'perl' || $plugin eq '0') { $self{page} = PAGE_PERL }
    elsif ($plugin eq 'rud1' || $plugin eq '4') { $self{page} = PAGE_RUD1 }
    else {
        require Steriol::Plugin;
        my $p = Steriol::Plugin->by_name($plugin)
            // ($plugin =~ /\A[0-9]+\z/ && !($plugin & PAGE_BITS) ? Steriol::Plugin->by_offset($plugin) : undef)
            // Carp::croak("Steriol: unknown plugin '$plugin'");
        $self{page} = $p->offset;
    }
    Carp::croak('Steriol: max_recursion_depth is a positive whole number')
        unless $self{max_recursion_depth} =~ /\A[1-9][0-9]*\z/;
    Carp::croak('Steriol: undef_unknown and stringify_unknown are mutually exclusive')
        if $self{undef_unknown} && $self{stringify_unknown};
    $self{sort_keys} //= $self{canonical} ? 2 : 0;
    Carp::croak('Steriol: sort_keys is 0, 1, 2 or 3') unless $self{sort_keys} =~ /\A[0-3]\z/;
    $self{warn_unknown} //= 0;
    Carp::croak('Steriol: warn_unknown is an integer') unless $self{warn_unknown} =~ /\A-?[0-9]+\z/;
    Steriol::Registry::check_threads(\%self);
    return bless \%self, $class;
}

sub page ($self) { $self->{page} }

sub encode_to_file ($self, $file, $data, $append = 0) {
    $self = $self->new unless ref $self;
    my $doc = $self->encode($data);
    my $mode = $append ? '>>' : '>';
    open(my $fh, $mode, $file)
        or Carp::croak("Steriol: cannot open '$file' for " . ($append ? 'appending' : 'writing') . ": $!");
    binmode $fh;
    print {$fh} $doc or Carp::croak("Steriol: cannot write to '$file': $!");
    close $fh or Carp::croak("Steriol: cannot close '$file': $!");
    return;
}

sub encode ($self, $data, $header = undef) {
    local $self->{_bits} = 0;
    my $suffix = defined $header ? "\x01" . $self->_body($header) : '';
    my $body   = $self->_body($data);
    return MAGIC . chr(PROTOCOL_VERSION) . chr($self->{page} | $self->{_bits})
        . varint(length $suffix) . $suffix . $body;
}

sub _body ($self, $data) {
    my $page = $self->{page};
    if ($page == PAGE_PERL) {
        my $s = $self->_state;
        _scan($s, $data, undef, 0, 0);
        _emit($s, $data, undef, 0, 0, 0);
        return $s->{buf};
    }
    if ($page == PAGE_RUD1) {
        my $s = $self->_state;
        _r_emit($s, $data, 0, 0);
        return $s->{buf};
    }
    my $w = Steriol::Writer->new;
    $w->page_bits($self->{_bits});
    Steriol::Plugin->by_offset($page)->encode_body($w, $data);
    $self->{_bits} = $w->page_bits;
    return $w->buffer;
}

sub _state ($self) {
    return {
        o       => $self,
        buf     => '',
        count   => {},    # address => occurrences
        strong  => {},    # address => strong references
        off     => {},    # address => offset of its first, tracked, tag
        frozen  => {},    # address => [ FREEZE results ]
        thawing => {},    # address => 1 while its FREEZE results are written
        keys    => {},    # hash key => offset of its string tag
        classes => {},    # class name => offset of its string tag
        path    => [],
        maxd    => $self->{max_recursion_depth},
    };
}

sub _where ($s) { '$data' . join('', @{ $s->{path} }) }

sub _fail ($s, $msg) { Carp::croak("Steriol: $msg at " . _where($s)) }

sub _depth ($s, $depth) {
    _fail($s, "nesting deeper than max_recursion_depth ($s->{maxd})") if $depth > $s->{maxd};
    return;
}

sub _pos ($s) { length($s->{buf}) + 1 }    # the offset the next tag will have

# --- the Perl page: pass 1, counting --------------------------------------

sub _hash_entries ($h) {
    if (my $t = tied %$h) {
        if (ref $t eq 'Steriol::Hash::Ordered') {
            return map { [ $_, $t->{v}{$_}, refaddr(\$t->{v}{$_}), isweak($t->{v}{$_}) ] } $t->keys_in_order;
        }
        return map { [ $_, $h->{$_}, undef, 0 ] } keys %$h;
    }
    return map { [ $_, $h->{$_}, refaddr(\$h->{$_}), isweak($h->{$_}) ] } keys %$h;
}

# The hash entries in the order of sort_keys: 0 as stored, 1 by the length
# of the key's bytes (UTF-8 for a text key), then its bytes, then text after
# bytes; 2 in Perl's cmp order; 3 in reverse cmp order. Ordered hashes keep
# their order.
sub _sorted_entries ($s, $h) {
    my @e = _hash_entries($h);
    my $t = tied %$h;
    my $sk = $s->{o}{sort_keys};
    return @e if !$sk || (ref $t && ref $t eq 'Steriol::Hash::Ordered');
    return sort { $a->[0] cmp $b->[0] } @e if $sk == 2;
    return sort { $b->[0] cmp $a->[0] } @e if $sk == 3;
    return map { $_->[1] }
        sort { length($a->[0]) <=> length($b->[0]) || $a->[0] cmp $b->[0] || $a->[2] <=> $b->[2] }
        map { my $k = $_->[0]; my $u = utf8::is_utf8($k) ? 1 : 0; utf8::encode($k) if $u; [ $k, $_, $u ] } @e;
}

# A plain string value: what _emit_scalar writes as a string.
sub _plain_string ($v) {
    return 0 if !defined $v || ref $v || builtin::is_bool($v);
    my $rt = ref \$v;
    return 0 if $rt eq 'GLOB' || $rt eq 'VSTRING';
    return !builtin::created_as_number($v);
}

sub _array_entries ($a) {
    if (tied @$a) {
        return map { [ $a->[$_], undef, 0 ] } 0 .. $#$a;
    }
    return map { exists $a->[$_] ? [ $a->[$_], refaddr(\$a->[$_]), isweak($a->[$_]) ] : [ undef, undef, 0 ] }
        0 .. $#$a;
}

# The classes written as values, not as objects: Math::BigInt on both
# pages; Math::BigRat on the rud1 page only (the Perl page keeps to
# Sereal's tags, so there a Math::BigRat is an object like any other).
sub _is_value_class ($v, $rud1 = 0) {
    return $v->isa('Math::BigInt') && !$v->isa('Math::BigFloat') || $rud1 && $v->isa('Math::BigRat');
}

sub _scan ($s, $v, $slot, $weak, $depth) {
    _depth($s, $depth + (ref $v ? 1 : 0));
    if (defined $slot) {
        return if $s->{count}{$slot}++;
        if ($s->{o}{aliased_dedupe_strings} && !ref $v && _plain_string($v) && length($v) > 3) {
            $s->{scount}{ (utf8::is_utf8($v) ? 'u' : 'b') . $v }++;
            return;
        }
    }
    return unless ref $v;
    my $ra = refaddr $v;
    $s->{strong}{$ra}++ unless $weak;
    return if $s->{count}{$ra}++;
    my $class = blessed $v;
    if (defined $class) {
        return if _is_value_class($v) || re::is_regexp($v);
        _fail($s, "found an object of class '$class' and croak_on_bless is set")
            if $s->{o}{croak_on_bless};
        _fail($s, "found an object of class '$class' and refuse_objects is set")
            if $s->{o}{refuse_objects};
        if ($s->{o}{freeze_callbacks} && !$s->{o}{no_bless_objects} && $v->can('FREEZE')) {
            my @r = $v->FREEZE('Steriol');
            my $frozen = \@r;
            $s->{frozen}{$ra} = $frozen;
            push @{ $s->{path} }, "->FREEZE";
            _scan($s, $frozen, undef, 0, $depth + 1);
            pop @{ $s->{path} };
            return;
        }
    }
    my $type = reftype $v;
    if ($type eq 'ARRAY') {
        my @e = _array_entries($v);
        for my $i (0 .. $#e) {
            push @{ $s->{path} }, "->[$i]";
            _scan($s, @{ $e[$i] }, $depth + 1);
            pop @{ $s->{path} };
        }
    }
    elsif ($type eq 'HASH') {
        for my $e (_hash_entries($v)) {
            push @{ $s->{path} }, "->{$e->[0]}";
            _scan($s, @$e[ 1 .. 3 ], $depth + 1);
            pop @{ $s->{path} };
        }
    }
    elsif ($type eq 'SCALAR' || $type eq 'REF' || $type eq 'VSTRING') {
        push @{ $s->{path} }, '->$*';
        _scan($s, $$v, undef, isweak($$v), $depth + 1);
        pop @{ $s->{path} };
    }
    return;
}

# --- the Perl page: pass 2, writing ---------------------------------------

sub _emit ($s, $v, $slot, $in_slot, $weak, $depth) {
    if (defined $slot && $s->{count}{$slot} > 1) {
        if (defined(my $o = $s->{off}{$slot})) {
            _fail($s, 'internal: an alias outside an array or hash') unless $in_slot;
            $s->{buf} .= chr(ALIAS) . varint($o);
            return;
        }
        my $at = length $s->{buf};
        $s->{off}{$slot} = $at + 1;
        _emit_value($s, $v, $weak, $depth);
        vec($s->{buf}, $at, 8) |= TRACK_FLAG;
        return;
    }
    if (defined $slot && $s->{o}{aliased_dedupe_strings} && !ref $v && _plain_string($v) && length($v) > 3) {
        my $id = (utf8::is_utf8($v) ? 'u' : 'b') . $v;
        if ($s->{scount}{$id} > 1) {
            if (defined(my $o = $s->{soff}{$id})) {
                $s->{buf} .= chr(ALIAS) . varint($o);
                return;
            }
            my $at = length $s->{buf};
            $s->{soff}{$id} = $at + 1;
            _emit_string($s, $v);
            vec($s->{buf}, $at, 8) |= TRACK_FLAG;
            return;
        }
    }
    _emit_value($s, $v, $weak, $depth);
    return;
}

# A value that has no form on the Perl page (code, globs, I/O handles and
# the like): an error, or undef or a string by undef_unknown and
# stringify_unknown, with a warning by warn_unknown.
sub _unknown ($s, $v, $what) {
    my $o = $s->{o};
    _fail($s, "cannot encode $what") unless $o->{undef_unknown} || $o->{stringify_unknown};
    my $w = $o->{warn_unknown};
    if ($w && !($w < 0 && blessed($v) && overload::Method($v, '""'))) {
        Carp::carp("Steriol: cannot encode $what at " . _where($s) . ', written as '
            . ($o->{undef_unknown} ? 'undef' : 'a string'));
    }
    if ($o->{undef_unknown}) { $s->{buf} .= chr(UNDEF); return }
    _emit_string($s, "$v");
    return;
}

my %KNOWN_REF = map { $_ => 1 } qw(ARRAY HASH SCALAR REF VSTRING);

sub _emit_value ($s, $v, $weak, $depth) {
    return _emit_scalar($s, $v) unless ref $v;
    my $ra    = refaddr $v;
    my $class = blessed $v;
    if (defined $class && _is_value_class($v)) {
        _fail($s, "a weak reference to a $class value cannot stay weak") if $weak;
        return _emit_big($s, $v);
    }
    if (defined $class && re::is_regexp($v)) {
        _fail($s, 'a weak reference to a regexp cannot stay weak') if $weak;
        _emit_class($s, OBJECT, OBJECTV, $class) if $class ne 'Regexp' && !$s->{o}{no_bless_objects};
        my ($pat, $mods) = re::regexp_pattern($v);
        $s->{buf} .= chr(REGEXP);
        _emit_string($s, $pat);
        _emit_string($s, $mods);
        return;
    }
    if (($s->{o}{undef_unknown} || $s->{o}{stringify_unknown}) && !$KNOWN_REF{ reftype $v }
        && !(defined $class && !$s->{o}{no_bless_objects} && $s->{frozen}{$ra})) {
        return _unknown($s, $v, 'a ' . reftype($v) . ' reference');
    }
    if ($weak) {
        _fail($s, 'a weak reference to data that nothing in the data holds strongly: it would decode as undef')
            unless $s->{strong}{$ra};
        $s->{buf} .= chr(WEAKEN);
    }
    if ($s->{count}{$ra} > 1 && defined(my $o = $s->{off}{$ra})) {
        _fail($s, 'a FREEZE result refers back to its own object') if $s->{thawing}{$ra};
        $s->{buf} .= chr(REFP) . varint($o);
        return;
    }
    my $repeated = $s->{count}{$ra} > 1;
    if (defined $class && !$s->{o}{no_bless_objects}) {
        if (my $frozen = $s->{frozen}{$ra}) {
            my $at = length $s->{buf};
            $s->{off}{$ra} = $at + 1 if $repeated;
            _emit_class($s, OBJECT_FREEZE, OBJECTV_FREEZE, $class);
            vec($s->{buf}, $at, 8) |= TRACK_FLAG if $repeated;
            local $s->{thawing}{$ra} = 1;
            push @{ $s->{path} }, '->FREEZE';
            _emit_ref($s, $frozen, refaddr($frozen), 0, $depth + 1);
            pop @{ $s->{path} };
            return;
        }
        _emit_class($s, OBJECT, OBJECTV, $class);
    }
    _emit_ref($s, $v, $ra, $repeated, $depth);
    return;
}

sub _emit_ref ($s, $v, $ra, $repeated, $depth) {
    my $type = reftype $v;
    if ($type eq 'ARRAY') {
        my @e = _array_entries($v);
        if ($repeated) {
            $s->{buf} .= chr(REFN);
            $s->{off}{$ra} = _pos($s);
            $s->{buf} .= chr(ARRAY | TRACK_FLAG) . varint(scalar @e);
        }
        elsif (@e < 16 && !$s->{o}{canonical_refs}) { $s->{buf} .= chr(ARRAYREF_0 + @e) }
        else            { $s->{buf} .= chr(REFN) . chr(ARRAY) . varint(scalar @e) }
        for my $i (0 .. $#e) {
            push @{ $s->{path} }, "->[$i]";
            _emit($s, $e[$i][0], $e[$i][1], 1, $e[$i][2], $depth + 1);
            pop @{ $s->{path} };
        }
        return;
    }
    if ($type eq 'HASH') {
        my @e = _sorted_entries($s, $v);
        if ($repeated) {
            $s->{buf} .= chr(REFN);
            $s->{off}{$ra} = _pos($s);
            $s->{buf} .= chr(HASH | TRACK_FLAG) . varint(scalar @e);
        }
        elsif (@e < 16 && !$s->{o}{canonical_refs}) { $s->{buf} .= chr(HASHREF_0 + @e) }
        else            { $s->{buf} .= chr(REFN) . chr(HASH) . varint(scalar @e) }
        for my $e (@e) {
            push @{ $s->{path} }, "->{$e->[0]}";
            _emit_key($s, $e->[0]);
            _emit($s, $e->[1], $e->[2], 1, $e->[3], $depth + 1);
            pop @{ $s->{path} };
        }
        return;
    }
    if ($type eq 'SCALAR' || $type eq 'REF' || $type eq 'VSTRING') {
        $s->{buf} .= chr(REFN);
        if    ($ra == $UNDEF_ADDR) { $s->{buf} .= chr(CANONICAL_UNDEF); return }
        elsif ($ra == $YES_ADDR)   { $s->{buf} .= chr(TRUE);            return }
        elsif ($ra == $NO_ADDR)    { $s->{buf} .= chr(FALSE);           return }
        my $at = length $s->{buf};
        $s->{off}{$ra} = $at + 1 if $repeated;
        push @{ $s->{path} }, '->$*';
        _emit_value($s, $$v, isweak($$v), $depth + 1);
        pop @{ $s->{path} };
        vec($s->{buf}, $at, 8) |= TRACK_FLAG if $repeated;
        return;
    }
    _fail($s, "cannot encode a $type reference");
}

sub _emit_class ($s, $tag, $vtag, $class) {
    if (defined(my $o = $s->{classes}{$class})) {
        $s->{buf} .= chr($vtag) . varint($o);
        return;
    }
    $s->{buf} .= chr($tag);
    $s->{classes}{$class} = _pos($s);
    _emit_string($s, $class);
    return;
}

sub _emit_key ($s, $k) {
    my $id = (utf8::is_utf8($k) ? 'u' : 'b') . $k;
    if (!$s->{o}{no_shared_hashkeys} && length($k) > 3) {
        if (defined(my $o = $s->{keys}{$id})) {
            $s->{buf} .= chr(COPY) . varint($o);
            return;
        }
        $s->{keys}{$id} = _pos($s);
    }
    _emit_string($s, $k);
    return;
}

sub _emit_string ($s, $str) {
    if (utf8::is_utf8($str)) {
        _fail($s, 'a string with a surrogate or a code point above U+10FFFF is not UTF-8')
            if $str =~ /[\x{D800}-\x{DFFF}]|[^\x{0}-\x{10FFFF}]/;
        utf8::encode($str);
        $s->{buf} .= chr(STR_UTF8) . varint(length $str) . $str;
        return;
    }
    my $n = length $str;
    $s->{buf} .= $n < 32 ? chr(SHORT_BINARY_0 + $n) . $str : chr(BINARY) . varint($n) . $str;
    return;
}

sub _iv_flags ($v) { B::svref_2object(\$v)->FLAGS }

sub _emit_int ($s, $n) {
    if ($n >= 0) {
        $s->{buf} .= $n < 16 ? chr($n) : chr(VARINT) . varint($n);
    }
    else {
        $s->{buf} .= $n >= -16 ? chr(32 + $n) : chr(NEG_VARINT) . varint(~$n + 1);
    }
    return;
}

sub _emit_bigint ($s, $n) {
    return _emit_int($s, 0 + $n->bstr) if $n->bcmp(~0) <= 0 && $n->bcmp(-(~0 >> 1) - 1) >= 0;
    $s->{buf} .= $n->is_neg ? chr(NEG_VARINT) . varint($n->copy->babs) : chr(VARINT) . varint($n);
    return;
}

sub _emit_big ($s, $v) {
    my $class = ref $v;
    if ($v->is_nan) { $s->{buf} .= chr(DOUBLE) . pack('d<', 9**9**9 / 9**9**9); return }
    if ($v->is_inf) { $s->{buf} .= chr(DOUBLE) . pack('d<', $v->is_neg ? -9**9**9 : 9**9**9); return }
    if ($v->isa('Math::BigRat')) {
        return _emit_bigint($s, $v->numerator) if $v->is_int;
        $s->{buf} .= chr(R_RATIONAL);
        _emit_bigint($s, $v->numerator);
        _emit_bigint($s, $v->denominator);
        return;
    }
    return _emit_bigint($s, $v);
}

sub _emit_scalar ($s, $v) {
    if (!defined $v) { $s->{buf} .= chr(UNDEF); return }
    if (builtin::is_bool($v)) { $s->{buf} .= chr($v ? YES : NO); return }
    my $rt = ref \$v;
    return _unknown($s, $v, 'a glob') if $rt eq 'GLOB';
    if ($rt eq 'VSTRING') {
        my $spelling = _vstring_spelling($v);
        my $id = $v =~ /[^\x00-\x7f]/ ? EXT_VSTRING_UTF8 : EXT_VSTRING_BINARY;
        $s->{buf} .= chr(EXTEND) . chr($id) . varint(length $spelling) . $spelling;
        return;
    }
    if (builtin::created_as_number($v)) {
        my $f = _iv_flags($v);
        return _emit_int($s, $v) if $f & B::SVf_IOK;
        $s->{buf} .= chr(DOUBLE) . pack('d<', $v);
        return;
    }
    _emit_value_string($s, $v);
    return;
}

# A string value: a COPY of an equal earlier string under dedupe_strings
# (and aliased_dedupe_strings, where no ALIAS is possible).
sub _emit_value_string ($s, $str) {
    my $o = $s->{o};
    if (($o->{dedupe_strings} || $o->{aliased_dedupe_strings}) && length($str) > 3) {
        my $id = (utf8::is_utf8($str) ? 'u' : 'b') . $str;
        if (defined(my $off = $s->{keys}{$id})) {
            $s->{buf} .= chr(COPY) . varint($off);
            return;
        }
        $s->{keys}{$id} = _pos($s);
    }
    _emit_string($s, $str);
    return;
}

sub _vstring_spelling ($v) {
    my $mg = B::svref_2object(\$v)->MAGIC;
    while ($mg) {
        return $mg->PTR if $mg->TYPE eq 'V';
        $mg = $mg->MOREMAGIC;
    }
    Carp::croak('Steriol: internal: a v-string without its spelling');
}

# --- the rud1 page -------------------------------------------------------

sub _r_fail ($s, $what) {
    _fail($s, "the rud1 page has no form for $what");
}

sub _r_emit ($s, $v, $depth, $weak) {
    _depth($s, $depth + (ref $v ? 1 : 0));
    if (!ref $v) {
        if (!defined $v) { $s->{buf} .= chr(UNDEF); return }
        if (builtin::is_bool($v)) { $s->{buf} .= chr($v ? YES : NO); return }
        my $rt = ref \$v;
        _r_fail($s, 'a glob') if $rt eq 'GLOB';
        _r_fail($s, 'a v-string') if $rt eq 'VSTRING';
        if (builtin::created_as_number($v)) {
            return _emit_int($s, $v) if _iv_flags($v) & B::SVf_IOK;
            return _r_float($s, $v);
        }
        utf8::upgrade($v);
        return _emit_value_string($s, $v);
    }
    _r_fail($s, 'a weak reference') if $weak;
    my $ra = refaddr $v;
    _r_fail($s, 'a cycle: rud1 values are trees of values') if $s->{onstack}{$ra};
    local $s->{onstack}{$ra} = 1;
    my $class = blessed $v;
    if (defined $class) {
        if (_is_value_class($v, 1)) {
            if ($v->is_nan) { _r_fail($s, 'NaN') }
            if ($v->is_inf) { $s->{buf} .= chr($v->is_neg ? R_NEG_INF : R_POS_INF); return }
            return _emit_big($s, $v);
        }
        if ($class eq 'Steriol::Exact') {
            my @a = $v->args;
            $s->{buf} .= chr(R_EXACT) . varint($v->op_id) . varint(scalar @a);
            for my $i (0 .. $#a) {
                push @{ $s->{path} }, "->args($i)";
                _r_emit($s, $a[$i], $depth + 1, 0);
                pop @{ $s->{path} };
            }
            return;
        }
        if ($class eq 'Steriol::Typed') {
            $s->{buf} .= chr(R_TYPED);
            _r_str($s, $v->type);
            push @{ $s->{path} }, '->value';
            _r_emit($s, $v->value, $depth + 1, 0);
            pop @{ $s->{path} };
            return;
        }
        if ($class eq 'Steriol::State') {
            $s->{buf} .= chr(R_STATE);
            _r_str($s, $v->name);
            if (my $o = $v->origin) {
                $s->{buf} .= chr(ARRAYREF_0 + 3);
                _r_str($s, $o->[0]);
                _emit_int($s, 0 + $o->[1]);
                _emit_int($s, 0 + $o->[2]);
            }
            else { $s->{buf} .= chr(UNDEF) }
            defined $v->message_id ? _r_str($s, $v->message_id) : ($s->{buf} .= chr(UNDEF));
            push @{ $s->{path} }, '->data';
            _r_emit($s, $v->data, $depth + 1, 0);
            pop @{ $s->{path} };
            return;
        }
        if ($class eq 'Steriol::Packed') {
            $s->{buf} .= chr(R_PACKED);
            _r_str($s, $v->type);
            $s->{buf} .= varint($v->count) . $v->bytes;
            return;
        }
        if ($class eq 'Steriol::Bytes') {
            _emit_value_string($s, $v->bytes);
            return;
        }
        if ($class eq 'Steriol::Sint') {
            $s->{buf} .= chr(ZIGZAG) . zigzag($v->value);
            return;
        }
        _r_fail($s, "an object of class '$class'");
    }
    my $type = reftype $v;
    if ($type eq 'ARRAY') {
        my @e = _array_entries($v);
        $s->{buf} .= @e < 16 ? chr(ARRAYREF_0 + @e) : chr(ARRAY) . varint(scalar @e);
        for my $i (0 .. $#e) {
            push @{ $s->{path} }, "->[$i]";
            _r_emit($s, $e[$i][0], $depth + 1, $e[$i][2]);
            pop @{ $s->{path} };
        }
        return;
    }
    if ($type eq 'HASH') {
        my @e = _hash_entries($v);
        my $t = tied %$v;
        @e = sort { $a->[0] cmp $b->[0] } @e unless ref $t && ref $t eq 'Steriol::Hash::Ordered';
        $s->{buf} .= @e < 16 ? chr(HASHREF_0 + @e) : chr(HASH) . varint(scalar @e);
        for my $e (@e) {
            push @{ $s->{path} }, "->{$e->[0]}";
            my $k = $e->[0];
            utf8::upgrade($k);
            _emit_key($s, $k);
            _r_emit($s, $e->[1], $depth + 1, $e->[3]);
            pop @{ $s->{path} };
        }
        return;
    }
    _r_fail($s, lc($type) eq 'scalar' || $type eq 'REF' ? 'a scalar reference: rud1 has no references' : "a $type reference");
}

sub _r_str ($s, $str) {
    utf8::upgrade($str);
    _emit_string($s, $str);
    return;
}

# A finite double as rud1's typed f64: its exact rational.
sub _r_float ($s, $x) {
    _r_fail($s, 'NaN') if $x != $x;
    if ($x == 9**9**9)  { $s->{buf} .= chr(R_POS_INF); return }
    if ($x == -9**9**9) { $s->{buf} .= chr(R_NEG_INF); return }
    if ($x == 0 && sprintf('%g', $x) eq '-0') {
        Carp::carp('Steriol: rud1 has one zero: the f64 -0.0 is written as 0, without its sign, at ' . _where($s));
        $x = 0.0;
    }
    $s->{buf} .= chr(R_TYPED);
    _r_str($s, 'f64');
    return _emit_big($s, _exact_of_double($x));
}

sub _exact_of_double ($x) {
    return Math::BigRat->bzero if $x == 0;
    my ($m, $e) = POSIX::frexp($x);    # x = m * 2**e, 0.5 <= |m| < 1
    my $mant = Math::BigInt->new(sprintf('%.0f', $m * 2**53));
    $e -= 53;
    return Math::BigRat->new($mant->blsft($e)) if $e >= 0;
    return Math::BigRat->new($mant, Math::BigInt->new(2)->bpow(-$e));
}

1;

__END__

=encoding utf8

=head1 NAME

Steriol::Encoder::PP - the pure-Perl reference encoder of Steriol

=head1 SYNOPSIS

    use Steriol::Encoder::PP;

    my $enc = Steriol::Encoder::PP->new({ canonical => 1 });
    my $doc = $enc->encode($data);

=head1 DESCRIPTION

The reference implementation behind L<Steriol::Encoder>: every rule of
L<Steriol::Spec> as plain Perl, written to be read. L<Steriol::Encoder>
uses it when no XS backend is loaded, or when C<STERIOL_PP=1> is set in
the environment. Its interface and its output are those of
L<Steriol::Encoder>; see there for the options.

=head1 METHODS

=head2 new

    my $enc = Steriol::Encoder::PP->new(\%options);

=head2 encode

    my $doc = $enc->encode($data);
    my $doc = $enc->encode($data, $header_data);

=head2 page

The page offset the encoder writes: 0 (Perl), 1 (rud1) or a registered
L<Steriol::Plugin>'s.

=head1 SEE ALSO

L<Steriol::Encoder>, L<Steriol::Decoder::PP>, L<Steriol::Spec>.

=head1 AUTHOR

Ruud H.G. van Tol E<lt>druid62@isolution.nlE<gt>

=head1 COPYRIGHT AND LICENSE

Copyright (c) 2026 Ruud H.G. van Tol. Released under the MIT License; see
the F<LICENSE> file in this distribution.

=cut
