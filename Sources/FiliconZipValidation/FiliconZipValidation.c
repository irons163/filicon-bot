#include "FiliconZipValidation.h"
#include <limits.h>
#include <zlib.h>

int filicon_validate_zip_payload(const uint8_t *input, size_t input_size,
                                 uint16_t method, uint64_t expected_size,
                                 uint32_t expected_crc) {
    if (input_size > UINT_MAX) return 0;
    uLong checksum = crc32(0L, Z_NULL, 0);
    if (method == 0) {
        if (input_size != expected_size) return 0;
        checksum = crc32(checksum, input, (uInt)input_size);
        return checksum == expected_crc;
    }
    if (method != 8) return 0;
    z_stream stream = {0};
    if (inflateInit2(&stream, -MAX_WBITS) != Z_OK) return 0;
    stream.next_in = (Bytef *)input;
    stream.avail_in = (uInt)input_size;
    uint8_t output[32768];
    uint64_t total = 0;
    int valid = 0;
    for (;;) {
        stream.next_out = output;
        stream.avail_out = sizeof(output);
        uInt before = stream.avail_in;
        int result = inflate(&stream, Z_NO_FLUSH);
        size_t produced = sizeof(output) - stream.avail_out;
        if (produced > expected_size - total) break;
        total += produced;
        checksum = crc32(checksum, output, (uInt)produced);
        if (result == Z_STREAM_END) {
            valid = stream.avail_in == 0 && total == expected_size && checksum == expected_crc;
            break;
        }
        if (result != Z_OK || (produced == 0 && stream.avail_in == before)) break;
    }
    inflateEnd(&stream);
    return valid;
}
