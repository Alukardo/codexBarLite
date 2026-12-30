#include <stddef.h>

unsigned long long ZSTD_decompressBound(const void *src, size_t size);
size_t ZSTD_decompress(void *dst, size_t capacity, const void *src, size_t size);
unsigned ZSTD_isError(size_t result);
