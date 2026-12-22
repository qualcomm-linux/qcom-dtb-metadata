#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
#
# lzma_edk2.py
#
# Self-contained LZMA compressor that emits the exact ".lzma" (lzma_alone)
# byte layout that EDK2 BaseTools/LzmaCompress produces and that the UEFI
# firmware LZMA decompressor (LZMA SDK LzmaDecode, e.g. LzmaUefiDecompress)
# expects:
#
#     byte 0      : LZMA properties   = (pb*5 + lp)*9 + lc   (0x5D for 3/0/2)
#     bytes 1-4   : dictionary size   (uint32, little-endian)
#     bytes 5-12  : uncompressed size (uint64, little-endian)  <-- REAL size
#     bytes 13..  : raw LZMA1 stream
#
# Why not just use `xz`/`lzma`/python FORMAT_ALONE?
#   Those streaming encoders write the uncompressed-size field as
#   0xFFFFFFFFFFFFFFFF ("unknown") and rely on a trailing end-of-stream
#   marker. The firmware decompressor reads that 8-byte field up-front to
#   allocate the output buffer, so an "unknown" size makes it allocate
#   SIZE_MAX and fail. This tool writes the *real* size, matching
#   LzmaCompress. Output has been verified to round-trip through
#   `LzmaCompress -d` (the same LZMA SDK decoder the firmware uses).
#
# Usage:
#   lzma_edk2.py <input-file> <output-file>
#
# Requires: python3 built with the stdlib `lzma` module (liblzma). If that is
# unavailable, use an `LzmaCompress` binary instead.

import lzma
import struct
import sys

# LZMA parameters. These match EDK2 LzmaCompress defaults; keeping lc/lp at
# their defaults also keeps the decoder probability table small enough for the
# firmware's fixed scratch buffer.
LC = 3
LP = 0
PB = 2
DICT_SIZE = 1 << 24  # 16 MiB, matches EDK2 LzmaCompress default dictionary


def compress(raw):
    """Return `raw` compressed in the EDK2-compatible .lzma layout."""
    # FORMAT_RAW emits only the bare LZMA1 stream (no container header). We
    # prepend our own 13-byte header carrying the real uncompressed size.
    filters = [{
        "id": lzma.FILTER_LZMA1,
        "lc": LC,
        "lp": LP,
        "pb": PB,
        "dict_size": DICT_SIZE,
    }]
    body = lzma.compress(raw, format=lzma.FORMAT_RAW, filters=filters)

    props0 = (PB * 5 + LP) * 9 + LC
    header = bytes([props0]) + struct.pack("<I", DICT_SIZE) + struct.pack("<Q", len(raw))
    return header + body


def main(argv):
    if len(argv) != 3:
        sys.stderr.write("usage: %s <input-file> <output-file>\n" % argv[0])
        return 2

    with open(argv[1], "rb") as fh:
        raw = fh.read()

    blob = compress(raw)

    with open(argv[2], "wb") as fh:
        fh.write(blob)

    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
