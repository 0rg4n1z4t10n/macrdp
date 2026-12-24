// macrdp: Reed-Solomon parity over GF(256) with a Cauchy matrix: any count of
// the count + parity pieces give back the data.

#include "fec.h"

#include <pthread.h>
#include <string.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#elif defined(__x86_64__)
#include <tmmintrin.h>
#endif

static uint8_t g_log[256], g_exp[512];
static pthread_once_t g_once = PTHREAD_ONCE_INIT;

static void tables(void)
{
	unsigned x = 1;
	for (int i = 0; i < 255; i++)
	{
		g_exp[i] = g_exp[i + 255] = (uint8_t)x;
		g_log[x] = (uint8_t)i;
		x <<= 1;
		if (x & 0x100)
			x ^= 0x11d;
	}
}

static inline uint8_t mul(uint8_t a, uint8_t b)
{
	return a && b ? g_exp[g_log[a] + g_log[b]] : 0;
}
static inline uint8_t inv(uint8_t a)
{
	return g_exp[255 - g_log[a]];
}
// Rows and columns never share a number, as FEC_MAX_DATA + FEC_MAX_PARITY <= 256.
static inline uint8_t cell(int row, int column)
{
	return inv((uint8_t)((255 - row) ^ column));
}

// out ^= c * in
#if defined(__x86_64__)
__attribute__((target("ssse3")))
#endif
static void
muladd(uint8_t* out, const uint8_t* in, size_t n, uint8_t c)
{
	if (!c)
		return;
	uint8_t lo[16], hi[16];
	for (int i = 0; i < 16; i++)
	{
		lo[i] = mul(c, (uint8_t)i);
		hi[i] = mul(c, (uint8_t)(i << 4));
	}
	size_t i = 0;
#if defined(__aarch64__)
	const uint8x16_t l = vld1q_u8(lo), h = vld1q_u8(hi), m = vdupq_n_u8(15);
	for (; i + 16 <= n; i += 16)
	{
		const uint8x16_t v = vld1q_u8(in + i);
		const uint8x16_t p = veorq_u8(vqtbl1q_u8(l, vandq_u8(v, m)), vqtbl1q_u8(h, vshrq_n_u8(v, 4)));
		vst1q_u8(out + i, veorq_u8(vld1q_u8(out + i), p));
	}
#elif defined(__x86_64__)
	const __m128i l = _mm_loadu_si128((const __m128i*)lo), h = _mm_loadu_si128((const __m128i*)hi), m = _mm_set1_epi8(15);
	for (; i + 16 <= n; i += 16)
	{
		const __m128i v = _mm_loadu_si128((const __m128i*)(in + i));
		const __m128i p = _mm_xor_si128(_mm_shuffle_epi8(l, _mm_and_si128(v, m)),
		                                _mm_shuffle_epi8(h, _mm_and_si128(_mm_srli_epi64(v, 4), m)));
		_mm_storeu_si128((__m128i*)(out + i), _mm_xor_si128(_mm_loadu_si128((const __m128i*)(out + i)), p));
	}
#endif
	for (; i < n; i++)
		out[i] ^= lo[in[i] & 15] ^ hi[in[i] >> 4];
}

void fec_parity(const uint8_t* const* data, const size_t* lengths, int count, size_t size, int row, uint8_t* out)
{
	pthread_once(&g_once, tables);
	memset(out, 0, size);
	for (int i = 0; i < count; i++)
		muladd(out, data[i], lengths[i], cell(row, i));
}

bool fec_recover(uint8_t* const* data, const size_t* lengths, const bool* have, int count, size_t size,
                 const uint8_t* const* parity, const int* rows, int parityCount)
{
	pthread_once(&g_once, tables);
	int missing[FEC_MAX_PARITY], n = 0;
	for (int i = 0; i < count; i++)
	{
		if (have[i])
			continue;
		if (n == parityCount || n == FEC_MAX_PARITY)
			return false;
		missing[n++] = i;
	}
	if (!n)
		return true;

	// The inverse of the part of the matrix that the missing pieces are in.
	uint8_t a[FEC_MAX_PARITY][2 * FEC_MAX_PARITY];
	for (int r = 0; r < n; r++)
	{
		for (int c = 0; c < n; c++)
		{
			a[r][c] = cell(rows[r], missing[c]);
			a[r][n + c] = r == c;
		}
	}
	for (int c = 0; c < n; c++)
	{
		int p = c;
		while (p < n && !a[p][c])
			p++;
		if (p == n)
			return false;
		if (p != c)
		{
			for (int k = 0; k < 2 * n; k++)
			{
				const uint8_t t = a[p][k];
				a[p][k] = a[c][k];
				a[c][k] = t;
			}
		}
		const uint8_t f = inv(a[c][c]);
		for (int k = 0; k < 2 * n; k++)
			a[c][k] = mul(a[c][k], f);
		for (int r = 0; r < n; r++)
		{
			const uint8_t g = a[r][c];
			if (r == c || !g)
				continue;
			for (int k = 0; k < 2 * n; k++)
				a[r][k] ^= mul(g, a[c][k]);
		}
	}

	// data[missing] = inverse * (parity ^ what the pieces there are add to it)
	for (int m = 0; m < n; m++)
	{
		uint8_t* out = data[missing[m]];
		memset(out, 0, size);
		for (int r = 0; r < n; r++)
			muladd(out, parity[r], size, a[m][n + r]);
		for (int i = 0; i < count; i++)
		{
			if (!have[i])
				continue;
			uint8_t c = 0;
			for (int r = 0; r < n; r++)
				c ^= mul(a[m][n + r], cell(rows[r], i));
			muladd(out, data[i], lengths[i], c);
		}
	}
	return true;
}
