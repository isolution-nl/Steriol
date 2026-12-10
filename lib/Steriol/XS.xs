/* SPDX-License-Identifier: MIT */
/*
 * XS.xs - the C backend of Steriol's encoder and decoder.
 *
 * Copyright (c) 2026 Ruud H.G. van Tol. Released under the MIT License.
 *
 * Written from the Steriol specification (Steriol::Spec) and the pure-Perl
 * reference implementation (Steriol::Encoder::PP, Steriol::Decoder::PP).
 *
 * The C code does the common work: integers, floats, strings, arrays,
 * hashes, references, shared and cyclic structure, weak references and
 * objects on the Perl page; integers, sints, strings, bytes, lists,
 * records, infinities and f64 values on the rud1 page. Whatever it does
 * not do itself (FREEZE/THAW, regexps, v-strings, big integers, the rud1
 * page's exact numbers, states and packed arrays, third-party plugins,
 * tied containers other than Steriol::Hash::Ordered) it hands to the
 * reference implementation, which then does the whole document. So does
 * every error: the C code stops, frees what it built, and the reference
 * implementation reads or writes the same input again, which gives the
 * error message and offset exactly as documented. Results are the same
 * either way; only speed differs.
 *
 * Only the interpreter thread touches Perl values. Worker threads (see
 * steriol_core.h) only check the UTF-8 of large strings when decoding.
 */
#define PERL_NO_GET_CONTEXT
#include "EXTERN.h"
#include "perl.h"
#include "XSUB.h"

#include "steriol_core.h"

/* ------------------------------------------------------------------ */
/* Tags                                                               */
/* ------------------------------------------------------------------ */

#define T_VARINT        0x20
#define T_ZIGZAG        0x21
#define T_FLOAT         0x22
#define T_DOUBLE        0x23
#define T_UNDEF         0x25
#define T_BINARY        0x26
#define T_STR_UTF8      0x27
#define T_REFN          0x28
#define T_REFP          0x29
#define T_HASH          0x2a
#define T_ARRAY         0x2b
#define T_OBJECT        0x2c
#define T_OBJECTV       0x2d
#define T_ALIAS         0x2e
#define T_COPY          0x2f
#define T_WEAKEN        0x30
#define T_NO            0x34
#define T_YES           0x35
#define T_CANON_UNDEF   0x39
#define T_FALSE         0x3a
#define T_TRUE          0x3b
#define T_NEG_VARINT    0x3c
#define T_EXTEND        0x3e
#define T_PAD           0x3f
#define T_ARRAYREF_0    0x40
#define T_HASHREF_0     0x50
#define T_SHORT_BINARY  0x60
#define T_TRACK         0x80

#define R_EXACT         0x2c
#define R_TYPED         0x2d
#define R_POS_INF       0x32
#define R_NEG_INF       0x33

#define PAGE_PERL       0x00
#define PAGE_RUD1       0x04

/* results of the walkers */
#define ST_OK     0
#define ST_ERROR  1    /* the input is wrong: the reference code says how */
#define ST_HANDOFF 2   /* the C code does not do this: the reference code does */

/* recursion beyond this hands off to the reference code (the C stack) */
#define HARD_DEPTH 2000

static IV stat_enc_handoff, stat_enc_error, stat_dec_handoff, stat_dec_error;

static int
resolve_threads(pTHX_ SV *t)
{
    if (!t || !SvOK(t)) return stl_ncpu();
    if (SvPOK(t) && SvCUR(t) == 4 && memEQ(SvPVX(t), "auto", 4)) {
        return stl_ncpu();
    }
    {
        IV n = SvIV(t);
        if (n < 1) return 1;
        if (n > STL_MAX_THREADS) n = STL_MAX_THREADS;
        return (int)n;
    }
}

static IV
opt_iv(pTHX_ HV *hv, const char *k, IV dflt)
{
    SV **svp = hv_fetch(hv, k, (I32)strlen(k), 0);
    if (!svp || !SvOK(*svp)) return dflt;
    return SvIV(*svp);
}

static int
opt_true(pTHX_ HV *hv, const char *k)
{
    SV **svp = hv_fetch(hv, k, (I32)strlen(k), 0);
    return svp && SvTRUE(*svp);
}

/* ================================================================== */
/* Encoder                                                            */
/* ================================================================== */

typedef struct {
    U32 magic;
    int page, sort_keys, canonical_refs, no_shared_hashkeys, dedupe, aliased;
    int croak_on_bless, refuse_objects, no_bless, freeze_cb;
    int undef_unknown, stringify_unknown, threads;
    IV  maxd;
} enc_opt;

#define ENC_MAGIC 0x53e1c0deU
#define DEC_MAGIC 0x53e1dec0U

typedef struct {
    SV     *sv;
    char   *p;
    STRLEN  len, cap;
} obuf;

/* class facts, cached per stash for one call */
#define CI_DONE     1
#define CI_VALUE    2    /* Math::BigInt (both pages), Math::BigRat (rud1) */
#define CI_FREEZE   4
#define CI_BYTES    8
#define CI_SINT     16
#define CI_RUD1_OBJ 32   /* Steriol::Exact, ::Typed, ::State, ::Packed */

typedef struct {
    const enc_opt *o;
    obuf      ob;
    STRLEN    base;       /* where the body starts in ob */
    stl_map   refs;       /* address => count (a), strong (b), offset (c); rud1: on stack (d) */
    stl_map   cinfo;      /* stash => class facts (a), class offset (c) */
    stl_smap  strs;       /* key and string table: offsets of earlier strings */
    char     *scratch;    /* for upgrading Latin-1 to UTF-8 */
    STRLEN    scratch_cap;
} enc_t;

static void
enc_free(enc_t *s)
{
    stl_map_free(&s->refs);
    stl_map_free(&s->cinfo);
    stl_smap_free(&s->strs);
    free(s->scratch);
    s->scratch = NULL;
}

static void
enc_free_destructor(pTHX_ void *p)
{
    PERL_UNUSED_CONTEXT;
    enc_free((enc_t *)p);
}

static void
ob_grow(pTHX_ obuf *b, STRLEN n)
{
    STRLEN want = b->len + n + 1;
    STRLEN nc = b->cap * 2;
    if (nc < want) nc = want + 64;
    b->p = SvGROW(b->sv, nc);
    b->cap = SvLEN(b->sv) - 1;
}

#define NEED(s, n) STMT_START { if ((s)->ob.len + (n) > (s)->ob.cap) ob_grow(aTHX_ &(s)->ob, (n)); } STMT_END
#define PUT(s, c)  ((s)->ob.p[(s)->ob.len++] = (char)(c))
#define POS(s)     ((uint64_t)((s)->ob.len - (s)->base + 1))

static void
put_varint(pTHX_ enc_t *s, uint64_t v)
{
    NEED(s, STL_VARINT_MAX);
    s->ob.len = (char *)stl_varint_put((unsigned char *)s->ob.p + s->ob.len, v) - s->ob.p;
}

static void
put_tag_varint(pTHX_ enc_t *s, int tag, uint64_t v)
{
    NEED(s, 1 + STL_VARINT_MAX);
    PUT(s, tag);
    s->ob.len = (char *)stl_varint_put((unsigned char *)s->ob.p + s->ob.len, v) - s->ob.p;
}

/* Latin-1 to UTF-8, into the scratch buffer. */
static const char *
upgrade(enc_t *s, const char *p, STRLEN n, STRLEN *outlen)
{
    STRLEN i, k = 0;
    if (s->scratch_cap < 2 * n + 1) {
        free(s->scratch);
        s->scratch_cap = 2 * n + 64;
        s->scratch = (char *)malloc(s->scratch_cap);
        if (!s->scratch) { s->scratch_cap = 0; return NULL; }
    }
    for (i = 0; i < n; i++) {
        unsigned char c = (unsigned char)p[i];
        if (c < 0x80) s->scratch[k++] = (char)c;
        else {
            s->scratch[k++] = (char)(0xC0 | (c >> 6));
            s->scratch[k++] = (char)(0x80 | (c & 0x3F));
        }
    }
    *outlen = k;
    return s->scratch;
}

/* A string item: STR_UTF8 for text (checked strictly), else BINARY or
 * SHORT_BINARY_n. */
static int
emit_string(pTHX_ enc_t *s, const char *p, STRLEN n, int utf8)
{
    NEED(s, 1 + STL_VARINT_MAX + n);
    if (utf8) {
        /* Perl's UTF-8 is well formed: only its surrogates and code
         * points above U+10FFFF are no UTF-8 */
        if (!stl_perl_utf8_ok((const unsigned char *)p, n)) return ST_ERROR;
        PUT(s, T_STR_UTF8);
        s->ob.len = (char *)stl_varint_put((unsigned char *)s->ob.p + s->ob.len, n) - s->ob.p;
    }
    else if (n < 32) PUT(s, T_SHORT_BINARY + n);
    else {
        PUT(s, T_BINARY);
        s->ob.len = (char *)stl_varint_put((unsigned char *)s->ob.p + s->ob.len, n) - s->ob.p;
    }
    memcpy(s->ob.p + s->ob.len, p, n);
    s->ob.len += n;
    return ST_OK;
}

/* Whether a string has more than 3 characters. */
STL_INLINE int
over3(const char *p, STRLEN n, int utf8)
{
    if (n <= 3) return 0;
    if (!utf8 || n > 12) return 1;
    return stl_utf8_chars((const unsigned char *)p, n) > 3;
}

/* A string through the string table: a COPY of an equal earlier one, or
 * the string, entered in the table. */
static int
emit_shared_string(pTHX_ enc_t *s, const char *p, STRLEN n, int utf8)
{
    int oom = 0, st;
    stl_sent *e;
    STRLEN at;
    if (!over3(p, n, utf8)) return emit_string(aTHX_ s, p, n, utf8);
    e = stl_smap_lookup(&s->strs, (const unsigned char *)s->ob.p, (const unsigned char *)p, n,
                        utf8, 1, &oom);
    if (oom) return ST_HANDOFF;
    if (e->off) {
        put_tag_varint(aTHX_ s, T_COPY, e->off);
        return ST_OK;
    }
    at = s->ob.len;
    st = emit_string(aTHX_ s, p, n, utf8);
    if (st) return st;
    e->off = at - s->base + 1;
    e->pos = s->ob.len - n;
    return ST_OK;
}

