// macrdp: joins two H.264 streams into one, picture by picture.
// See h264join.h for why. References are to ITU-T H.264 (2021) clauses.

#include "h264join.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ---------------------------------------------------------------------------
// Bits

typedef struct
{
	const uint8_t* d;
	size_t len; // bytes
	size_t pos; // bits
	bool err;
} bitreader;

static uint32_t br_bit(bitreader* r)
{
	if (r->pos >= r->len * 8)
	{
		r->err = true;
		return 0;
	}
	const uint32_t b = (r->d[r->pos / 8] >> (7 - r->pos % 8)) & 1;
	r->pos++;
	return b;
}

static uint32_t br_u(bitreader* r, int n)
{
	uint32_t v = 0;
	for (int i = 0; i < n; i++)
		v = (v << 1) | br_bit(r);
	return v;
}

static uint32_t br_ue(bitreader* r)
{
	int zeros = 0;
	while (!br_bit(r))
	{
		if (r->err || ++zeros > 31)
		{
			r->err = true;
			return 0;
		}
	}
	if (zeros == 0)
		return 0;
	return ((1u << zeros) - 1) + br_u(r, zeros);
}

static int32_t br_se(bitreader* r)
{
	const uint32_t k = br_ue(r);
	return (k & 1) ? (int32_t)((k + 1) / 2) : -(int32_t)(k / 2);
}

typedef struct
{
	uint8_t* d;
	size_t cap; // bytes
	size_t pos; // bits
	bool err;
} bitwriter;

static void bw_bit(bitwriter* w, uint32_t b)
{
	if (w->pos / 8 >= w->cap)
	{
		const size_t cap = w->cap ? w->cap * 2 : 256;
		uint8_t* d = realloc(w->d, cap);
		if (!d)
		{
			w->err = true;
			return;
		}
		memset(d + w->cap, 0, cap - w->cap);
		w->d = d;
		w->cap = cap;
	}
	if (b)
		w->d[w->pos / 8] |= (uint8_t)(0x80 >> (w->pos % 8));
	w->pos++;
}

static void bw_u(bitwriter* w, uint32_t v, int n)
{
	for (int i = n - 1; i >= 0; i--)
		bw_bit(w, (v >> i) & 1);
}

static void bw_ue(bitwriter* w, uint32_t v)
{
	const uint64_t x = (uint64_t)v + 1;
	int bits = 0;
	while ((x >> bits) > 1)
		bits++;
	bw_u(w, 0, bits);
	bw_u(w, (uint32_t)x, bits + 1);
}

static void bw_se(bitwriter* w, int32_t v)
{
	bw_ue(w, v > 0 ? (uint32_t)(2 * v - 1) : (uint32_t)(-2 * (int64_t)v));
}

// Copies bits [from, to) of a reader's data.
static void bw_copy(bitwriter* w, const bitreader* r, size_t from, size_t to)
{
	size_t p = from;
	// Whole bytes when both sides are byte aligned.
	if (p % 8 == 0 && w->pos % 8 == 0)
	{
		while (p + 8 <= to)
		{
			bw_u(w, r->d[p / 8], 8);
			p += 8;
		}
	}
	for (; p < to; p++)
		bw_bit(w, (r->d[p / 8] >> (7 - p % 8)) & 1);
}

// The bit after the RBSP stop bit (the last 1 bit), or 0.
static size_t rbsp_end(const uint8_t* d, size_t len)
{
	while (len > 0 && d[len - 1] == 0)
		len--;
	if (len == 0)
		return 0;
	const uint8_t last = d[len - 1];
	int trailing = 0;
	while (!((last >> trailing) & 1))
		trailing++;
	return len * 8 - (size_t)trailing;
}

// Ends an RBSP: stop bit, then zeros to the byte boundary.
static void bw_trailing(bitwriter* w)
{
	bw_bit(w, 1);
	while (w->pos % 8)
		bw_bit(w, 0);
}

// ---------------------------------------------------------------------------
// NAL units

typedef struct
{
	const uint8_t* d; // after the start code
	size_t len;
} nal;

#define MAX_NALS 256

static int split_nals(const uint8_t* d, size_t len, nal* out, int max)
{
	int n = 0;
	size_t i = 0;
	size_t start = SIZE_MAX;
	while (i + 3 <= len)
	{
		if (d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 1)
		{
			if (start != SIZE_MAX && n < max)
			{
				size_t end = i;
				while (end > start && d[end - 1] == 0)
					end--;
				out[n].d = d + start;
				out[n].len = end - start;
				n++;
			}
			i += 3;
			start = i;
		}
		else
			i++;
	}
	if (start != SIZE_MAX && start < len && n < max)
	{
		out[n].d = d + start;
		out[n].len = len - start;
		n++;
	}
	return n;
}

