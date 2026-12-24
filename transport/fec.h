// macrdp: Reed-Solomon parity for the pieces of a message, so that a lost
// datagram can be worked out from the others instead of being sent again.
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define FEC_MAX_DATA 160
#define FEC_MAX_PARITY 64

// One parity piece (row 0 to FEC_MAX_PARITY - 1) of count data pieces of size
// bytes each. lengths[i] may be shorter than size: the rest counts as zeros.
void fec_parity(const uint8_t* const* data, const size_t* lengths, int count, size_t size, int row, uint8_t* out);

// Works out the missing data pieces. have[i] says whether data[i] is there;
// parity holds the rows there are (rows[], at least as many as are missing).
// Missing ones are written to data[i], which must have room for size bytes.
bool fec_recover(uint8_t* const* data, const size_t* lengths, const bool* have, int count, size_t size,
                 const uint8_t* const* parity, const int* rows, int parityCount);
