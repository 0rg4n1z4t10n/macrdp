// macrdp: AES-256-GCM for dglink.h, with OpenSSL.
#pragma once

#include "dgram.h"

typedef struct dgcrypto dgcrypto;
dgcrypto* dgcrypto_new(const uint8_t sendKey[DG_KEY_SIZE], const uint8_t receiveKey[DG_KEY_SIZE]);
void dgcrypto_free(dgcrypto* c);
bool dgcrypto_seal(dgcrypto* c, const uint8_t* nonce, const uint8_t* aad, size_t aadSize, const uint8_t* in, size_t n, uint8_t* out);
bool dgcrypto_open(dgcrypto* c, const uint8_t* nonce, const uint8_t* aad, size_t aadSize, const uint8_t* in, size_t n, uint8_t* out);