// Removes emulation prevention bytes. Returns a malloc'd RBSP.
static uint8_t* to_rbsp(const nal* n, size_t* outLen)
{
	uint8_t* r = malloc(n->len ? n->len : 1);
	if (!r)
		return NULL;
	size_t o = 0;
	int zeros = 0;
	for (size_t i = 0; i < n->len; i++)
	{
		const uint8_t b = n->d[i];
		if (zeros >= 2 && b == 3)
		{
			zeros = 0;
			continue;
		}
		zeros = (b == 0) ? zeros + 1 : 0;
		r[o++] = b;
	}
	*outLen = o;
	return r;
}

typedef struct
{
	uint8_t* d;
	size_t len, cap;
	bool err;
} buffer;

static void buf_put(buffer* b, uint8_t v)
{
	if (b->len >= b->cap)
	{
		const size_t cap = b->cap ? b->cap * 2 : 4096;
		uint8_t* d = realloc(b->d, cap);
		if (!d)
		{
			b->err = true;
			return;
		}
		b->d = d;
		b->cap = cap;
	}
	b->d[b->len++] = v;
}

// Appends a start code and the RBSP with emulation prevention.
static void put_nal(buffer* b, const uint8_t* rbsp, size_t len)
{
	buf_put(b, 0);
	buf_put(b, 0);
	buf_put(b, 0);
	buf_put(b, 1);
	int zeros = 0;
	for (size_t i = 0; i < len; i++)
	{
		if (zeros >= 2 && rbsp[i] <= 3)
		{
			buf_put(b, 3);
			zeros = 0;
		}
		buf_put(b, rbsp[i]);
		zeros = (rbsp[i] == 0) ? zeros + 1 : 0;
	}
	if (len > 0 && rbsp[len - 1] == 0)
		buf_put(b, 3);
}

// ---------------------------------------------------------------------------
// Parameter sets

typedef struct
{
	bool valid;
	uint32_t id;
	uint32_t profile;
	uint32_t chromaFormat;
	uint32_t separateColourPlane;
	uint32_t bitDepthLuma, bitDepthChroma;
	uint32_t qpprimeBypass;
	uint32_t scalingMatrix;
	uint32_t log2MaxFrameNum;
	uint32_t pocType;
	uint32_t log2MaxPocLsb;
	uint32_t pocAlwaysZero;
	uint32_t maxRefFrames;
	uint32_t widthMbs, heightMapUnits;
	uint32_t frameMbsOnly, mbAdaptive, direct8x8;
	uint32_t crop[5];
	// Where the fields to rewrite are, in bits of the RBSP.
	size_t refPos, refEnd;
	bool hasMaxDecFrameBuffering;
	uint32_t maxDecFrameBuffering;
	size_t dpbPos, dpbEnd;
} sps_t;

typedef struct
{
	bool valid;
	uint32_t spsId;
	uint32_t cabac;
	uint32_t bottomFieldPocPresent;
	uint32_t numRefIdxL0Default; // minus 1
	uint32_t weightedPred;
	uint32_t deblockingControl;
	uint32_t redundantPicCnt;
	size_t restPos; // after seq_parameter_set_id
} pps_t;

static bool skip_scaling_list(bitreader* r, int size)
{
	int last = 8, next = 8;
	for (int j = 0; j < size; j++)
	{
		if (next != 0)
		{
			const int32_t delta = br_se(r);
			next = (last + delta + 256) % 256;
		}
		last = next ? next : last;
	}
	return !r->err;
}

static void skip_hrd(bitreader* r)
{
	const uint32_t count = br_ue(r) + 1;
	br_u(r, 8); // bit_rate_scale, cpb_size_scale
	for (uint32_t i = 0; i < count && i < 32 && !r->err; i++)
	{
		br_ue(r);
		br_ue(r);
		br_bit(r);
	}
	br_u(r, 20); // four 5-bit lengths
}