static void
emit_int(pTHX_ enc_t *s, IV iv, UV uv, int is_uv)
{
    if (is_uv || iv >= 0) {
        UV u = is_uv ? uv : (UV)iv;
        if (u < 16) { NEED(s, 1); PUT(s, u); }
        else put_tag_varint(aTHX_ s, T_VARINT, u);
    }
    else if (iv >= -16) { NEED(s, 1); PUT(s, 32 + iv); }
    else put_tag_varint(aTHX_ s, T_NEG_VARINT, (UV)0 - (UV)iv);
}

static void
emit_double(pTHX_ enc_t *s, NV nv)
{
    double d = (double)nv;
    unsigned char b[8];
    memcpy(b, &d, 8);
#if BYTEORDER == 0x4321 || BYTEORDER == 0x87654321
    { int i; for (i = 0; i < 4; i++) { unsigned char t = b[i]; b[i] = b[7 - i]; b[7 - i] = t; } }
#endif
    NEED(s, 9);
    PUT(s, T_DOUBLE);
    memcpy(s->ob.p + s->ob.len, b, 8);
    s->ob.len += 8;
}

static U32
class_info(pTHX_ enc_t *s, SV *rv, HV *stash, stl_ent **ent)
{
    stl_ent *e = stl_map_get(&s->cinfo, (uint64_t)PTR2UV(stash));
    if (!e) return 0;
    *ent = e;
    if (!(e->a & CI_DONE)) {
        U32 f = CI_DONE;
        int rud1 = s->o->page == PAGE_RUD1;
        const char *name = HvNAME(stash);
        if ((sv_derived_from_pvn(rv, "Math::BigInt", 12, 0) && !sv_derived_from_pvn(rv, "Math::BigFloat", 14, 0))
            || (rud1 && sv_derived_from_pvn(rv, "Math::BigRat", 12, 0)))
            f |= CI_VALUE;
        if (gv_fetchmeth_pvn(stash, "FREEZE", 6, -1, 0)) f |= CI_FREEZE;
        if (name && strEQ(name, "Steriol::Bytes")) f |= CI_BYTES;
        if (name && strEQ(name, "Steriol::Sint")) f |= CI_SINT;
        if (name && (strEQ(name, "Steriol::Exact") || strEQ(name, "Steriol::Typed")
                     || strEQ(name, "Steriol::State") || strEQ(name, "Steriol::Packed")))
            f |= CI_RUD1_OBJ;
        e->a = f;
    }
    return e->a;
}

/* Whether an address may be met more than once: anything held by more
 * than one reference, or weakly referred to. */
STL_INLINE int
may_repeat(pTHX_ SV *sv)
{
    return SvREFCNT(sv) > 1 || (SvMAGICAL(sv) || SvTYPE(sv) == SVt_PVHV ? sv_get_backrefs(sv) != NULL : 0);
}

/* Whether a container has magic that changes how its elements are read
 * (a tie, for one). Weak back-references are harmless. */
static int
odd_magic(SV *sv)
{
    MAGIC *mg;
    if (!SvRMAGICAL(sv)) return 0;
    for (mg = SvMAGIC(sv); mg; mg = mg->mg_moremagic)
        if (mg->mg_type != PERL_MAGIC_backref) return 1;
    return 0;
}

STL_INLINE int
is_weak(SV *sv)
{
    return SvROK(sv) && SvWEAKREF(sv);
}

/* The kind of referent: 1 array, 2 hash, 3 scalar (SCALAR, REF, VSTRING),
 * 0 anything else. */
STL_INLINE int
ref_kind(SV *rv)
{
    svtype t = SvTYPE(rv);
    if (t == SVt_PVAV) return 1;
    if (t == SVt_PVHV) return 2;
    if (t <= SVt_PVMG && t != SVt_INVLIST) return 3;
    return 0;
}

/* --- the Perl page, pass 1: counting -------------------------------- */

static int
scan(pTHX_ enc_t *s, SV *v, SV *slot, int weak, IV depth)
{
    SV *rv;
    if (depth + (SvROK(v) ? 1 : 0) > s->o->maxd) return ST_ERROR;
    if (depth > HARD_DEPTH) return ST_HANDOFF;
    if (slot && may_repeat(aTHX_ slot)) {
        stl_ent *e = stl_map_get(&s->refs, (uint64_t)PTR2UV(slot));
        if (!e) return ST_HANDOFF;
        if (e->a++) return ST_OK;
    }
    if (SvGMAGICAL(v)) return ST_HANDOFF;
    if (!SvROK(v)) return ST_OK;
    rv = SvRV(v);
    if (may_repeat(aTHX_ rv)) {
        stl_ent *e = stl_map_get(&s->refs, (uint64_t)PTR2UV(rv));
        if (!e) return ST_HANDOFF;
        if (!weak) e->b++;
        if (e->a++) return ST_OK;
    }
    if (SvOBJECT(rv)) {
        stl_ent *ce;
        U32 f = class_info(aTHX_ s, v, SvSTASH(rv), &ce);
        if (!f) return ST_HANDOFF;
        if (f & CI_VALUE) return ST_HANDOFF;
        if (SvTYPE(rv) == SVt_REGEXP) return ST_HANDOFF;
        if (s->o->croak_on_bless || s->o->refuse_objects) return ST_ERROR;
        if (s->o->freeze_cb && !s->o->no_bless && (f & CI_FREEZE)) return ST_HANDOFF;
    }
    /* a plain scalar held once has nothing to count: no call for it */
#define PLAIN_LEAF(x) (leaf_ok && !SvROK(x) && SvREFCNT(x) == 1 && !SvMAGICAL(x))
    switch (ref_kind(rv)) {
    case 1: {
        AV *av = (AV *)rv;
        SSize_t i, n;
        int leaf_ok = depth + 1 <= HARD_DEPTH;
        if (odd_magic((SV *)av)) return ST_HANDOFF;
        n = AvFILLp(av) + 1;
        for (i = 0; i < n; i++) {
            SV *el = AvARRAY(av)[i];
            int st;
            if (!el || PLAIN_LEAF(el)) continue;
            st = scan(aTHX_ s, el, el, is_weak(el), depth + 1);
            if (st) return st;
        }
        return ST_OK;
    }
    case 2: {
        /* the buckets in their own order: counting needs no other */
        HV *hv = (HV *)rv;
        STRLEN i;
        int leaf_ok = depth + 1 <= HARD_DEPTH;
        if (odd_magic((SV *)hv)) return ST_HANDOFF;
        if (!HvARRAY(hv)) return ST_OK;
        for (i = 0; i <= HvMAX(hv); i++) {
            HE *he;
            for (he = HvARRAY(hv)[i]; he; he = HeNEXT(he)) {
                SV *val = HeVAL(he);
                int st;
                if (val == &PL_sv_placeholder || PLAIN_LEAF(val)) continue;
                st = scan(aTHX_ s, val, val, is_weak(val), depth + 1);
                if (st) return st;
            }
        }
        return ST_OK;
    }
#undef PLAIN_LEAF
    case 3:
        return scan(aTHX_ s, rv, NULL, is_weak(rv), depth + 1);
    }
    return ST_OK;
}

/* --- hash entries in order ------------------------------------------- */

typedef struct {
    HE         *he;
    const char *raw;  STRLEN rawlen;   /* the key as Perl gives it: UTF-8 when text */
    const char *up;   STRLEN uplen;    /* the key as UTF-8 */
    int         utf8, mode;
    char       *mem;                   /* owned conversions */
} hkey;

static int
hkey_cmp(const void *pa, const void *pb)
{
    const hkey *a = (const hkey *)pa, *b = (const hkey *)pb;
    int c;
    if (a->mode == 1) {
        if (a->rawlen != b->rawlen) return a->rawlen < b->rawlen ? -1 : 1;
        c = memcmp(a->raw, b->raw, a->rawlen);
        if (c) return c;
        return a->utf8 - b->utf8;
    }
    {
        STRLEN n = a->uplen < b->uplen ? a->uplen : b->uplen;
        c = memcmp(a->up, b->up, n);
        if (!c) c = a->uplen < b->uplen ? -1 : a->uplen > b->uplen ? 1 : 0;
        return a->mode == 3 ? -c : c;
    }
}

/* Fills k with the key of he; 0 when it cannot (a key held as an SV). */
static int
hkey_fill(hkey *k, HE *he, int mode)
{
    STRLEN n = HeKLEN(he), i, m = 0;
    const char *p = HeKEY(he);
    k->he = he; k->mode = mode; k->mem = NULL;
    if (n == (STRLEN)HEf_SVKEY) return 0;
    if (HeKUTF8(he)) {
        k->utf8 = 1;
        k->raw = k->up = p; k->rawlen = k->uplen = n;
        return 1;
    }
    for (i = 0; i < n; i++) m += ((unsigned char)p[i] >= 0x80);
    k->utf8 = HeKWASUTF8(he) ? 1 : 0;
    if (!m) {
        k->raw = k->up = p; k->rawlen = k->uplen = n;
        return 1;
    }
    k->mem = (char *)malloc(n + m + 1);
    if (!k->mem) return 0;
    {
        STRLEN j = 0;
        for (i = 0; i < n; i++) {
            unsigned char c = (unsigned char)p[i];
            if (c < 0x80) k->mem[j++] = (char)c;
            else { k->mem[j++] = (char)(0xC0 | (c >> 6)); k->mem[j++] = (char)(0x80 | (c & 0x3F)); }
        }
        k->up = k->mem; k->uplen = j;
    }
    if (k->utf8) { k->raw = k->up; k->rawlen = k->uplen; }
    else { k->raw = p; k->rawlen = n; }
    return 1;
}

static void
hkeys_free(hkey *ks, SSize_t n)
{
    SSize_t i;
    for (i = 0; i < n; i++) free(ks[i].mem);
    free(ks);
}

/* A hash key, through the key table unless no_shared_hashkeys. */
static int
emit_key(pTHX_ enc_t *s, const char *p, STRLEN n, int utf8)
{
    if (s->o->no_shared_hashkeys) return emit_string(aTHX_ s, p, n, utf8);
    return emit_shared_string(aTHX_ s, p, n, utf8);
}

static int emit(pTHX_ enc_t *s, SV *v, SV *slot, int weak, IV depth);
static int emit_value(pTHX_ enc_t *s, SV *v, int weak, IV depth);

