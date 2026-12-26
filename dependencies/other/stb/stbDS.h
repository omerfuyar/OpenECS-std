// the standard plugins' glue header for stb_ds: it sets stb_ds to use C's assertions, which it leaves out without this; include it instead of stb_ds.h,
// and define STB_DS_IMPLEMENTATION in one file of each plugin

#include <assert.h>

#define STBDS_ASSERT(condition) assert(condition)

#include "stb_ds.h"

// hmdel and shdel give a field's offset, a ptrdiff_t, where a size_t goes; clang warns of the sign with -Wconversion where long long is ptrdiff_t, as on Windows
#undef STBDS_OFFSETOF
#define STBDS_OFFSETOF(var, field) ((size_t)((char *)&(var)->field - (char *)(var)))