static const char* parse_sps(const uint8_t* d, size_t len, sps_t* s)
{
	memset(s, 0, sizeof(*s));
	bitreader r = { d, len, 8, false };
	s->profile = br_u(&r, 8);
	br_u(&r, 16); // constraint flags, level
	s->id = br_ue(&r);
	s->chromaFormat = 1;
	s->bitDepthLuma = s->bitDepthChroma = 8;
	switch (s->profile)
	{
		case 100: case 110: case 122: case 244: case 44: case 83: case 86: case 118: case 128:
		case 138: case 139: case 134: case 135:
			s->chromaFormat = br_ue(&r);
			if (s->chromaFormat == 3)
				s->separateColourPlane = br_bit(&r);
			s->bitDepthLuma = br_ue(&r) + 8;
			s->bitDepthChroma = br_ue(&r) + 8;
			s->qpprimeBypass = br_bit(&r);
			s->scalingMatrix = br_bit(&r);
			if (s->scalingMatrix)
			{
				const int lists = (s->chromaFormat != 3) ? 8 : 12;
				for (int i = 0; i < lists; i++)
					if (br_bit(&r) && !skip_scaling_list(&r, i < 6 ? 16 : 64))
						return "bad scaling list";
			}
			break;
		default:
			break;
	}
	s->log2MaxFrameNum = br_ue(&r) + 4;
	s->pocType = br_ue(&r);
	if (s->pocType == 0)
		s->log2MaxPocLsb = br_ue(&r) + 4;
	else if (s->pocType == 1)
	{
		s->pocAlwaysZero = br_bit(&r);
		br_se(&r);
		br_se(&r);
		const uint32_t cycle = br_ue(&r);
		for (uint32_t i = 0; i < cycle && i < 256 && !r.err; i++)
			br_se(&r);
		if (!s->pocAlwaysZero)
			return "picture order count type 1 with deltas";
	}
	else if (s->pocType != 2)
		return "unknown picture order count type";
	s->refPos = r.pos;
	s->maxRefFrames = br_ue(&r);
	s->refEnd = r.pos;
	br_bit(&r); // gaps_in_frame_num_value_allowed_flag
	s->widthMbs = br_ue(&r) + 1;
	s->heightMapUnits = br_ue(&r) + 1;
	s->frameMbsOnly = br_bit(&r);
	if (!s->frameMbsOnly)
		s->mbAdaptive = br_bit(&r);
	s->direct8x8 = br_bit(&r);
	s->crop[0] = br_bit(&r);
	if (s->crop[0])
		for (int i = 1; i < 5; i++)
			s->crop[i] = br_ue(&r);
	if (br_bit(&r)) // vui_parameters_present_flag
	{
		if (br_bit(&r) && br_u(&r, 8) == 255) // aspect ratio
			br_u(&r, 32);
		if (br_bit(&r)) // overscan
			br_bit(&r);
		if (br_bit(&r)) // video signal type
		{
			br_u(&r, 4);
			if (br_bit(&r))
				br_u(&r, 24);
		}
		if (br_bit(&r)) // chroma location
		{
			br_ue(&r);
			br_ue(&r);
		}
		if (br_bit(&r)) // timing
		{
			br_u(&r, 32);
			br_u(&r, 32);
			br_bit(&r);
		}
		const uint32_t nalHrd = br_bit(&r);
		if (nalHrd)
			skip_hrd(&r);
		const uint32_t vclHrd = br_bit(&r);
		if (vclHrd)
			skip_hrd(&r);
		if (nalHrd || vclHrd)
			br_bit(&r); // low_delay_hrd_flag
		br_bit(&r);     // pic_struct_present_flag
		if (br_bit(&r)) // bitstream restriction
		{
			br_bit(&r);
			br_ue(&r);
			br_ue(&r);
			br_ue(&r);
			br_ue(&r);
			br_ue(&r); // max_num_reorder_frames
			s->hasMaxDecFrameBuffering = true;
			s->dpbPos = r.pos;
			s->maxDecFrameBuffering = br_ue(&r);
			s->dpbEnd = r.pos;
		}
	}
	if (r.err)
		return "truncated sequence parameter set";
	s->valid = true;
	return NULL;
}

// The same SPS, allowing two reference pictures.
static bool write_sps(const uint8_t* d, size_t len, const sps_t* s, buffer* out)
{
	const bitreader r = { d, len, 0, false };
	const size_t end = rbsp_end(d, len);
	if (end <= s->refEnd)
		return false;
	bitwriter w = { 0 };
	bw_copy(&w, &r, 0, s->refPos);
	bw_ue(&w, s->maxRefFrames < 2 ? 2 : s->maxRefFrames);
	size_t from = s->refEnd;
	if (s->hasMaxDecFrameBuffering)
	{
		// end - 1 leaves out the stop bit.
		if (s->dpbEnd > end - 1)
		{
			free(w.d);
			return false;
		}
		bw_copy(&w, &r, from, s->dpbPos);
		bw_ue(&w, s->maxDecFrameBuffering < 2 ? 2 : s->maxDecFrameBuffering);
		from = s->dpbEnd;
	}
	bw_copy(&w, &r, from, end - 1);
	bw_trailing(&w);
	const bool ok = !w.err;
	if (ok)
		put_nal(out, w.d, w.pos / 8);
	free(w.d);
	return ok;
}

static const char* parse_pps(const uint8_t* d, size_t len, uint32_t* id, pps_t* p)
{
	memset(p, 0, sizeof(*p));
	bitreader r = { d, len, 8, false };
	*id = br_ue(&r);
	p->spsId = br_ue(&r);
	p->restPos = r.pos;
	p->cabac = br_bit(&r);
	p->bottomFieldPocPresent = br_bit(&r);
	if (br_ue(&r) != 0)
		return "slice groups";
	p->numRefIdxL0Default = br_ue(&r);
	br_ue(&r); // l1
	p->weightedPred = br_bit(&r);
	br_u(&r, 2);
	br_se(&r);
	br_se(&r);
	br_se(&r);
	p->deblockingControl = br_bit(&r);
	br_bit(&r); // constrained_intra_pred_flag
	p->redundantPicCnt = br_bit(&r);
	if (r.err || *id > 255)
		return "truncated picture parameter set";
	p->valid = true;
	return NULL;
}