/* The entries of a plain hash, sorted by sort_keys (rud1: by cmp), as an
 * array the caller frees; NULL with *st set when it cannot. */
static hkey *
hash_keys(pTHX_ HV *hv, int mode, SSize_t *count, int *st)
{
    SSize_t n = (SSize_t)HvUSEDKEYS(hv), i = 0;
    hkey *ks = (hkey *)calloc(n ? n : 1, sizeof(hkey));
    HE *he;
    *st = ST_OK;
    if (!ks) { *st = ST_HANDOFF; return NULL; }
    hv_iterinit(hv);
    while ((he = hv_iternext(hv))) {
        if (i >= n || !hkey_fill(&ks[i], he, mode)) { hkeys_free(ks, i); *st = ST_HANDOFF; return NULL; }
        i++;
    }
    if (i != n) { hkeys_free(ks, i); *st = ST_HANDOFF; return NULL; }
    if (mode) qsort(ks, n, sizeof(hkey), hkey_cmp);
    *count = n;
    return ks;
}

/* --- the Perl page, pass 2: writing ---------------------------------- */

static int
emit_scalar(pTHX_ enc_t *s, SV *v)
{
    U32 f;
    if (SvGMAGICAL(v)) return ST_HANDOFF;
    if (!SvOK(v)) { NEED(s, 1); PUT(s, T_UNDEF); return ST_OK; }
    if (SvIsBOOL(v)) { NEED(s, 1); PUT(s, SvTRUE_nomg(v) ? T_YES : T_NO); return ST_OK; }
    if (isGV_with_GP(v) || SvVOK(v)) return ST_HANDOFF;
    f = SvFLAGS(v);
    if ((f & (SVf_IOK | SVf_NOK)) && !(f & SVf_POK)) {
        if (f & SVf_IOK) emit_int(aTHX_ s, SvIVX(v), SvUVX(v), SvIsUV(v) ? 1 : 0);
        else emit_double(aTHX_ s, SvNVX(v));
        return ST_OK;
    }
    if (!(f & SVf_POK)) return ST_HANDOFF;
    if (s->o->dedupe || s->o->aliased)
        return emit_shared_string(aTHX_ s, SvPVX(v), SvCUR(v), SvUTF8(v) ? 1 : 0);
    return emit_string(aTHX_ s, SvPVX(v), SvCUR(v), SvUTF8(v) ? 1 : 0);
}

static int
emit_class(pTHX_ enc_t *s, stl_ent *ce, HV *stash)
{
    const char *name = HvNAME(stash);
    if (!name) return ST_HANDOFF;
    if (ce->c) {
        put_tag_varint(aTHX_ s, T_OBJECTV, ce->c);
        return ST_OK;
    }
    NEED(s, 1);
    PUT(s, T_OBJECT);
    ce->c = POS(s);
    return emit_string(aTHX_ s, name, HvNAMELEN(stash), HvNAMEUTF8(stash) ? 1 : 0);
}

static int
emit(pTHX_ enc_t *s, SV *v, SV *slot, int weak, IV depth)
{
    if (slot && s->refs.used) {
        stl_ent *e = stl_map_find(&s->refs, (uint64_t)PTR2UV(slot));
        if (e && e->a > 1) {
            STRLEN at;
            int st;
            if (e->c) {
                put_tag_varint(aTHX_ s, T_ALIAS, e->c);
                return ST_OK;
            }
            at = s->ob.len;
            e->c = POS(s);
            st = emit_value(aTHX_ s, v, weak, depth);
            if (st) return st;
            s->ob.p[at] |= (char)T_TRACK;
            return ST_OK;
        }
    }
    return emit_value(aTHX_ s, v, weak, depth);
}

static int
emit_value(pTHX_ enc_t *s, SV *v, int weak, IV depth)
{
    SV *rv;
    HV *stash = NULL;
    stl_ent *e, *ce = NULL;
    int repeated, kind;
    if ((SvFLAGS(v) & (SVf_IOK | SVf_POK | SVf_ROK | SVs_GMG)) == SVf_IOK && SvTYPE(v) <= SVt_PVMG) {
        /* the most common value: a plain integer */
        emit_int(aTHX_ s, SvIVX(v), SvUVX(v), SvIsUV(v) ? 1 : 0);
        return ST_OK;
    }
    if (SvGMAGICAL(v)) return ST_HANDOFF;
    if (!SvROK(v)) return emit_scalar(aTHX_ s, v);
    rv = SvRV(v);
    if (SvOBJECT(rv)) {
        U32 f;
        stash = SvSTASH(rv);
        f = class_info(aTHX_ s, v, stash, &ce);
        if (!f || (f & CI_VALUE)) return ST_HANDOFF;
    }
    if (SvTYPE(rv) == SVt_REGEXP) return ST_HANDOFF;
    kind = ref_kind(rv);
    if (!kind) return ST_HANDOFF;
    e = stl_map_find(&s->refs, (uint64_t)PTR2UV(rv));
    if (weak) {
        if (!e || !e->b) return ST_ERROR;
        NEED(s, 1);
        PUT(s, T_WEAKEN);
    }
    if (e && e->a > 1 && e->c) {
        put_tag_varint(aTHX_ s, T_REFP, e->c);
        return ST_OK;
    }
    repeated = e && e->a > 1;
    if (stash && !s->o->no_bless) {
        int st = emit_class(aTHX_ s, ce, stash);
        if (st) return st;
    }
    if (kind == 1) {
        AV *av = (AV *)rv;
        SSize_t i, n = AvFILLp(av) + 1;
        if (repeated) {
            NEED(s, 2);
            PUT(s, T_REFN);
            e->c = POS(s);
            put_tag_varint(aTHX_ s, T_ARRAY | T_TRACK, n);
        }
        else if (n < 16 && !s->o->canonical_refs) { NEED(s, 1); PUT(s, T_ARRAYREF_0 + n); }
        else { NEED(s, 1); PUT(s, T_REFN); put_tag_varint(aTHX_ s, T_ARRAY, n); }
        for (i = 0; i < n; i++) {
            SV *el = AvARRAY(av)[i];
            int st;
            if (!el) { NEED(s, 1); PUT(s, T_UNDEF); continue; }
            st = emit(aTHX_ s, el, el, is_weak(el), depth + 1);
            if (st) return st;
        }
        return ST_OK;
    }
    if (kind == 2) {
        HV *hv = (HV *)rv;
        SSize_t n = (SSize_t)HvUSEDKEYS(hv), i;
        if (repeated) {
            NEED(s, 2);
            PUT(s, T_REFN);
            e->c = POS(s);
            put_tag_varint(aTHX_ s, T_HASH | T_TRACK, n);
        }
        else if (n < 16 && !s->o->canonical_refs) { NEED(s, 1); PUT(s, T_HASHREF_0 + n); }
        else { NEED(s, 1); PUT(s, T_REFN); put_tag_varint(aTHX_ s, T_HASH, n); }
        if (!s->o->sort_keys) {
            HE *he;
            SSize_t seen = 0;
            hv_iterinit(hv);
            while ((he = hv_iternext(hv))) {
                int st;
                SV *val;
                if (HeKLEN(he) == HEf_SVKEY) return ST_HANDOFF;
                if (HeKWASUTF8(he)) {
                    /* Latin-1 stored, text to Perl: written as UTF-8 */
                    hkey k;
                    if (!hkey_fill(&k, he, 0)) return ST_HANDOFF;
                    st = emit_key(aTHX_ s, k.raw, k.rawlen, k.utf8);
                    free(k.mem);
                }
                else st = emit_key(aTHX_ s, HeKEY(he), HeKLEN(he), HeKUTF8(he) ? 1 : 0);
                if (st) return st;
                val = HeVAL(he);
                st = emit(aTHX_ s, val, val, is_weak(val), depth + 1);
                if (st) return st;
                seen++;
            }
            return seen == n ? ST_OK : ST_HANDOFF;
        }
        {
            int st;
            hkey *ks = hash_keys(aTHX_ hv, s->o->sort_keys, &n, &st);
            if (!ks) return st;
            for (i = 0; i < n; i++) {
                SV *val;
                st = emit_key(aTHX_ s, ks[i].raw, ks[i].rawlen, ks[i].utf8);
                if (st) break;
                val = HeVAL(ks[i].he);
                st = emit(aTHX_ s, val, val, is_weak(val), depth + 1);
                if (st) break;
            }
            hkeys_free(ks, n);
            return st;
        }
    }
    {
        STRLEN at;
        int st;
        NEED(s, 2);
        PUT(s, T_REFN);
        if (rv == &PL_sv_undef) { PUT(s, T_CANON_UNDEF); return ST_OK; }
        if (rv == &PL_sv_yes)   { PUT(s, T_TRUE);        return ST_OK; }
        if (rv == &PL_sv_no)    { PUT(s, T_FALSE);       return ST_OK; }
        at = s->ob.len;
        if (repeated) e->c = POS(s);
        st = emit_value(aTHX_ s, rv, is_weak(rv), depth + 1);
        if (st) return st;
        if (repeated) s->ob.p[at] |= (char)T_TRACK;
        return ST_OK;
    }
}

/* --- the rud1 page ------------------------------------------------------- */

/* A finite, nonzero double as its exact value: an integer, or RATIONAL. */
static void
r_exact_double(pTHX_ enc_t *s, double x)
{
    int neg = x < 0, e;
    double m = frexp(neg ? -x : x, &e);      /* x = m * 2**e, 0.5 <= m < 1 */
    uint64_t mant = (uint64_t)ldexp(m, 53);  /* exact */
    int k = e - 53;
    while (k < 0 && !(mant & 1)) { mant >>= 1; k++; }
    if (k >= 0) {
        /* an integer, mant * 2**k: POS_n, NEG_n, or a varint of any size */
        unsigned nb = 64;
        while (nb > 1 && !(mant >> (nb - 1))) nb--;
        if (nb + (unsigned)k <= 5) {
            uint64_t u = mant << k;
            if (!neg && u < 16) { NEED(s, 1); PUT(s, u); return; }
            if (neg && u <= 16) { NEED(s, 1); PUT(s, 32 - (int)u); return; }
        }
        NEED(s, 1 + 160);
        PUT(s, neg ? T_NEG_VARINT : T_VARINT);
        s->ob.len = (char *)stl_varint_put_shifted((unsigned char *)s->ob.p + s->ob.len, mant, (unsigned)k) - s->ob.p;
        return;
    }
    /* RATIONAL: numerator +-mant (below 2**53), denominator 2**-k */
    NEED(s, 1);
    PUT(s, 0x36);
    if (neg) emit_int(aTHX_ s, -(IV)mant, 0, 0);
    else emit_int(aTHX_ s, 0, mant, 1);
    if (-k < 4) { NEED(s, 1); PUT(s, 1u << -k); }
    else {
        NEED(s, 1 + 160);
        PUT(s, T_VARINT);
        s->ob.len = (char *)stl_varint_put_shifted((unsigned char *)s->ob.p + s->ob.len, 1, (unsigned)-k) - s->ob.p;
    }
}

