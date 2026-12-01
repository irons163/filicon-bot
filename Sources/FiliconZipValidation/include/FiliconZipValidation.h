#ifndef FILICON_ZIP_VALIDATION_H
#define FILICON_ZIP_VALIDATION_H
#include <stddef.h>
#include <stdint.h>

// Returns 1 only if the entire stored/raw-deflate stream has precisely the
// declared output size and CRC. Output is discarded in bounded chunks.
int filicon_validate_zip_payload(const uint8_t *input, size_t input_size,
                                 uint16_t method, uint64_t expected_size,
                                 uint32_t expected_crc);
#endif