static bool write_pps(const uint8_t* d, size_t len, const pps_t* p, uint32_t newId,
                      uint32_t spsId, buffer* out)
{
	const bitreader r = { d, len, 0, false };
	const size_t end = rbsp_end(d, len);
	if (end <= p->restPos)
		return false;
	bitwriter w = { 0 };
	bw_copy(&w, &r, 0, 8);
	bw_ue(&w, newId);
	bw_ue(&w, spsId);
	bw_copy(&w, &r, p->restPos, end - 1);
	bw_trailing(&w);
	const bool ok = !w.err;
	if (ok)
		put_nal(out, w.d, w.pos / 8);
	free(w.d);
	return ok;
}

// ---------------------------------------------------------------------------
// Slices

typedef struct
{
	uint32_t nalType;  // 1 or 5
	uint32_t frameNum;
	uint32_t pocLsb;
	uint32_t ppsId;
	bool refersTwoBack; // P slices: reference the picture two back
} slice_plan;

// What one stream's decoder holds as references. The joined stream marks
// pictures by the sliding window alone and points every P slice at the
// previous picture of its own kind, so each source P slice must refer to
// exactly that picture. Following the source's own marking (including its
// memory management commands) is how that is checked.
#define MAX_REFS 16

typedef struct
{
	uint32_t frameNum;
	bool longTerm;
	uint32_t longTermIdx;
	uint32_t id; // pictures of this stream, counted
} dpb_ref;

typedef struct
{
	dpb_ref refs[MAX_REFS];
	int count;
	uint32_t pictures;
} dpb_t;

#define MAX_MMCO 32

typedef struct
{
	bool idr;
	bool longTermReference;
	bool adaptive;
	int ops;
	uint32_t op[MAX_MMCO], a[MAX_MMCO], b[MAX_MMCO];
	uint32_t frameNum;
	// For tracing: the slice type and the first reference list command.
	uint32_t sliceKind;
	int modIdc; // -1 when the list is not modified
	uint32_t modValue;
	const char* refError;
} marking_t;

static int dpb_find_short(const dpb_t* dpb, int32_t picNum, uint32_t current, uint32_t maxFrameNum);

static int32_t frame_num_wrap(uint32_t frameNum, uint32_t current, uint32_t maxFrameNum)
{
	return frameNum > current ? (int32_t)frameNum - (int32_t)maxFrameNum : (int32_t)frameNum;
}

static const char* check_chosen(const dpb_t* dpb, const dpb_ref* ref)
{
	static _Thread_local char msg[96];
	if (!ref)
		return "a picture refers to one that is not kept";
	if (ref->id + 1 == dpb->pictures)
		return NULL;
	snprintf(msg, sizeof(msg), "a picture refers to one %u back (%s)", dpb->pictures - ref->id,
	         ref->longTerm ? "long-term" : "short-term");
	return msg;
}

// The first entry of a P slice's default reference list: the short-term
// picture with the highest picture number, or else the long-term picture
// with the lowest long-term number.
static const char* check_reference(const dpb_t* dpb, uint32_t current, uint32_t maxFrameNum)
{
	const dpb_ref* best = NULL;
	for (int i = 0; i < dpb->count; i++)
	{
		const dpb_ref* r = &dpb->refs[i];
		if (r->longTerm)
			continue;
		if (!best || frame_num_wrap(r->frameNum, current, maxFrameNum) >
		                 frame_num_wrap(best->frameNum, current, maxFrameNum))
			best = r;
	}
	if (!best)
	{
		for (int i = 0; i < dpb->count; i++)
		{
			const dpb_ref* r = &dpb->refs[i];
			if (!best || r->longTermIdx < best->longTermIdx)
				best = r;
		}
	}
	return check_chosen(dpb, best);
}

// With one active reference, the first modification command picks it.
static const char* check_modified_reference(const dpb_t* dpb, uint32_t idc, uint32_t value,
                                            uint32_t current, uint32_t maxFrameNum)
{
	if (idc == 0 || idc == 1)
	{
		int32_t pred = (int32_t)current;
		const int32_t diff = (int32_t)value + 1;
		int32_t noWrap = idc == 0 ? pred - diff : pred + diff;
		if (noWrap < 0)
			noWrap += (int32_t)maxFrameNum;
		else if (noWrap >= (int32_t)maxFrameNum)
			noWrap -= (int32_t)maxFrameNum;
		const int32_t picNum = noWrap > (int32_t)current ? noWrap - (int32_t)maxFrameNum : noWrap;
		const int i = dpb_find_short(dpb, picNum, current, maxFrameNum);
		return check_chosen(dpb, i >= 0 ? &dpb->refs[i] : NULL);
	}
	if (idc == 2)
	{
		for (int i = 0; i < dpb->count; i++)
			if (dpb->refs[i].longTerm && dpb->refs[i].longTermIdx == value)
				return check_chosen(dpb, &dpb->refs[i]);
		return check_chosen(dpb, NULL);
	}
	return "unknown reference list command";
}

