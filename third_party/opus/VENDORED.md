# libopus 1.5.2 (vendored)

From https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz
(SHA-256 65c1d2f78b9f2fb20082c38cbe47c951ad5839345876e46941612ee87f9a7ce1, as listed in the release's SHA256SUMS.txt).
License: COPYING (BSD-3-Clause).

Only what a float build needs: the sources listed in opus_sources.mk (OPUS_SOURCES, OPUS_SOURCES_FLOAT),
celt_sources.mk (CELT_SOURCES), silk_sources.mk (SILK_SOURCES, SILK_SOURCES_FLOAT) and the headers next to
them. Left out: the neural-network extensions (dnn/, off by default), CPU-specific optimizations
(celt/arm, celt/x86, silk/arm, silk/x86), fixed-point code, tests and build files.

Built with `-DOPUS_BUILD -DUSE_ALLOCA -DHAVE_LRINTF -DHAVE_LRINT` by host/build.rs and client/Makefile.