static int
r_float(pTHX_ enc_t *s, NV nv)
{
    double x = (double)nv;
    if (x != x) return ST_ERROR;
    if (x == (double)NV_INF) { NEED(s, 1); PUT(s, R_POS_INF); return ST_OK; }
    if (x == -(double)NV_INF) { NEED(s, 1); PUT(s, R_NEG_INF); return ST_OK; }
    if (x == 0 && signbit(x)) return ST_HANDOFF;   /* the reference code warns */
    NEED(s, 1);
    PUT(s, R_TYPED);
    {
        int st = emit_string(aTHX_ s, "f64", 3, 1);
        if (st) return st;
    }
    if (x == 0) { NEED(s, 1); PUT(s, 0); return ST_OK; }
    r_exact_double(aTHX_ s, x);
    return ST_OK;
}

/* A rud1 string: Perl's string, upgraded to text. */
static int
r_string(pTHX_ enc_t *s, const char *p, STRLEN n, int utf8)
{
    if (!utf8 && stl_has_high((const unsigned char *)p, n)) {
        p = upgrade(s, p, n, &n);
        if (!p) return ST_HANDOFF;
    }
    if (s->o->dedupe || s->o->aliased) {
        /* the bytes may live in the scratch buffer: the table keeps
         * positions in the output only, so that is safe */
        return emit_shared_string(aTHX_ s, p, n, 1);
    }
    return emit_string(aTHX_ s, p, n, 1);
}

static int r_emit(pTHX_ enc_t *s, SV *v, IV depth, int weak);

static int
r_key(pTHX_ enc_t *s, const char *p, STRLEN n, int utf8)
{
    if (!utf8 && stl_has_high((const unsigned char *)p, n)) {
        p = upgrade(s, p, n, &n);
        if (!p) return ST_HANDOFF;
    }
    return emit_key(aTHX_ s, p, n, 1);
}

static int
r_emit(pTHX_ enc_t *s, SV *v, IV depth, int weak)
{
    SV *rv;
    stl_ent *onstack;
    int st;
    if (depth + (SvROK(v) ? 1 : 0) > s->o->maxd) return ST_ERROR;
    if (depth > HARD_DEPTH) return ST_HANDOFF;
    if (SvGMAGICAL(v)) return ST_HANDOFF;
    if (!SvROK(v)) {
        U32 f;
        if (!SvOK(v)) { NEED(s, 1); PUT(s, T_UNDEF); return ST_OK; }
        if (SvIsBOOL(v)) { NEED(s, 1); PUT(s, SvTRUE_nomg(v) ? T_YES : T_NO); return ST_OK; }
        if (isGV_with_GP(v) || SvVOK(v)) return ST_ERROR;
        f = SvFLAGS(v);
        if ((f & (SVf_IOK | SVf_NOK)) && !(f & SVf_POK)) {
            if (f & SVf_IOK) { emit_int(aTHX_ s, SvIVX(v), SvUVX(v), SvIsUV(v) ? 1 : 0); return ST_OK; }
            return r_float(aTHX_ s, SvNVX(v));
        }
        if (!(f & SVf_POK)) return ST_HANDOFF;
        return r_string(aTHX_ s, SvPVX(v), SvCUR(v), SvUTF8(v) ? 1 : 0);
    }
    if (weak) return ST_ERROR;
    rv = SvRV(v);
    onstack = stl_map_get(&s->refs, (uint64_t)PTR2UV(rv));
    if (!onstack) return ST_HANDOFF;
    if (onstack->d) return ST_ERROR;    /* a cycle */
    onstack->d = 1;
    st = ST_OK;
    if (SvOBJECT(rv)) {
        stl_ent *ce;
        U32 f = class_info(aTHX_ s, v, SvSTASH(rv), &ce);
        if (!f || (f & (CI_VALUE | CI_RUD1_OBJ))) st = ST_HANDOFF;
        else if (f & CI_BYTES) {
            if (SvGMAGICAL(rv) || SvROK(rv) || !SvPOK(rv) || SvUTF8(rv)) st = ST_HANDOFF;
            else if (s->o->dedupe || s->o->aliased) st = emit_shared_string(aTHX_ s, SvPVX(rv), SvCUR(rv), 0);
            else st = emit_string(aTHX_ s, SvPVX(rv), SvCUR(rv), 0);
        }
        else if (f & CI_SINT) {
            if (SvGMAGICAL(rv) || SvROK(rv) || !SvIOK(rv) || SvPOK(rv)) st = ST_HANDOFF;
            else {
                uint64_t z;
                if (SvIsUV(rv)) {
                    UV u = SvUVX(rv);
                    if (u > (UV)IV_MAX) st = ST_HANDOFF;
                    z = (uint64_t)u << 1;
                }
                else {
                    IV i = SvIVX(rv);
                    z = i < 0 ? (((uint64_t)(-(i + 1))) << 1) | 1 : (uint64_t)i << 1;
                }
                if (!st) put_tag_varint(aTHX_ s, T_ZIGZAG, z);
            }
        }
        else st = ST_ERROR;
        onstack->d = 0;
        return st;
    }
    switch (ref_kind(rv)) {
    case 1: {
        AV *av = (AV *)rv;
        SSize_t i, n;
        if (odd_magic((SV *)av)) { st = ST_HANDOFF; break; }
        n = AvFILLp(av) + 1;
        if (n < 16) { NEED(s, 1); PUT(s, T_ARRAYREF_0 + n); }
        else put_tag_varint(aTHX_ s, T_ARRAY, n);
        for (i = 0; i < n && !st; i++) {
            SV *el = AvARRAY(av)[i];
            if (!el) { NEED(s, 1); PUT(s, T_UNDEF); continue; }
            st = r_emit(aTHX_ s, el, depth + 1, is_weak(el));
        }
        break;
    }
    case 2: {
        HV *hv = (HV *)rv;
        if (odd_magic((SV *)hv)) {
            /* a hash tied to Steriol::Hash::Ordered: its keys in order */
            MAGIC *mg = mg_find((SV *)hv, PERL_MAGIC_tied);
            SV *obj = mg ? mg->mg_obj : NULL;
            HV *ohv, *vals;
            AV *keys;
            SV **kp, **vp;
            SSize_t i, n;
            if (!obj || !SvROK(obj) || !SvOBJECT(SvRV(obj)) || SvTYPE(SvRV(obj)) != SVt_PVHV
                || !HvNAME(SvSTASH(SvRV(obj))) || strNE(HvNAME(SvSTASH(SvRV(obj))), "Steriol::Hash::Ordered")
                || SvRMAGICAL(SvRV(obj))) { st = ST_HANDOFF; break; }
            ohv = (HV *)SvRV(obj);
            kp = hv_fetchs(ohv, "k", 0);
            vp = hv_fetchs(ohv, "v", 0);
            if (!kp || !vp || !SvROK(*kp) || !SvROK(*vp) || SvTYPE(SvRV(*kp)) != SVt_PVAV
                || SvTYPE(SvRV(*vp)) != SVt_PVHV || SvRMAGICAL(SvRV(*kp)) || SvRMAGICAL(SvRV(*vp))) {
                st = ST_HANDOFF;
                break;
            }
            keys = (AV *)SvRV(*kp);
            vals = (HV *)SvRV(*vp);
            n = AvFILLp(keys) + 1;
            if (n < 16) { NEED(s, 1); PUT(s, T_HASHREF_0 + n); }
            else put_tag_varint(aTHX_ s, T_HASH, n);
            for (i = 0; i < n && !st; i++) {
                SV *k = AvARRAY(keys)[i];
                HE *he;
                if (!k || SvGMAGICAL(k) || SvROK(k) || !SvPOK(k)) { st = ST_HANDOFF; break; }
                he = hv_fetch_ent(vals, k, 0, 0);
                if (!he) { st = ST_HANDOFF; break; }
                st = r_key(aTHX_ s, SvPVX(k), SvCUR(k), SvUTF8(k) ? 1 : 0);
                if (!st) st = r_emit(aTHX_ s, HeVAL(he), depth + 1, is_weak(HeVAL(he)));
            }
            break;
        }
        {
            SSize_t n, i;
            hkey *ks = hash_keys(aTHX_ hv, 2, &n, &st);
            if (!ks) break;
            if (n < 16) { NEED(s, 1); PUT(s, T_HASHREF_0 + n); }
            else put_tag_varint(aTHX_ s, T_HASH, n);
            for (i = 0; i < n && !st; i++) {
                SV *val = HeVAL(ks[i].he);
                st = emit_key(aTHX_ s, ks[i].up, ks[i].uplen, 1);
                if (!st) st = r_emit(aTHX_ s, val, depth + 1, is_weak(val));
            }
            hkeys_free(ks, n);
        }
        break;
    }
    default:
        st = ST_ERROR;
    }
    onstack->d = 0;
    return st;
}

/* Encodes one body into s->ob, from s->base. */
static int
enc_body(pTHX_ enc_t *s, SV *data)
{
    if (s->o->page == PAGE_RUD1) return r_emit(aTHX_ s, data, 0, 0);
    {
        int st = scan(aTHX_ s, data, NULL, 0, 0);
        if (st) return st;
    }
    return emit(aTHX_ s, data, NULL, 0, 0);
}

static void
enc_init(pTHX_ enc_t *s, const enc_opt *o, SV *out)
{
    Zero(s, 1, enc_t);
    s->o = o;
    s->ob.sv = out;
    s->ob.p = SvPVX(out);
    s->ob.cap = SvLEN(out) ? SvLEN(out) - 1 : 0;
    s->ob.len = SvCUR(out);
}

