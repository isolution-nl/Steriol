/* SPDX-License-Identifier: MIT */
/*
 * steriol_codec.h - document compression for Steriol's XS backend.
 *
 * Copyright (c) 2026 Ruud H.G. van Tol. Released under the MIT License.
 *
 * Written from the Steriol specification (Steriol::Spec) and the public
 * APIs of the system's compression libraries; no code is taken from any
 * other project, and no library is bundled.
 *
 * Three methods, by Sereal's numbering of the document types:
 *   STL_Z_SNAPPY (2)  Snappy, through libsnappy's C API (snappy-c.h),
 *   STL_Z_ZLIB   (3)  zlib (RFC 1950: header and Adler-32 trailer),
 *   STL_Z_ZSTD   (4)  Zstandard, one frame with its content size.
 * Each is built when Makefile.PL found its library and defined
 * STERIOL_HAVE_SNAPPY, STERIOL_HAVE_ZLIB or STERIOL_HAVE_ZSTD; without it
 * the functions say so (STL_Z_MISSING), and the caller names the method
 * in its error.
 *
 * Nothing here touches Perl values. Include it before perl.h, as
 * steriol_core.h.
 */
#ifndef STERIOL_CODEC_H
#define STERIOL_CODEC_H

#ifdef PERL_REVISION
#  error "include steriol_codec.h before perl.h"
#endif

#include <stddef.h>
#include <stdint.h>
#include <string.h>

#ifdef STERIOL_HAVE_SNAPPY
#  include <snappy-c.h>
#endif
#ifdef STERIOL_HAVE_ZLIB
#  include <zlib.h>
#endif
#ifdef STERIOL_HAVE_ZSTD
#  include <zstd.h>
#endif

#define STL_Z_SNAPPY 2
#define STL_Z_ZLIB   3
#define STL_Z_ZSTD   4

enum {
    STL_Z_OK = 0,
    STL_Z_MISSING,     /* not built: no library */
    STL_Z_FAILED,      /* the library reports an error (compressing) */
    STL_Z_CORRUPT,     /* the compressed bytes are not valid */
    STL_Z_LENGTH,      /* they decompress to another length than stated */
    STL_Z_TRAILING,    /* bytes after the end of the compressed stream */
    STL_Z_NOSIZE       /* zstd: the frame does not state its content size */
};

static const char *
stl_z_name(int method)
{
    switch (method) {
    case STL_Z_SNAPPY: return "Snappy";
    case STL_Z_ZLIB:   return "zlib";
    case STL_Z_ZSTD:   return "Zstandard";
    default:           return "unknown";
    }
}

static int
stl_z_built(int method)
{
    switch (method) {
#ifdef STERIOL_HAVE_SNAPPY
    case STL_Z_SNAPPY: return 1;
#endif
#ifdef STERIOL_HAVE_ZLIB
    case STL_Z_ZLIB: return 1;
#endif
#ifdef STERIOL_HAVE_ZSTD
    case STL_Z_ZSTD: return 1;
#endif
    default: return 0;
    }
}

/* The most bytes compressing n bytes can give (0: not built). */
static size_t
stl_z_bound(int method, size_t n)
{
    switch (method) {
#ifdef STERIOL_HAVE_SNAPPY
    case STL_Z_SNAPPY: return snappy_max_compressed_length(n);
#endif
#ifdef STERIOL_HAVE_ZLIB
    case STL_Z_ZLIB: return (size_t)compressBound((uLong)n);
#endif
#ifdef STERIOL_HAVE_ZSTD
    case STL_Z_ZSTD: return ZSTD_compressBound(n);
#endif
    default: (void)n; return 0;
    }
}

/* Compresses in[0 .. n) into out (room for stl_z_bound bytes); *outlen is
 * set. level: zlib 1 to 9, zstd 1 to 22; Snappy has none. */
static int
stl_z_compress(int method, int level, const unsigned char *in, size_t n,
               unsigned char *out, size_t cap, size_t *outlen)
{
    (void)level; (void)in; (void)n; (void)out; (void)cap; (void)outlen;
    switch (method) {
#ifdef STERIOL_HAVE_SNAPPY
    case STL_Z_SNAPPY: {
        size_t m = cap;
        if (snappy_compress((const char *)in, n, (char *)out, &m) != SNAPPY_OK) return STL_Z_FAILED;
        *outlen = m;
        return STL_Z_OK;
    }
#endif
#ifdef STERIOL_HAVE_ZLIB
    case STL_Z_ZLIB: {
        uLongf m = (uLongf)cap;
        if (compress2(out, &m, in, (uLong)n, level) != Z_OK) return STL_Z_FAILED;
        *outlen = (size_t)m;
        return STL_Z_OK;
    }
#endif
#ifdef STERIOL_HAVE_ZSTD
    case STL_Z_ZSTD: {
        /* ZSTD_compress writes the content size into the frame header */
        size_t m = ZSTD_compress(out, cap, in, n, level);
        if (ZSTD_isError(m)) return STL_Z_FAILED;
        *outlen = m;
        return STL_Z_OK;
    }
#endif
    default: return STL_Z_MISSING;
    }
}