static void dpb_remove(dpb_t* dpb, int i)
{
	dpb->refs[i] = dpb->refs[--dpb->count];
}

static int dpb_find_short(const dpb_t* dpb, int32_t picNum, uint32_t current, uint32_t maxFrameNum)
{
	for (int i = 0; i < dpb->count; i++)
		if (!dpb->refs[i].longTerm &&
		    frame_num_wrap(dpb->refs[i].frameNum, current, maxFrameNum) == picNum)
			return i;
	return -1;
}

static void dpb_drop_long(dpb_t* dpb, uint32_t idx)
{
	for (int i = dpb->count - 1; i >= 0; i--)
		if (dpb->refs[i].longTerm && dpb->refs[i].longTermIdx == idx)
			dpb_remove(dpb, i);
}

static const char* apply_marking(dpb_t* dpb, const marking_t* m, uint32_t maxRefFrames,
                                 uint32_t maxFrameNum)
{
	const uint32_t cur = m->frameNum;
	dpb_ref current = { .frameNum = cur, .id = dpb->pictures };
	if (m->idr)
	{
		dpb->count = 0;
		current.longTerm = m->longTermReference;
	}
	else if (m->adaptive)
	{
		for (int k = 0; k < m->ops; k++)
		{
			const uint32_t a = m->a[k], b = m->b[k];
			int i;
			switch (m->op[k])
			{
				case 1:
					i = dpb_find_short(dpb, (int32_t)cur - (int32_t)(a + 1), cur, maxFrameNum);
					if (i >= 0)
						dpb_remove(dpb, i);
					break;
				case 2:
					dpb_drop_long(dpb, a);
					break;
				case 3:
					dpb_drop_long(dpb, b);
					i = dpb_find_short(dpb, (int32_t)cur - (int32_t)(a + 1), cur, maxFrameNum);
					if (i >= 0)
					{
						dpb->refs[i].longTerm = true;
						dpb->refs[i].longTermIdx = b;
					}
					break;
				case 4:
					for (i = dpb->count - 1; i >= 0; i--)
						if (dpb->refs[i].longTerm && dpb->refs[i].longTermIdx >= a)
							dpb_remove(dpb, i);
					break;
				case 6:
					dpb_drop_long(dpb, a);
					current.longTerm = true;
					current.longTermIdx = a;
					break;
				default:
					return "unknown reference marking command";
			}
		}
	}
	else
	{
		const uint32_t limit = maxRefFrames ? maxRefFrames : 1;
		if ((uint32_t)dpb->count >= limit)
		{
			int oldest = -1;
			for (int i = 0; i < dpb->count; i++)
				if (!dpb->refs[i].longTerm &&
				    (oldest < 0 || frame_num_wrap(dpb->refs[i].frameNum, cur, maxFrameNum) <
				                       frame_num_wrap(dpb->refs[oldest].frameNum, cur, maxFrameNum)))
					oldest = i;
			if (oldest < 0)
				return "reference pictures overflow";
			dpb_remove(dpb, oldest);
		}
	}
	if (dpb->count >= MAX_REFS)
		return "too many reference pictures";
	dpb->refs[dpb->count++] = current;
	dpb->pictures++;
	return NULL;
}