/* The whole document, or NULL: then the reference code is to do it. */
static SV *
encode_doc(pTHX_ const enc_opt *o, SV *data, SV *header, int *status)
{
    enc_t s, h;
    SV *out = sv_2mortal(newSV(64));
    SV *hout = NULL;
    int st;
    Zero(&h, 1, enc_t);
    Zero(&s, 1, enc_t);
    ENTER;
    SAVEDESTRUCTOR_X(enc_free_destructor, &h);
    SAVEDESTRUCTOR_X(enc_free_destructor, &s);
    SvPOK_only(out);
    SvCUR_set(out, 0);
    if (header && SvOK(header)) {
        hout = sv_2mortal(newSV(64));
        SvPOK_only(hout);
        SvCUR_set(hout, 0);
        enc_init(aTHX_ &h, o, hout);
        st = enc_body(aTHX_ &h, header);
        SvCUR_set(hout, h.ob.len);
        enc_free(&h);
        if (st) { *status = st; LEAVE; return NULL; }
    }
    enc_init(aTHX_ &s, o, out);
    NEED(&s, 16);
    memcpy(s.ob.p, "=\xF3tl\x01", 5);
    s.ob.p[5] = (char)o->page;
    s.ob.len = 6;
    if (hout) {
        STRLEN hn = SvCUR(hout);
        put_varint(aTHX_ &s, (uint64_t)hn + 1);
        NEED(&s, hn + 1);
        PUT(&s, 1);
        memcpy(s.ob.p + s.ob.len, SvPVX(hout), hn);
        s.ob.len += hn;
    }
    else PUT(&s, 0);
    s.base = s.ob.len;
    st = enc_body(aTHX_ &s, data);
    enc_free(&s);
    LEAVE;
    if (st) { *status = st; return NULL; }
    SvCUR_set(out, s.ob.len);
    *SvEND(out) = '\0';
    *status = ST_OK;
    return out;
}

/* ================================================================== */
/* Decoder                                                            */
/* ================================================================== */

typedef struct {
    U32 magic;
    int refuse_objects, no_bless, ordered, ordered_set, set_readonly, set_readonly_scalars;
    int incremental, threads;
    IV  maxd, max_hash, max_array, max_string;
} dec_opt;

#define K_SLOT 1
#define K_AGG  2

typedef struct {
    const dec_opt       *o;
    const unsigned char *buf, *p, *end;   /* buf: the document's first byte */
    const unsigned char *base;            /* the body's first byte */
    int                  rud1, ordered;
    IV                   depth;
    stl_map              tracked;   /* offset => kind (a), SV (p) */
    unsigned char       *sbits;     /* a bit per body byte: a string item starts here */
    stl_map              classes;   /* offset => stash (p) */
    SV                 **weak;
    size_t               nweak, capweak;
    HV                  *st_sint, *st_bytes, *st_ordered;
} dec_t;

static void
dec_free(pTHX_ dec_t *s)
{
    size_t i;
    stl_map_free(&s->tracked);
    free(s->sbits);
    s->sbits = NULL;
    stl_map_free(&s->classes);
    for (i = 0; i < s->nweak; i++) SvREFCNT_dec(s->weak[i]);
    free(s->weak);
    s->weak = NULL;
    s->nweak = s->capweak = 0;
}

static void
dec_free_destructor(pTHX_ void *p)
{
    dec_free(aTHX_ (dec_t *)p);
}

#define OFF(s, at) ((uint64_t)((at) - (s)->base + 1))
#define LEFT(s)    ((size_t)((s)->end - (s)->p))

STL_INLINE int
enter(dec_t *s)
{
    if (++s->depth > s->o->maxd) return ST_ERROR;
    if (s->depth > HARD_DEPTH) return ST_HANDOFF;
    return ST_OK;
}

/* A varint: ST_OK, or ST_ERROR (truncated, overlong), or ST_HANDOFF when
 * it is above 64 bits and big is 0 (big: an error then). */
STL_INLINE int
get_varint(dec_t *s, uint64_t *v, int big_is_error)
{
    int r = stl_varint_get(&s->p, s->end, v);
    if (STL_LIKELY(r == STL_VI_OK)) return ST_OK;
    if (r == STL_VI_BIG) return big_is_error ? ST_ERROR : ST_HANDOFF;
    return ST_ERROR;
}

static int
track(dec_t *s, uint64_t off, SV *sv, int kind)
{
    stl_ent *e = stl_map_get(&s->tracked, off);
    if (!e) return ST_HANDOFF;
    e->a = kind;
    e->p = sv;
    return ST_OK;
}

/* A string tag's body (the tag is read): position, length, text. Marks
 * offset off as a string, for COPY. */
static int
read_string(dec_t *s, int t, uint64_t off, const unsigned char **pp, size_t *n, int *utf8)
{
    if (t >= T_SHORT_BINARY) {
        *n = t - T_SHORT_BINARY;
        *utf8 = 0;
        if (*n > LEFT(s)) return ST_ERROR;
    }
    else {
        uint64_t len;
        int st = get_varint(s, &len, 1);
        if (st) return st;
        if (len > LEFT(s)) return ST_ERROR;
        if (s->o->max_string && len > (uint64_t)s->o->max_string) return ST_ERROR;
        *n = (size_t)len;
        *utf8 = t == T_STR_UTF8;
    }
    *pp = s->p;
    s->p += *n;
    s->sbits[(off - 1) >> 3] |= (unsigned char)(1u << ((off - 1) & 7));
    return ST_OK;
}

/* The string a COPY refers to: one read earlier, at offset o. Its tag is
 * read again; it was checked the first time. */
static int
copy_string(dec_t *s, uint64_t o, const unsigned char **pp, size_t *n, int *utf8)
{
    const unsigned char *p;
    int t;
    if (o < 1 || o > (uint64_t)(s->end - s->base)
        || !(s->sbits[(o - 1) >> 3] & (1u << ((o - 1) & 7))))
        return ST_ERROR;
    p = s->base + o - 1;
    t = *p++ & 0x7f;
    if (t >= T_SHORT_BINARY) { *n = t - T_SHORT_BINARY; *utf8 = 0; }
    else {
        uint64_t len;
        stl_varint_get(&p, s->end, &len);
        *n = (size_t)len;
        *utf8 = t == T_STR_UTF8;
    }
    *pp = p;
    return ST_OK;
}

/* A string where a name or key is expected: a string tag or a COPY. The
 * text is not checked here: the caller does that for new strings. */
static int
string_item(dec_t *s, const unsigned char **pp, size_t *n, int *utf8, int *fresh)
{
    const unsigned char *at = s->p;
    int tag, t;
    if (s->p >= s->end) return ST_ERROR;
    tag = *s->p++;
    if (tag & T_TRACK) return ST_ERROR;
    t = tag;
    *fresh = 0;
    if (t == T_COPY) {
        uint64_t o;
        int st = get_varint(s, &o, 1);
        if (st) return st;
        return copy_string(s, o, pp, n, utf8);
    }
    if (t == T_BINARY || t == T_STR_UTF8 || t >= T_SHORT_BINARY) {
        *fresh = 1;
        return read_string(s, t, OFF(s, at), pp, n, utf8);
    }
    return ST_ERROR;
}

static int item(pTHX_ dec_t *s, SV *slot, int in_slot, SV **alias);

static HV *
stash_of(pTHX_ HV **cache, const char *name)
{
    if (!*cache) *cache = gv_stashpv(name, GV_ADD);
    return *cache;
}

/* Sets sv to the string; new text is checked first. */
static int
set_string(pTHX_ dec_t *s, SV *sv, const unsigned char *p, size_t n, int utf8, int checked)
{
    char *d;
    if (utf8 && !checked && !stl_utf8_check(s->o->threads, p, n)) return ST_ERROR;
    sv_upgrade(sv, SVt_PV);
    d = SvGROW(sv, n + 1);
    memcpy(d, p, n);
    d[n] = '\0';
    SvCUR_set(sv, n);
    SvPOK_only(sv);
    if (utf8) SvUTF8_on(sv);
    return ST_OK;
}

/* A string value into slot: on the rud1 page binary is a Steriol::Bytes. */
static int
string_value(pTHX_ dec_t *s, SV *slot, const unsigned char *p, size_t n, int utf8, int checked)
{
    if (!utf8 && s->rud1) {
        SV *inner = newSV(0);
        int st;
        sv_setrv_noinc(slot, inner);
        st = set_string(aTHX_ s, inner, p, n, 0, 1);
        if (st) return st;
        sv_bless(slot, stash_of(aTHX_ &s->st_bytes, "Steriol::Bytes"));
        return ST_OK;
    }
    return set_string(aTHX_ s, slot, p, n, utf8, checked);
}

static int
array(pTHX_ dec_t *s, SV *slot, uint64_t n, uint64_t reg)
{
    AV *av;
    SSize_t i;
    int st;
    if (s->o->max_array && n > (uint64_t)s->o->max_array) return ST_ERROR;
    if (n > LEFT(s)) return ST_ERROR;
    av = newAV();
    sv_setrv_noinc(slot, (SV *)av);
    if (reg && (st = track(s, reg, (SV *)av, K_AGG))) return st;
    if ((st = enter(s))) return st;
    if (n) av_extend(av, (SSize_t)n - 1);
    for (i = 0; i < (SSize_t)n; i++) {
        SV *el, *alias = NULL;
        if (s->p < s->end && *s->p <= 0x1f) {
            /* the most common item, made at once */
            int t = *s->p++;
            AvARRAY(av)[i] = newSViv(t < 16 ? t : t - 32);
            AvFILLp(av) = i;
            continue;
        }
        el = newSV(0);
        AvARRAY(av)[i] = el;
        AvFILLp(av) = i;
        st = item(aTHX_ s, el, 1, &alias);
        if (st) return st;
        if (alias) {
            AvARRAY(av)[i] = SvREFCNT_inc_simple_NN(alias);
            SvREFCNT_dec(el);
        }
    }
    s->depth--;
    return ST_OK;
}