/* The length a compressed blob states for its content, where the blob
 * itself states it (Snappy's preamble, zstd's frame header). */
static int
stl_z_content_size(int method, const unsigned char *in, size_t n, uint64_t *size)
{
    (void)in; (void)n; (void)size;
    switch (method) {
#ifdef STERIOL_HAVE_SNAPPY
    case STL_Z_SNAPPY: {
        size_t m;
        if (snappy_uncompressed_length((const char *)in, n, &m) != SNAPPY_OK) return STL_Z_CORRUPT;
        *size = (uint64_t)m;
        return STL_Z_OK;
    }
#endif
#ifdef STERIOL_HAVE_ZSTD
    case STL_Z_ZSTD: {
        unsigned long long m = ZSTD_getFrameContentSize(in, n);
        if (m == ZSTD_CONTENTSIZE_ERROR) return STL_Z_CORRUPT;
        if (m == ZSTD_CONTENTSIZE_UNKNOWN) return STL_Z_NOSIZE;
        *size = (uint64_t)m;
        return STL_Z_OK;
    }
#endif
#ifdef STERIOL_HAVE_ZLIB
    case STL_Z_ZLIB: return STL_Z_NOSIZE;    /* the document states it */
#endif
    default: return STL_Z_MISSING;
    }
}

/* Decompresses the whole of in[0 .. n), which must give exactly size
 * bytes, into out. */
static int
stl_z_decompress(int method, const unsigned char *in, size_t n, unsigned char *out, size_t size)
{
    (void)in; (void)n; (void)out; (void)size;
    switch (method) {
#ifdef STERIOL_HAVE_SNAPPY
    case STL_Z_SNAPPY: {
        size_t m = size;
        if (snappy_validate_compressed_buffer((const char *)in, n) != SNAPPY_OK) return STL_Z_CORRUPT;
        if (snappy_uncompress((const char *)in, n, (char *)out, &m) != SNAPPY_OK) return STL_Z_CORRUPT;
        return m == size ? STL_Z_OK : STL_Z_LENGTH;
    }
#endif
#ifdef STERIOL_HAVE_ZLIB
    case STL_Z_ZLIB: {
        /* inflate in pieces (uInt counts), with one spare byte of room
         * past size, to see a stream that is longer than stated */
        z_stream z;
        int rc;
        size_t got = 0, used = 0;
        unsigned char spare;
        memset(&z, 0, sizeof z);
        if (inflateInit(&z) != Z_OK) return STL_Z_FAILED;
        for (;;) {
            size_t in_left = n - used, out_left = size - got;
            z.next_in = (Bytef *)(in + used);
            z.avail_in = in_left > 0x40000000u ? 0x40000000u : (uInt)in_left;
            if (out_left) {
                z.next_out = out + got;
                z.avail_out = out_left > 0x40000000u ? 0x40000000u : (uInt)out_left;
            }
            else { z.next_out = &spare; z.avail_out = 1; }
            rc = inflate(&z, Z_NO_FLUSH);
            used = (size_t)(z.next_in - (Bytef *)in);
            if (out_left) got = (size_t)(z.next_out - out);
            else if (z.avail_out == 0) { inflateEnd(&z); return STL_Z_LENGTH; }
            if (rc == Z_STREAM_END) break;
            if (rc != Z_OK) { inflateEnd(&z); return STL_Z_CORRUPT; }
        }
        inflateEnd(&z);
        if (got != size) return STL_Z_LENGTH;
        if (used != n) return STL_Z_TRAILING;
        return STL_Z_OK;
    }
#endif
#ifdef STERIOL_HAVE_ZSTD
    case STL_Z_ZSTD: {
        size_t fs = ZSTD_findFrameCompressedSize(in, n), m;
        if (ZSTD_isError(fs)) return STL_Z_CORRUPT;
        if (fs != n) return STL_Z_TRAILING;
        m = ZSTD_decompress(out, size, in, n);
        if (ZSTD_isError(m)) return STL_Z_CORRUPT;
        return m == size ? STL_Z_OK : STL_Z_LENGTH;
    }
#endif
    default: return STL_Z_MISSING;
    }
}

#endif /* STERIOL_CODEC_H */