static const char* rewrite_slice(const uint8_t* d, size_t len, const sps_t* sps,
                                 const pps_t* ppsTable, const slice_plan* plan,
                                 const dpb_t* dpb, marking_t* mk, buffer* out)
{
	bitreader r = { d, len, 0, false };
	bitwriter w = { 0 };
	const char* err = NULL;

	br_bit(&r);
	const uint32_t refIdc = br_u(&r, 2);
	const uint32_t type = br_u(&r, 5);
	const bool wasIdr = (type == 5);
	const bool isIdr = (plan->nalType == 5);
	if (!refIdc)
	{
		free(w.d);
		return "picture that nothing refers to";
	}
	bw_bit(&w, 0);
	bw_u(&w, refIdc, 2);
	bw_u(&w, plan->nalType, 5);

	bw_ue(&w, br_ue(&r)); // first_mb_in_slice
	const uint32_t sliceType = br_ue(&r);
	bw_ue(&w, sliceType);
	const uint32_t kind = sliceType % 5; // 0 P, 2 I
	if (kind != 0 && kind != 2)
	{
		free(w.d);
		return "B or switching slice";
	}
	const uint32_t ppsId = br_ue(&r);
	if (ppsId > 255 || !ppsTable[ppsId].valid)
	{
		free(w.d);
		return "slice names an unknown picture parameter set";
	}
	const pps_t* pps = &ppsTable[ppsId];
	bw_ue(&w, plan->ppsId);
	if (sps->separateColourPlane)
		bw_u(&w, br_u(&r, 2), 2);
	const uint32_t srcFrameNum = br_u(&r, (int)sps->log2MaxFrameNum);
	memset(mk, 0, sizeof(*mk));
	mk->modIdc = -1;
	mk->sliceKind = kind;
	bw_u(&w, plan->frameNum & ((1u << sps->log2MaxFrameNum) - 1), (int)sps->log2MaxFrameNum);
	bool field = false;
	if (!sps->frameMbsOnly)
	{
		field = br_bit(&r);
		bw_bit(&w, field);
		if (field)
		{
			free(w.d);
			return "field pictures";
		}
	}
	uint32_t idrPicId = 0;
	if (wasIdr)
		idrPicId = br_ue(&r);
	if (isIdr)
		bw_ue(&w, idrPicId);
	if (sps->pocType == 0)
	{
		br_u(&r, (int)sps->log2MaxPocLsb);
		bw_u(&w, plan->pocLsb & ((1u << sps->log2MaxPocLsb) - 1), (int)sps->log2MaxPocLsb);
		if (pps->bottomFieldPocPresent && !field)
			bw_se(&w, br_se(&r));
	}
	if (pps->redundantPicCnt)
		bw_ue(&w, br_ue(&r));
	if (kind == 0)
	{
		const uint32_t override = br_bit(&r);
		bw_bit(&w, override);
		uint32_t active = pps->numRefIdxL0Default;
		if (override)
		{
			active = br_ue(&r);
			bw_ue(&w, active);
		}
		if (active != 0)
		{
			free(w.d);
			return "more than one reference picture";
		}
		if (br_bit(&r)) // ref_pic_list_modification_flag_l0
		{
			uint32_t idc = br_ue(&r);
			if (idc == 3)
				err = check_reference(dpb, srcFrameNum, 1u << sps->log2MaxFrameNum);
			else
			{
				const uint32_t value = br_ue(&r);
				mk->modIdc = (int)idc;
				mk->modValue = value;
				err = check_modified_reference(dpb, idc, value, srcFrameNum,
				                               1u << sps->log2MaxFrameNum);
			}
			for (int k = 0; idc != 3 && !r.err && k < 64; k++)
			{
				idc = br_ue(&r);
				if (idc != 3)
					br_ue(&r);
			}
			if (!err && idc != 3)
				err = "unfinished reference list commands";
		}
		else
			mk->refError = err;
		err = NULL;
		if (plan->refersTwoBack)
		{
			bw_bit(&w, 1);
			bw_ue(&w, 0); // subtract from the current picture number
			bw_ue(&w, 1); // abs_diff_pic_num_minus1: two back
			bw_ue(&w, 3); // end
		}
		else
			bw_bit(&w, 0);
		if (pps->weightedPred)
		{
			free(w.d);
			return "weighted prediction";
		}
	}
	// dec_ref_pic_marking (refIdc is never 0 here).
	// The source's marking is read to follow its references (VideoToolbox
	// keeps keyframes as long-term references and later drops them with a
	// command); the joined stream uses the sliding window alone.
	uint32_t noOutputOfPriorPics = 0;
	mk->idr = wasIdr;
	mk->frameNum = srcFrameNum;
	if (wasIdr)
	{
		noOutputOfPriorPics = br_bit(&r);
		mk->longTermReference = br_bit(&r);
	}
	else if ((mk->adaptive = br_bit(&r)))
	{
		for (;;)
		{
			const uint32_t op = br_ue(&r);
			if (op == 0 || r.err)
				break;
			if (mk->ops >= MAX_MMCO || op > 6 || op == 5)
			{
				free(w.d);
				return op == 5 ? "reference memory reset" : "too many reference marking commands";
			}
			// Every command but 5 has one number; 3 has a second.
			const uint32_t a = br_ue(&r);
			const uint32_t b = (op == 3) ? br_ue(&r) : 0;
			mk->op[mk->ops] = op;
			mk->a[mk->ops] = a;
			mk->b[mk->ops] = b;
			mk->ops++;
		}
	}
	if (isIdr)
	{
		bw_bit(&w, noOutputOfPriorPics);
		bw_bit(&w, 0);
	}
	else
		bw_bit(&w, 0);
	if (pps->cabac && kind != 2)
		bw_ue(&w, br_ue(&r)); // cabac_init_idc
	bw_se(&w, br_se(&r));     // slice_qp_delta
	if (pps->deblockingControl)
	{
		const uint32_t disable = br_ue(&r);
		bw_ue(&w, disable);
		if (disable != 1)
		{
			bw_se(&w, br_se(&r));
			bw_se(&w, br_se(&r));
		}
	}
	if (r.err)
	{
		free(w.d);
		return "truncated slice header";
	}

	// The picture data.
	if (pps->cabac)
	{
		// cabac_alignment_one_bit up to the byte boundary, then bytes.
		while (r.pos % 8)
		{
			if (!br_bit(&r))
				err = "bad CABAC alignment";
		}
		while (w.pos % 8)
			bw_bit(&w, 1);
		bw_copy(&w, &r, r.pos, len * 8);
	}
	else
	{
		const size_t end = rbsp_end(d, len);
		if (end <= r.pos)
			err = "empty slice";
		else
		{
			bw_copy(&w, &r, r.pos, end - 1);
			bw_trailing(&w);
		}
	}
	if (!err && !w.err)
		put_nal(out, w.d, w.pos / 8);
	else if (!err)
		err = "out of memory";
	free(w.d);
	return err;
}