static int
hash(pTHX_ dec_t *s, SV *slot, uint64_t n, uint64_t reg)
{
    HV *hv, *ihv = NULL, *vhv = NULL;
    AV *kav = NULL;
    uint64_t i;
    int st;
    if (s->o->max_hash && n > (uint64_t)s->o->max_hash) return ST_ERROR;
    hv = newHV();
    sv_setrv_noinc(slot, (SV *)hv);
    if (s->ordered) {
        HV *obj = newHV();
        SV *objrv;
        kav = newAV(); ihv = newHV(); vhv = newHV();
        (void)hv_stores(obj, "k", newRV_noinc((SV *)kav));
        (void)hv_stores(obj, "i", newRV_noinc((SV *)ihv));
        (void)hv_stores(obj, "v", newRV_noinc((SV *)vhv));
        objrv = newRV_noinc((SV *)obj);
        sv_bless(objrv, stash_of(aTHX_ &s->st_ordered, "Steriol::Hash::Ordered"));
        sv_magic((SV *)hv, objrv, PERL_MAGIC_tied, NULL, 0);
        SvREFCNT_dec(objrv);
    }
    if (reg && (st = track(s, reg, (SV *)hv, K_AGG))) return st;
    if ((st = enter(s))) return st;
    for (i = 0; i < n; i++) {
        const unsigned char *k;
        size_t kn;
        int utf8, fresh;
        SV *val, *alias = NULL;
        I32 klen;
        st = string_item(s, &k, &kn, &utf8, &fresh);
        if (st) return st;
        if (s->rud1 && !utf8) return ST_ERROR;
        if (fresh && utf8 && !stl_utf8_valid(k, kn, NULL)) return ST_ERROR;
        if (kn > I32_MAX) return ST_HANDOFF;
        klen = utf8 ? -(I32)kn : (I32)kn;
        if (kav) {
            SV **svp;
            STRLEN before = HvTOTALKEYS(ihv);
            svp = hv_fetch(ihv, (const char *)k, klen, 1);
            if (!svp || HvTOTALKEYS(ihv) == before) return ST_ERROR;
            sv_setiv(*svp, AvFILLp(kav) + 1);
            {
                SV *ks = newSVpvn((const char *)k, kn);
                if (utf8) SvUTF8_on(ks);
                av_push(kav, ks);
            }
            svp = hv_fetch(vhv, (const char *)k, klen, 1);
            if (!svp) return ST_HANDOFF;
            val = *svp;
            st = item(aTHX_ s, val, 1, &alias);
            if (st) return st;
            if (alias) (void)hv_store(vhv, (const char *)k, klen, SvREFCNT_inc_simple_NN(alias), 0);
        }
        else {
            SV **svp;
            STRLEN before = HvTOTALKEYS(hv);
            svp = hv_fetch(hv, (const char *)k, klen, 1);
            if (!svp || HvTOTALKEYS(hv) == before) return ST_ERROR;
            val = *svp;
            st = item(aTHX_ s, val, 1, &alias);
            if (st) return st;
            if (alias) (void)hv_store(hv, (const char *)k, klen, SvREFCNT_inc_simple_NN(alias), 0);
        }
    }
    s->depth--;
    return ST_OK;
}

static int
refn(pTHX_ dec_t *s, SV *slot)
{
    const unsigned char *nat;
    int next, nt;
    while (1) {
        if (s->p >= s->end) return ST_ERROR;
        if ((*s->p & 0x7f) != T_PAD) break;
        if (*s->p & T_TRACK) return ST_HANDOFF;
        s->p++;
    }
    nat = s->p;
    next = *s->p;
    nt = next & 0x7f;
    if (nt == T_ARRAY || nt == T_HASH) {
        uint64_t n;
        int st;
        s->p++;
        if ((st = get_varint(s, &n, 1))) return st;
        if (nt == T_ARRAY) {
            if (n > LEFT(s)) return ST_ERROR;
            return array(aTHX_ s, slot, n, (next & T_TRACK) ? OFF(s, nat) : 0);
        }
        if (n > LEFT(s) / 2) return ST_ERROR;
        return hash(aTHX_ s, slot, n, (next & T_TRACK) ? OFF(s, nat) : 0);
    }
    if (nt == T_CANON_UNDEF || nt == T_TRUE || nt == T_FALSE) {
        if (next & T_TRACK) return ST_ERROR;
        s->p++;
        sv_setrv_inc(slot, nt == T_CANON_UNDEF ? &PL_sv_undef : nt == T_TRUE ? &PL_sv_yes : &PL_sv_no);
        return ST_OK;
    }
    {
        SV *inner = newSV(0);
        sv_setrv_noinc(slot, inner);
        return item(aTHX_ s, inner, 0, NULL);
    }
}

static int
float_value(pTHX_ dec_t *s, SV *slot, double x)
{
    if (s->rud1 && (x != x || x == (double)NV_INF || x == -(double)NV_INF)) return ST_ERROR;
    sv_setnv(slot, (NV)x);
    return ST_OK;
}

/* An integer inside a rud1 TYPED or RATIONAL (no sints there): magnitude
 * and sign; ST_HANDOFF for what is not a 64-bit integer item. */
static int
r_int(dec_t *s, uint64_t *u, int *neg)
{
    int t, st;
    if (s->p >= s->end) return ST_ERROR;
    t = *s->p;
    *neg = 0;
    if (t <= 0x0f) { *u = t; s->p++; return ST_OK; }
    if (t <= 0x1f) { *u = 32 - t; *neg = 1; s->p++; return ST_OK; }
    if (t == T_VARINT || t == T_NEG_VARINT) {
        s->p++;
        if ((st = get_varint(s, u, 0))) return st;
        if (t == T_NEG_VARINT) { if (!*u) return ST_ERROR; *neg = 1; }
        return ST_OK;
    }
    if (t == T_ZIGZAG) {
        uint64_t z;
        s->p++;
        if ((st = get_varint(s, &z, 0))) return st;
        *neg = (int)(z & 1);
        *u = (z & 1) ? (z >> 1) + 1 : z >> 1;
        return ST_OK;
    }
    return ST_HANDOFF;
}

/* rud1 TYPED: an f64 whose value is an integer or a rational that is
 * exactly a double becomes the double; anything else is the reference
 * code's. */
static int
r_typed(pTHX_ dec_t *s, SV *slot)
{
    const unsigned char *k;
    size_t kn;
    int utf8, fresh, st, t;
    uint64_t u;
    double x;
    int neg = 0;
    st = string_item(s, &k, &kn, &utf8, &fresh);
    if (st) return st;
    if (!utf8 || kn != 3 || memcmp(k, "f64", 3)) return ST_HANDOFF;
    if ((st = enter(s))) return st;
    s->depth--;
    if (s->p >= s->end) return ST_ERROR;
    t = *s->p;
    if (t == 0x36) {
        /* RATIONAL n/d: a double when d = 2**k and n is odd, |n| <= 2**53 */
        uint64_t d;
        int k = 0;
        s->p++;
        if ((st = r_int(s, &u, &neg))) return st;
        if (s->p >= s->end) return ST_ERROR;
        t = *s->p;
        if (t <= 0x0f) { d = t; s->p++; }
        else if (t == T_VARINT) {
            s->p++;
            if ((st = get_varint(s, &d, 0))) return st;
        }
        else return ST_HANDOFF;
        if (d < 2 || (d & (d - 1)) || !(u & 1) || u > (uint64_t)1 << 53) return ST_HANDOFF;
        while ((d >> k) != 1) k++;
        x = ldexp((double)u, -k);
        if (ldexp(x, k) != (double)u) return ST_HANDOFF;    /* rounded: no double */
        sv_setnv(slot, neg ? -x : x);
        return ST_OK;
    }
    if ((st = r_int(s, &u, &neg))) return st;
    /* exactly a double? */
    x = (double)u;
    if (x >= 18446744073709551616.0 || (uint64_t)x != u) return ST_HANDOFF;
    sv_setnv(slot, neg ? -x : x);
    return ST_OK;
}

