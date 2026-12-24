// macrdp: AES-256-GCM for dglink.h, with OpenSSL.

#include "crypto_openssl.h"

#include <openssl/evp.h>
#include <stdlib.h>

struct dgcrypto
{
	EVP_CIPHER_CTX *send, *receive;
};

dgcrypto* dgcrypto_new(const uint8_t sendKey[DG_KEY_SIZE], const uint8_t receiveKey[DG_KEY_SIZE])
{
	dgcrypto* c = calloc(1, sizeof(dgcrypto));
	c->send = EVP_CIPHER_CTX_new();
	c->receive = EVP_CIPHER_CTX_new();
	if (EVP_EncryptInit_ex(c->send, EVP_aes_256_gcm(), NULL, sendKey, NULL) != 1 ||
	    EVP_DecryptInit_ex(c->receive, EVP_aes_256_gcm(), NULL, receiveKey, NULL) != 1)
	{
		dgcrypto_free(c);
		return NULL;
	}
	return c;
}

void dgcrypto_free(dgcrypto* c)
{
	if (!c)
		return;
	EVP_CIPHER_CTX_free(c->send);
	EVP_CIPHER_CTX_free(c->receive);
	free(c);
}

bool dgcrypto_seal(dgcrypto* c, const uint8_t* nonce, const uint8_t* aad, size_t aadSize, const uint8_t* in, size_t n, uint8_t* out)
{
	int k = 0;
	return EVP_EncryptInit_ex(c->send, NULL, NULL, NULL, nonce) == 1 &&
	       EVP_EncryptUpdate(c->send, NULL, &k, aad, (int)aadSize) == 1 &&
	       EVP_EncryptUpdate(c->send, out, &k, in, (int)n) == 1 && k == (int)n &&
	       EVP_EncryptFinal_ex(c->send, out + n, &k) == 1 &&
	       EVP_CIPHER_CTX_ctrl(c->send, EVP_CTRL_GCM_GET_TAG, DG_TAG_SIZE, out + n) == 1;
}

bool dgcrypto_open(dgcrypto* c, const uint8_t* nonce, const uint8_t* aad, size_t aadSize, const uint8_t* in, size_t n, uint8_t* out)
{
	if (n < DG_TAG_SIZE)
		return false;
	n -= DG_TAG_SIZE;
	int k = 0;
	return EVP_DecryptInit_ex(c->receive, NULL, NULL, NULL, nonce) == 1 &&
	       EVP_DecryptUpdate(c->receive, NULL, &k, aad, (int)aadSize) == 1 &&
	       EVP_DecryptUpdate(c->receive, out, &k, in, (int)n) == 1 && k == (int)n &&
	       EVP_CIPHER_CTX_ctrl(c->receive, EVP_CTRL_GCM_SET_TAG, DG_TAG_SIZE, (void*)(in + n)) == 1 &&
	       EVP_DecryptFinal_ex(c->receive, out + n, &k) == 1;
}