// ---------------------------------------------------------------------------
// Joining

struct mrdp_h264_join
{
	sps_t sps; // the main stream's, used for both
	bool haveSps;
	pps_t mainPps[256];
	pps_t auxPps[256];
	bool synced;
	uint32_t picture; // pictures since the last IDR, in the joined stream
	uint32_t auxMaxRefFrames;
	dpb_t mainDpb, auxDpb;
};

mrdp_h264_join* mrdp_h264_join_new(void)
{
	return calloc(1, sizeof(mrdp_h264_join));
}

void mrdp_h264_join_free(mrdp_h264_join* join)
{
	free(join);
}

void mrdp_h264_join_reset(mrdp_h264_join* join)
{
	join->synced = false;
}

typedef struct
{
	nal nals[MAX_NALS];
	int count;
	bool idr;
	bool slices;
} picture_t;

static void scan(picture_t* p, const uint8_t* d, size_t len)
{
	p->count = split_nals(d, len, p->nals, MAX_NALS);
	p->idr = false;
	p->slices = false;
	for (int i = 0; i < p->count; i++)
	{
		if (p->nals[i].len == 0)
			continue;
		const uint8_t t = p->nals[i].d[0] & 0x1f;
		if (t == 5)
			p->idr = true;
		if (t == 1 || t == 5)
			p->slices = true;
	}
}

static bool same_sps(const sps_t* a, const sps_t* b)
{
	return a->chromaFormat == b->chromaFormat && a->separateColourPlane == b->separateColourPlane &&
	       a->bitDepthLuma == b->bitDepthLuma && a->bitDepthChroma == b->bitDepthChroma &&
	       a->qpprimeBypass == b->qpprimeBypass && !a->scalingMatrix && !b->scalingMatrix &&
	       a->log2MaxFrameNum == b->log2MaxFrameNum && a->pocType == b->pocType &&
	       a->log2MaxPocLsb == b->log2MaxPocLsb && a->widthMbs == b->widthMbs &&
	       a->heightMapUnits == b->heightMapUnits && a->frameMbsOnly == b->frameMbsOnly &&
	       a->mbAdaptive == b->mbAdaptive && a->direct8x8 == b->direct8x8 &&
	       !memcmp(a->crop, b->crop, sizeof(a->crop));
}

// Rewrites one picture of one stream into out.
static const char* rewrite_picture(mrdp_h264_join* j, const picture_t* p, bool isAux,
                                   const slice_plan* plan, buffer* out)
{
	pps_t* ppsTable = isAux ? j->auxPps : j->mainPps;
	dpb_t* dpb = isAux ? &j->auxDpb : &j->mainDpb;
	marking_t marking, sliceMarking;
	bool sawSlice = false;
	for (int i = 0; i < p->count; i++)
	{
		const nal* n = &p->nals[i];
		if (n->len < 2)
			continue;
		const uint8_t t = n->d[0] & 0x1f;
		if (t != 1 && t != 5 && t != 7 && t != 8)
			continue; // SEI, delimiters, filler: not needed
		size_t len = 0;
		uint8_t* rbsp = to_rbsp(n, &len);
		if (!rbsp)
			return "out of memory";
		const char* err = NULL;
		if (t == 7)
		{
			sps_t sps;
			err = parse_sps(rbsp, len, &sps);
			if (!err)
			{
				if (!isAux)
				{
					j->sps = sps;
					j->haveSps = true;
					if (!write_sps(rbsp, len, &sps, out))
						err = "cannot rewrite the sequence parameter set";
				}
				else if (!j->haveSps || !same_sps(&j->sps, &sps))
					err = "the two streams' sequence parameter sets differ";
				else
					j->auxMaxRefFrames = sps.maxRefFrames;
			}
		}
		else if (t == 8)
		{
			uint32_t id = 0;
			pps_t pps;
			err = parse_pps(rbsp, len, &id, &pps);
			if (!err && !j->haveSps)
				err = "picture parameter set before a sequence parameter set";
			if (!err)
			{
				ppsTable[id] = pps;
				if (!write_pps(rbsp, len, &pps, isAux ? 1 : 0, j->sps.id, out))
					err = "cannot rewrite a picture parameter set";
			}
		}
		else
		{
			if (!j->haveSps)
				err = "slice before a sequence parameter set";
			else
			{
				err = rewrite_slice(rbsp, len, &j->sps, ppsTable, plan, dpb, &sliceMarking, out);
				if (!err && !sawSlice)
					marking = sliceMarking;
				else if (!err && sliceMarking.refError && !marking.refError)
					marking.refError = sliceMarking.refError;
				sawSlice = true;
			}
		}
		free(rbsp);
		if (err)
			return err;
	}
	if (sawSlice && getenv("MRDP_JOIN_TRACE") && dpb->pictures < 40)
	{
		char ops[256] = "";
		for (int k = 0; k < marking.ops && strlen(ops) < 200; k++)
			snprintf(ops + strlen(ops), sizeof(ops) - strlen(ops), " %u(%u,%u)", marking.op[k],
			         marking.a[k], marking.b[k]);
		char refs[256] = "";
		for (int k = 0; k < dpb->count && strlen(refs) < 200; k++)
		{
			if (dpb->refs[k].longTerm)
				snprintf(refs + strlen(refs), sizeof(refs) - strlen(refs), " #%u:fn%u:lt%u",
				         dpb->refs[k].id, dpb->refs[k].frameNum, dpb->refs[k].longTermIdx);
			else
				snprintf(refs + strlen(refs), sizeof(refs) - strlen(refs), " #%u:fn%u", dpb->refs[k].id,
				         dpb->refs[k].frameNum);
		}
		fprintf(stderr,
		        "join %s #%u: %s%s fn %u, list cmd %d/%u, long-term %d, marking%s%s; kept [%s ] %s\n",
		        isAux ? "aux " : "main", dpb->pictures, marking.idr ? "IDR " : "",
		        marking.sliceKind == 2 ? "I" : "P", marking.frameNum, marking.modIdc, marking.modValue,
		        marking.longTermReference, marking.adaptive ? ":" : " sliding", ops, refs,
		        marking.refError ? marking.refError : "");
	}
	if (sawSlice && marking.refError)
		return marking.refError;
	if (sawSlice)
	{
		const char* err = apply_marking(dpb, &marking, isAux ? j->auxMaxRefFrames : j->sps.maxRefFrames,
		                                1u << j->sps.log2MaxFrameNum);
		if (err)
			return err;
	}
	return out->err ? "out of memory" : NULL;
}