static int
item(pTHX_ dec_t *s, SV *slot, int in_slot, SV **alias)
{
    const unsigned char *at;
    int tag, t, st;
    uint64_t off;
    if (STL_UNLIKELY(s->p >= s->end)) return ST_ERROR;
    at = s->p;
    tag = *s->p++;
    while (STL_UNLIKELY((tag & 0x7f) == T_PAD)) {
        if (tag & T_TRACK) return ST_HANDOFF;
        if (s->p >= s->end) return ST_ERROR;
        at = s->p;
        tag = *s->p++;
    }
    t = tag & 0x7f;
    off = OFF(s, at);
    if (tag & T_TRACK) {
        if (s->rud1) return ST_ERROR;
        if ((st = track(s, off, slot, K_SLOT))) return st;
    }
    if (t <= 0x0f) { sv_setiv(slot, t); return ST_OK; }
    if (t <= 0x1f) { sv_setiv(slot, t - 32); return ST_OK; }
    if (t >= T_SHORT_BINARY || t == T_BINARY || t == T_STR_UTF8) {
        const unsigned char *p;
        size_t n;
        int utf8;
        if ((st = read_string(s, t, off, &p, &n, &utf8))) return st;
        return string_value(aTHX_ s, slot, p, n, utf8, 0);
    }
    if (t >= T_ARRAYREF_0 && t < T_HASHREF_0) return array(aTHX_ s, slot, t - T_ARRAYREF_0, 0);
    if (t >= T_HASHREF_0 && t < T_SHORT_BINARY) return hash(aTHX_ s, slot, t - T_HASHREF_0, 0);
    switch (t) {
    case T_VARINT: {
        uint64_t u;
        if ((st = get_varint(s, &u, 0))) return st;
        sv_setuv(slot, (UV)u);
        return ST_OK;
    }
    case T_ZIGZAG: {
        uint64_t z;
        IV v;
        if ((st = get_varint(s, &z, 0))) return st;
        v = (z & 1) ? -(IV)(z >> 1) - 1 : (IV)(z >> 1);
        if (!s->rud1) { sv_setiv(slot, v); return ST_OK; }
        sv_setrv_noinc(slot, newSViv(v));
        sv_bless(slot, stash_of(aTHX_ &s->st_sint, "Steriol::Sint"));
        return ST_OK;
    }
    case T_NEG_VARINT: {
        uint64_t m;
        if ((st = get_varint(s, &m, 0))) return st;
        if (!m) return ST_ERROR;
        if (m > (uint64_t)IV_MAX + 1) return ST_HANDOFF;
        sv_setiv(slot, m == (uint64_t)IV_MAX + 1 ? IV_MIN : -(IV)m);
        return ST_OK;
    }
    case T_FLOAT: {
        float f;
        unsigned char b[4];
        if (LEFT(s) < 4) return ST_ERROR;
        memcpy(b, s->p, 4);
#if BYTEORDER == 0x4321 || BYTEORDER == 0x87654321
        { unsigned char x = b[0]; b[0] = b[3]; b[3] = x; x = b[1]; b[1] = b[2]; b[2] = x; }
#endif
        memcpy(&f, b, 4);
        s->p += 4;
        return float_value(aTHX_ s, slot, (double)f);
    }
    case T_DOUBLE: {
        double d;
        unsigned char b[8];
        if (LEFT(s) < 8) return ST_ERROR;
        memcpy(b, s->p, 8);
#if BYTEORDER == 0x4321 || BYTEORDER == 0x87654321
        { int i; for (i = 0; i < 4; i++) { unsigned char x = b[i]; b[i] = b[7 - i]; b[7 - i] = x; } }
#endif
        memcpy(&d, b, 8);
        s->p += 8;
        return float_value(aTHX_ s, slot, d);
    }
    case T_UNDEF:
        return ST_OK;
    case T_COPY: {
        uint64_t o;
        const unsigned char *p;
        size_t n;
        int utf8;
        if ((st = get_varint(s, &o, 1))) return st;
        if ((st = copy_string(s, o, &p, &n, &utf8))) return st;
        return string_value(aTHX_ s, slot, p, n, utf8, 1);
    }
    case T_NO:  sv_setsv(slot, &PL_sv_no);  return ST_OK;
    case T_YES: sv_setsv(slot, &PL_sv_yes); return ST_OK;
    case T_ARRAY:
    case T_HASH: {
        uint64_t n;
        if (!s->rud1) return ST_ERROR;
        if ((st = get_varint(s, &n, 1))) return st;
        if (t == T_ARRAY) {
            if (n > LEFT(s)) return ST_ERROR;
            return array(aTHX_ s, slot, n, 0);
        }
        if (n > LEFT(s) / 2) return ST_ERROR;
        return hash(aTHX_ s, slot, n, 0);
    }
    case T_EXTEND:
        return ST_HANDOFF;
    }
    if (s->rud1) {
        if (t == R_POS_INF) { sv_setnv(slot, NV_INF); return ST_OK; }
        if (t == R_NEG_INF) { sv_setnv(slot, -NV_INF); return ST_OK; }
        if (t == R_TYPED) return r_typed(aTHX_ s, slot);
        if (t == R_EXACT || t == 0x30 || t == 0x31 || t == 0x36 || t == 0x38) return ST_HANDOFF;
        return ST_ERROR;
    }
    switch (t) {
    case T_REFN:
        if ((st = enter(s))) return st;
        if ((st = refn(aTHX_ s, slot))) return st;
        s->depth--;
        return ST_OK;
    case T_REFP: {
        uint64_t o;
        stl_ent *e;
        if ((st = get_varint(s, &o, 1))) return st;
        e = stl_map_find(&s->tracked, o);
        if (!e) return ST_ERROR;
        sv_setrv_inc(slot, (SV *)e->p);
        return ST_OK;
    }
    case T_ALIAS: {
        uint64_t o;
        stl_ent *e;
        if (!in_slot || (tag & T_TRACK)) return ST_ERROR;
        if ((st = get_varint(s, &o, 1))) return st;
        e = stl_map_find(&s->tracked, o);
        if (!e || e->a != K_SLOT) return ST_ERROR;
        *alias = (SV *)e->p;
        return ST_OK;
    }
    case T_WEAKEN:
        if (s->p < s->end && (*s->p & 0x7f) == T_WEAKEN) return ST_ERROR;
        if ((st = enter(s))) return st;
        if ((st = item(aTHX_ s, slot, 0, NULL))) return st;
        s->depth--;
        if (!SvROK(slot)) return ST_ERROR;
        if (s->nweak == s->capweak) {
            size_t nc = s->capweak ? s->capweak * 2 : 16;
            SV **nw = (SV **)realloc(s->weak, nc * sizeof(SV *));
            if (!nw) return ST_HANDOFF;
            s->weak = nw;
            s->capweak = nc;
        }
        s->weak[s->nweak++] = SvREFCNT_inc_simple_NN(slot);
        return ST_OK;
    case T_OBJECT:
    case T_OBJECTV: {
        HV *stash;
        if (s->o->refuse_objects) return ST_ERROR;
        if (t == T_OBJECTV) {
            uint64_t o;
            stl_ent *e;
            if ((st = get_varint(s, &o, 1))) return st;
            e = stl_map_find(&s->classes, o);
            if (!e) return ST_ERROR;
            stash = (HV *)e->p;
        }
        else {
            const unsigned char *cat = s->p, *k;
            size_t kn;
            int utf8, fresh;
            stl_ent *e;
            if ((st = string_item(s, &k, &kn, &utf8, &fresh))) return st;
            if (!kn) return ST_ERROR;
            if (fresh && utf8 && !stl_utf8_valid(k, kn, NULL)) return ST_ERROR;
            if (kn > I32_MAX || memchr(k, 0, kn)) return ST_HANDOFF;
            stash = gv_stashpvn((const char *)k, (U32)kn, GV_ADD | (utf8 ? SVf_UTF8 : 0));
            if (!stash) return ST_HANDOFF;
            e = stl_map_get(&s->classes, OFF(s, cat));
            if (!e) return ST_HANDOFF;
            e->p = stash;
        }
        if ((st = enter(s))) return st;
        if ((st = item(aTHX_ s, slot, 0, NULL))) return st;
        s->depth--;
        if (!SvROK(slot)) return ST_ERROR;
        if (SvTYPE(SvRV(slot)) == SVt_REGEXP) return ST_HANDOFF;
        if (!s->o->no_bless) sv_bless(slot, stash);
        return ST_OK;
    }
    case T_CANON_UNDEF:
        return ST_OK;
    case T_TRUE:  sv_setsv(slot, &PL_sv_yes); return ST_OK;
    case T_FALSE: sv_setsv(slot, &PL_sv_no);  return ST_OK;
    case 0x24: case 0x31: case 0x32: case 0x33: case 0x38:
        return ST_HANDOFF;
    }
    return ST_ERROR;
}

/* Decodes one body, [start, end). */
static int
dec_body(pTHX_ dec_t *s, const unsigned char *start, const unsigned char *end, int stream, SV **out,
         size_t *stop)
{
    SV *root;
    int st;
    size_t i;
    s->p = start;
    s->end = end;
    s->base = start;
    s->depth = 0;
    if (start >= end) return ST_ERROR;
    s->sbits = (unsigned char *)calloc((size_t)(end - start) / 8 + 1, 1);
    if (!s->sbits) return ST_HANDOFF;
    root = sv_2mortal(newSV(0));
    st = item(aTHX_ s, root, 0, NULL);
    if (st) return st;
    if (!stream && s->p != s->end) return ST_ERROR;
    for (i = 0; i < s->nweak; i++) {
        SV *w = s->weak[i];
        if (!SvWEAKREF(w)) sv_rvweaken(w);
        if (!SvOK(w)) return ST_ERROR;
    }
    for (i = 0; i < s->nweak; i++) SvREFCNT_dec(s->weak[i]);
    s->nweak = 0;
    stl_map_free(&s->tracked);
    free(s->sbits);
    s->sbits = NULL;
    stl_map_free(&s->classes);
    *out = root;
    *stop = (size_t)(s->p - s->buf);
    return ST_OK;
}

/* Decodes the document at buf[0 .. len). Returns ST_OK with *data,
 * *header and *consumed set. */
static int
decode_doc(pTHX_ const dec_opt *o, const unsigned char *buf, size_t len, int want_body, int want_header,
           int stream, SV **data, SV **header, size_t *consumed)
{
    dec_t s;
    const unsigned char *p = buf, *end = buf + len;
    uint64_t slen;
    const unsigned char *sstart;
    int page, st;
    *data = *header = NULL;
    *consumed = 0;
    if (len < 4 || memcmp(buf, "=\xF3tl", 4)) return ST_ERROR;
    if (len < 6) return ST_ERROR;
    if (buf[4] != 0x01) return ST_ERROR;
    page = buf[5];
    if (page != PAGE_PERL && page != PAGE_RUD1) return ST_HANDOFF;
    p = buf + 6;
    if (stl_varint_get(&p, end, &slen) != STL_VI_OK) return ST_ERROR;
    if (slen > (uint64_t)(end - p)) return ST_ERROR;
    sstart = p;
    Zero(&s, 1, dec_t);
    s.o = o;
    s.buf = buf;
    s.rud1 = page == PAGE_RUD1;
    s.ordered = o->ordered_set ? o->ordered : s.rud1;
    ENTER;
    SAVEDESTRUCTOR_X(dec_free_destructor, &s);
    st = ST_OK;
    if (slen) {
        int bits = *p;
        if (bits & 0xfe) st = ST_ERROR;
        else if (bits & 1) {
            if (want_header) {
                size_t stop;
                st = dec_body(aTHX_ &s, p + 1, sstart + slen, 0, header, &stop);
            }
        }
        else if (slen > 1) st = ST_ERROR;
        p = sstart + slen;
    }
    if (!st && want_body) st = dec_body(aTHX_ &s, p, end, stream, data, consumed);
    dec_free(aTHX_ &s);
    LEAVE;
    return st;
}

/* ------------------------------------------------------------------ */
/* Calling the reference code                                         */
/* ------------------------------------------------------------------ */

static int
call_pp(pTHX_ const char *name, SV **args, int nargs, I32 flags)
{
    dSP;
    int i, n;
    PUSHMARK(SP);
    EXTEND(SP, nargs);
    for (i = 0; i < nargs; i++) PUSHs(args[i]);
    PUTBACK;
    n = call_pv(name, flags);
    return n;
}

static const enc_opt *
enc_opts(pTHX_ SV *self)
{
    SV **svp;
    if (!SvROK(self) || SvTYPE(SvRV(self)) != SVt_PVHV) return NULL;
    svp = hv_fetchs((HV *)SvRV(self), "_xs", 0);
    if (!svp || !SvPOK(*svp) || SvCUR(*svp) != sizeof(enc_opt)) return NULL;
    {
        const enc_opt *o = (const enc_opt *)SvPVX(*svp);
        return o->magic == ENC_MAGIC ? o : NULL;
    }
}

