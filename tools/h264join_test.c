// Joins two Annex B H.264 files picture by picture (pictures delimited by
// access unit delimiters) with mrdp_h264_join, for testing on any platform:
//   h264join_test MAIN.h264 AUX.h264 OUT.h264
// Then OUT decodes to main 1, aux 1, main 2, aux 2, ... identical to
// decoding the two files on their own.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "h264join.h"

static uint8_t* load(const char* path, size_t* len)
{
	FILE* f = fopen(path, "rb");
	if (!f)
		return NULL;
	fseek(f, 0, SEEK_END);
	*len = (size_t)ftell(f);
	fseek(f, 0, SEEK_SET);
	uint8_t* d = malloc(*len);
	if (fread(d, 1, *len, f) != *len)
		*len = 0;
	fclose(f);
	return d;
}

// Offsets of each access unit delimiter's start code.
static size_t units(const uint8_t* d, size_t len, size_t* starts, size_t max)
{
	size_t n = 0;
	for (size_t i = 0; i + 4 < len && n < max; i++)
		if (d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 1 && (d[i + 3] & 0x1f) == 9)
			starts[n++] = i;
	return n;
}

int main(int argc, char** argv)
{
	if (argc < 4)
		return 2;
	size_t lm = 0, la = 0;
	uint8_t* m = load(argv[1], &lm);
	uint8_t* a = load(argv[2], &la);
	if (!m || !a)
		return 2;
	static size_t sm[100000], sa[100000];
	const size_t nm = units(m, lm, sm, 99999), na = units(a, la, sa, 99999);
	sm[nm] = lm;
	sa[na] = la;
	if (nm != na)
	{
		fprintf(stderr, "picture counts differ: %zu, %zu\n", nm, na);
		return 1;
	}
	FILE* out = fopen(argv[3], "wb");
	mrdp_h264_join* j = mrdp_h264_join_new();
	size_t sent = 0, waited = 0, keys = 0;
	for (size_t i = 0; i < nm; i++)
	{
		uint8_t *om, *oa;
		size_t lom, loa;
		bool key;
		const char* err;
		const mrdp_join_result r = mrdp_h264_join_pair(j, m + sm[i], sm[i + 1] - sm[i], a + sa[i],
		                                               sa[i + 1] - sa[i], &om, &lom, &oa, &loa,
		                                               &key, &err);
		if (r == MRDP_JOIN_ERROR)
		{
			fprintf(stderr, "picture %zu: %s\n", i, err);
			return 1;
		}
		if (r == MRDP_JOIN_WAIT)
		{
			waited++;
			continue;
		}
		fwrite(om, 1, lom, out);
		fwrite(oa, 1, loa, out);
		free(om);
		free(oa);
		sent++;
		keys += key;
	}
	fclose(out);
	mrdp_h264_join_free(j);
	fprintf(stderr, "joined %zu pairs (%zu keyframe pairs), waited %zu\n", sent, keys, waited);
	return 0;
}