mrdp_join_result mrdp_h264_join_pair(mrdp_h264_join* j, const uint8_t* main, size_t mainLen,
                                     const uint8_t* aux, size_t auxLen, uint8_t** outMain,
                                     size_t* outMainLen, uint8_t** outAux, size_t* outAuxLen,
                                     bool* keyframe, const char** error)
{
	*outMain = *outAux = NULL;
	*outMainLen = *outAuxLen = 0;
	*keyframe = false;
	*error = NULL;

	picture_t* pm = malloc(sizeof(picture_t));
	picture_t* pa = malloc(sizeof(picture_t));
	if (!pm || !pa)
	{
		free(pm);
		free(pa);
		*error = "out of memory";
		return MRDP_JOIN_ERROR;
	}
	scan(pm, main, mainLen);
	scan(pa, aux, auxLen);

	mrdp_join_result result = MRDP_JOIN_OK;
	if (pm->count >= MAX_NALS || pa->count >= MAX_NALS)
	{
		*error = "too many NAL units in a picture";
		result = MRDP_JOIN_ERROR;
		goto done;
	}
	if (!pm->slices || !pa->slices)
	{
		*error = "a picture without slices";
		result = MRDP_JOIN_ERROR;
		goto done;
	}

	const bool restart = pm->idr && pa->idr;
	if (!j->synced && !restart)
	{
		result = MRDP_JOIN_WAIT;
		goto done;
	}
	if (restart)
		j->picture = 0;

	// Main first, then aux. A keyframe pair is an IDR followed by an intra
	// picture; otherwise both are ordinary pictures (a lone keyframe becomes
	// an intra picture, which leaves the other stream's references alone).
	// P slices refer to the picture two back: their own kind's previous one.
	const slice_plan mainPlan = { .nalType = restart ? 5 : 1,
		                          .frameNum = j->picture,
		                          .pocLsb = 2 * j->picture,
		                          .ppsId = 0,
		                          .refersTwoBack = true };
	const slice_plan auxPlan = { .nalType = 1,
		                         .frameNum = j->picture + 1,
		                         .pocLsb = 2 * (j->picture + 1),
		                         .ppsId = 1,
		                         .refersTwoBack = true };

	buffer bm = { 0 }, ba = { 0 };
	const char* err = rewrite_picture(j, pm, false, &mainPlan, &bm);
	if (!err)
		err = rewrite_picture(j, pa, true, &auxPlan, &ba);
	if (err)
	{
		free(bm.d);
		free(ba.d);
		j->synced = false;
		*error = err;
		result = MRDP_JOIN_ERROR;
		goto done;
	}

	j->synced = true;
	j->picture += 2;
	*outMain = bm.d;
	*outMainLen = bm.len;
	*outAux = ba.d;
	*outAuxLen = ba.len;
	*keyframe = restart;

done:
	free(pm);
	free(pa);
	return result;
}