static const dec_opt *
dec_opts(pTHX_ SV *self)
{
    SV **svp;
    if (!SvROK(self) || SvTYPE(SvRV(self)) != SVt_PVHV) return NULL;
    svp = hv_fetchs((HV *)SvRV(self), "_xs", 0);
    if (!svp || !SvPOK(*svp) || SvCUR(*svp) != sizeof(dec_opt)) return NULL;
    {
        const dec_opt *o = (const dec_opt *)SvPVX(*svp);
        return o->magic == DEC_MAGIC ? o : NULL;
    }
}

/* The bytes of a document argument, downgraded; NULL when that is not
 * possible (the reference code then gives the error). */
static const unsigned char *
doc_bytes(pTHX_ SV *blob, STRLEN *len)
{
    if (!SvOK(blob) || SvROK(blob) || SvGMAGICAL(blob)) return NULL;
    if (!SvPOK(blob)) return NULL;
    if (SvUTF8(blob)) {
        SV *c = sv_2mortal(newSVsv(blob));
        if (!sv_utf8_downgrade(c, 1)) return NULL;
        *len = SvCUR(c);
        return (const unsigned char *)SvPVX(c);
    }
    *len = SvCUR(blob);
    return (const unsigned char *)SvPVX(blob);
}

static void
readonly_pass(pTHX_ const dec_opt *o, SV *root)
{
    SV *args[3];
    if (!root || !(o->set_readonly || o->set_readonly_scalars)) return;
    args[0] = root;
    args[1] = o->set_readonly ? &PL_sv_no : &PL_sv_yes;
    args[2] = sv_2mortal(newRV_noinc((SV *)newHV()));
    {
        dSP;
        ENTER;
        SAVETMPS;
        call_pp(aTHX_ "Steriol::Decoder::PP::_readonly", args, 3, G_DISCARD);
        FREETMPS;
        LEAVE;
        PERL_UNUSED_VAR(sp);
    }
}

MODULE = Steriol::XS    PACKAGE = Steriol::XS

PROTOTYPES: DISABLE

SV *
_enc_opts(SV *self)
  CODE:
  {
    enc_opt o;
    HV *hv;
    if (!SvROK(self) || SvTYPE(SvRV(self)) != SVt_PVHV) croak("Steriol: internal: not an encoder");
    hv = (HV *)SvRV(self);
    Zero(&o, 1, enc_opt);
    o.magic = ENC_MAGIC;
    o.page = (int)opt_iv(aTHX_ hv, "page", 0);
    o.sort_keys = (int)opt_iv(aTHX_ hv, "sort_keys", 0);
    o.canonical_refs = opt_true(aTHX_ hv, "canonical_refs");
    o.no_shared_hashkeys = opt_true(aTHX_ hv, "no_shared_hashkeys");
    o.dedupe = opt_true(aTHX_ hv, "dedupe_strings");
    o.aliased = opt_true(aTHX_ hv, "aliased_dedupe_strings");
    o.croak_on_bless = opt_true(aTHX_ hv, "croak_on_bless");
    o.refuse_objects = opt_true(aTHX_ hv, "refuse_objects");
    o.no_bless = opt_true(aTHX_ hv, "no_bless_objects");
    o.freeze_cb = opt_true(aTHX_ hv, "freeze_callbacks");
    o.undef_unknown = opt_true(aTHX_ hv, "undef_unknown");
    o.stringify_unknown = opt_true(aTHX_ hv, "stringify_unknown");
    o.maxd = opt_iv(aTHX_ hv, "max_recursion_depth", 10000);
    {
        SV **t = hv_fetchs(hv, "threads", 0);
        o.threads = resolve_threads(aTHX_ t ? *t : NULL);
    }
    RETVAL = newSVpvn((const char *)&o, sizeof o);
  }
  OUTPUT:
    RETVAL

SV *
_dec_opts(SV *self)
  CODE:
  {
    dec_opt o;
    HV *hv;
    SV **svp;
    if (!SvROK(self) || SvTYPE(SvRV(self)) != SVt_PVHV) croak("Steriol: internal: not a decoder");
    hv = (HV *)SvRV(self);
    Zero(&o, 1, dec_opt);
    o.magic = DEC_MAGIC;
    o.refuse_objects = opt_true(aTHX_ hv, "refuse_objects");
    o.no_bless = opt_true(aTHX_ hv, "no_bless_objects");
    svp = hv_fetchs(hv, "ordered_hashes", 0);
    if (svp && SvOK(*svp)) { o.ordered_set = 1; o.ordered = SvTRUE(*svp); }
    o.set_readonly = opt_true(aTHX_ hv, "set_readonly");
    o.set_readonly_scalars = opt_true(aTHX_ hv, "set_readonly_scalars");
    o.incremental = opt_true(aTHX_ hv, "incremental");
    o.maxd = opt_iv(aTHX_ hv, "max_recursion_depth", 10000);
    o.max_hash = opt_iv(aTHX_ hv, "max_num_hash_entries", 0);
    o.max_array = opt_iv(aTHX_ hv, "max_num_array_entries", 0);
    o.max_string = opt_iv(aTHX_ hv, "max_string_length", 0);
    {
        SV **t = hv_fetchs(hv, "threads", 0);
        o.threads = resolve_threads(aTHX_ t ? *t : NULL);
    }
    RETVAL = newSVpvn((const char *)&o, sizeof o);
  }
  OUTPUT:
    RETVAL

void
_stats()
  PPCODE:
    EXTEND(SP, 4);
    mPUSHi(stat_enc_handoff);
    mPUSHi(stat_enc_error);
    mPUSHi(stat_dec_handoff);
    mPUSHi(stat_dec_error);

void
_reset_stats()
  CODE:
    stat_enc_handoff = stat_enc_error = stat_dec_handoff = stat_dec_error = 0;

int
_threads_built()
  CODE:
#ifdef STERIOL_NO_THREADS
    RETVAL = 0;
#else
    RETVAL = 1;
#endif
  OUTPUT:
    RETVAL

MODULE = Steriol::XS    PACKAGE = Steriol::Encoder::XS

void
encode(SV *self, SV *data, SV *header = NULL)
  PPCODE:
  {
    const enc_opt *o = enc_opts(aTHX_ self);
    SV *out = NULL;
    int status = ST_HANDOFF;
    if (o && (o->page == PAGE_PERL || o->page == PAGE_RUD1) && !(o->aliased && o->page == PAGE_PERL))
        out = encode_doc(aTHX_ o, data, header, &status);
    if (out) {
        ST(0) = out;
        XSRETURN(1);
    }
    if (status == ST_ERROR) stat_enc_error++; else stat_enc_handoff++;
    {
        SV *args[3];
        int n;
        args[0] = self; args[1] = data; args[2] = header;
        PUTBACK;
        n = call_pp(aTHX_ "Steriol::Encoder::PP::encode", args, header ? 3 : 2, G_SCALAR);
        SPAGAIN;
        XSRETURN(n);
    }
  }

MODULE = Steriol::XS    PACKAGE = Steriol::Decoder::XS

void
_decode(SV *self, SV *blob, SV *wbsv, SV *whsv, SV *offsv = NULL, SV *streamsv = NULL)
  PPCODE:
  {
    const dec_opt *o = dec_opts(aTHX_ self);
    STRLEN len = 0, off = 0;
    const unsigned char *buf = NULL;
    SV *data = NULL, *header = NULL;
    size_t consumed = 0;
    int st = ST_HANDOFF;
    int want_body = SvTRUE(wbsv), want_header = SvTRUE(whsv);
    int stream = streamsv && SvTRUE(streamsv);
    if (offsv && SvOK(offsv)) off = (STRLEN)SvUV(offsv);
    if (o) buf = doc_bytes(aTHX_ blob, &len);
    if (buf && off <= len)
        st = decode_doc(aTHX_ o, buf + off, len - off, want_body, want_header, stream,
                        &data, &header, &consumed);
    if (st == ST_OK) {
        readonly_pass(aTHX_ o, header);
        if (want_body) readonly_pass(aTHX_ o, data);
        EXTEND(SP, 3);
        PUSHs(data ? data : &PL_sv_undef);
        PUSHs(header ? header : &PL_sv_undef);
        mPUSHu(consumed);
        XSRETURN(3);
    }
    if (st == ST_ERROR) stat_dec_error++; else stat_dec_handoff++;
    {
        SV *args[6];
        int n;
        args[0] = self; args[1] = blob;
        args[2] = wbsv;
        args[3] = whsv;
        args[4] = offsv ? offsv : sv_2mortal(newSViv(0));
        args[5] = sv_2mortal(newSViv(stream));
        PUTBACK;
        n = call_pp(aTHX_ "Steriol::Decoder::PP::_decode", args, 6, G_LIST);
        SPAGAIN;
        XSRETURN(n);
    }
  }

void
decode(SV *self, SV *blob, ...)
  PPCODE:
  {
    const dec_opt *o = dec_opts(aTHX_ self);
    STRLEN len = 0;
    const unsigned char *buf = NULL;
    SV *data = NULL, *header = NULL;
    size_t consumed = 0;
    int st = ST_HANDOFF;
    if (o && !o->incremental) buf = doc_bytes(aTHX_ blob, &len);
    if (buf) st = decode_doc(aTHX_ o, buf, len, 1, 0, 0, &data, &header, &consumed);
    if (st == ST_OK) {
        readonly_pass(aTHX_ o, data);
        (void)hv_stores((HV *)SvRV(self), "_consumed", newSVuv(consumed));
        if (items > 2) sv_setsv(ST(2), data);
        ST(0) = data;
        XSRETURN(1);
    }
    if (o && !o->incremental) {
        if (st == ST_ERROR) stat_dec_error++; else stat_dec_handoff++;
    }
    {
        SV *args[3];
        int n, i;
        for (i = 0; i < items && i < 3; i++) args[i] = ST(i);
        PUTBACK;
        n = call_pp(aTHX_ "Steriol::Decoder::PP::decode", args, items < 3 ? items : 3, G_SCALAR);
        SPAGAIN;
        XSRETURN(n);
    }
  }
