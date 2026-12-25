// macrdp: tests of transport/ over a made-up network on a made-up clock.
//
//   simtest [seed]        everything: contents, order, networks, falling back
//   simtest bench [seconds [Mbit/s [busy]]]
//                         pictures and input over each network, as linkbench
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../../transport/dgram.h"
#include "../../transport/fec.h"
#include "nets.h"

#define MS 1000000ull

static uint64_t g_seed = 1;
static uint32_t rnd(void)
{
	g_seed ^= g_seed << 13;
	g_seed ^= g_seed >> 7;
	g_seed ^= g_seed << 17;
	return (uint32_t)(g_seed >> 16);
}
static double unit(void)
{
	return rnd() / 4294967296.0;
}
static int failures;
#define CHECK(c, ...) \
	do \
	{ \
		if (!(c)) \
		{ \
			failures++; \
			printf("FAIL  %s:%d ", __func__, __LINE__); \
			printf(__VA_ARGS__); \
			printf("\n"); \
		} \
	} while (0)

// ---- The network ----

typedef struct flight
{
	struct flight* next;
	uint64_t at, order;
	bool tcp;
	uint32_t stream, number, barrier;
	size_t n;
	uint8_t data[];
} flight;

typedef struct
{
	net n;
	uint64_t freeAt, tcpAt, lastAt;
	flight* head;
	uint64_t bytes, count, dropped;
} way;

typedef struct side
{
	dg* d;
	way* out;
	uint8_t address[8];
	uint64_t busyUntil;
	struct side* peer;
	void (*got)(struct side*, uint32_t stream, uint32_t barrier, uint8_t* p, size_t n);
	void* user;
} side;

static uint64_t g_now, g_order;

static void fly(way* w, flight* f)
{
	f->order = g_order++;
	flight** at = &w->head;
	while (*at && ((*at)->at < f->at || ((*at)->at == f->at && (*at)->order < f->order)))
		at = &(*at)->next;
	f->next = *at;
	*at = f;
}

static bool seal(void* c, const uint8_t* nonce, const uint8_t* aad, size_t an, const uint8_t* in, size_t n, uint8_t* out)
{
	(void)c;
	memmove(out, in, n);
	uint64_t h[2] = { 1469598103934665603ull, 7 };
	for (size_t i = 0; i < an + n + DG_NONCE_SIZE; i++)
	{
		h[0] = (h[0] ^ (i < an ? aad[i] : i < an + n ? in[i - an] : nonce[i - an - n])) * 1099511628211ull;
		h[1] += h[0];
	}
	memcpy(out + n, h, 16);
	return true;
}
static bool open_it(void* c, const uint8_t* nonce, const uint8_t* aad, size_t an, const uint8_t* in, size_t n, uint8_t* out)
{
	uint8_t check[2048];
	seal(c, nonce, aad, an, in, n - 16, check);
	if (memcmp(check + n - 16, in + n - 16, 16))
		return false;
	memcpy(out, in, n - 16);
	return true;
}

static void output(void* c, const void* address, size_t addressSize, const uint8_t* p, size_t n)
{
	side* s = c;
	way* w = s->out;
	// The viewer's address changes in one test: what goes to the old one is lost.
	const bool astray = addressSize != 8 || memcmp(address, s->peer->address, 8);
	w->count++;
	w->bytes += n;
	const double wire = (n + 28) * 8 / (w->n.mbps * 1e6) * 1e9;
	if (w->freeAt < g_now)
		w->freeAt = g_now;
	if (astray || w->n.noUDP || net_loses(&w->n, g_now, unit()) || n > w->n.largest ||
	    (w->freeAt - g_now) / 1e9 * w->n.mbps * 1e6 / 8 > w->n.queueKB * 1000)
	{
		w->dropped++;
		return;
	}
	w->freeAt += (uint64_t)wire;
	for (int copies = unit() < w->n.duplicate ? 2 : 1; copies > 0; copies--)
	{
		flight* f = calloc(1, sizeof(flight) + n);
		f->n = n;
		memcpy(f->data, p, n);
		if (unit() < w->n.corrupt)
			f->data[rnd() % n] ^= (uint8_t)(1 + rnd() % 255);
		// Jitter bunches datagrams up, as Wi-Fi does; only reorder puts one behind others.
		f->at = w->freeAt + (uint64_t)((w->n.delayMs + net_jitter(&w->n, g_now)) * MS);
		if (f->at < w->lastAt)
			f->at = w->lastAt;
		w->lastAt = f->at;
		if (unit() < w->n.reorder)
			f->at += 2 * MS;
		fly(w, f);
	}
}

static void tcp(void* c, uint32_t stream, uint32_t number, uint32_t barrier, const uint8_t* p, size_t n)
{
	side* s = c;
	flight* f = calloc(1, sizeof(flight) + n);
	f->tcp = true;
	f->stream = stream;
	f->number = number;
	f->barrier = barrier;
	f->n = n;
	memcpy(f->data, p, n);
	way* w = s->out;
	const uint64_t at = g_now + (uint64_t)((w->n.delayMs + n * 8 / (w->n.mbps * 1000)) * MS);
	w->tcpAt = at > w->tcpAt ? at : w->tcpAt;
	f->at = w->tcpAt;
	fly(w, f);
}

static void delivered(void* c, uint32_t stream, uint32_t barrier, uint8_t* p, size_t n)
{
	side* s = c;
	s->got(s, stream, barrier, p, n);
}

typedef struct
{
	way there, back; // there: from macrdp to the viewer
	side host, viewer;
	uint64_t hostAt, viewerAt;
	bool busy; // both threads are now and then late, by up to 15 ms
} world;

static void world_new(world* w, net there, net back)
{
	memset(w, 0, sizeof(*w));
	g_now = 1000 * MS;
	if (!there.largest)
		there.largest = back.largest = 1500;
	w->there.n = there;
	w->back.n = back;
	w->host.out = &w->there;
	w->viewer.out = &w->back;
	w->host.peer = &w->viewer;
	w->viewer.peer = &w->host;
	memcpy(w->host.address, "host", 4);
	memcpy(w->viewer.address, "view", 4);
	dg_callbacks cb = { NULL, seal, open_it, output, delivered, tcp };
	cb.context = &w->host;
	w->host.d = dg_new(false, 77, NULL, 0, &cb, g_now);
	cb.context = &w->viewer;
	w->viewer.d = dg_new(true, 77, w->host.address, 8, &cb, g_now);
	w->hostAt = w->viewerAt = g_now;
}

static void world_free(world* w)
{
	dg_free(w->host.d);
	dg_free(w->viewer.d);
	for (int i = 0; i < 2; i++)
	{
		way* v = i ? &w->back : &w->there;
		while (v->head)
		{
			flight* f = v->head;
			v->head = f->next;
			free(f);
		}
	}
}

static void land(way* v, side* to, const uint8_t* from)
{
	while (v->head && v->head->at <= g_now)
	{
		flight* f = v->head;
		v->head = f->next;
		if (f->tcp)
			dg_receive_tcp(to->d, f->stream, f->number, f->barrier, f->data, f->n);
		else if (dg_connection(f->data, f->n) == 77)
			dg_receive(to->d, from, 8, f->data, f->n, f->at);
		free(f);
	}
}

// Runs until the given time, or until the next thing happens.
static void step(world* w, uint64_t until)
{
	uint64_t at = until;
	const uint64_t hostFrom = w->host.busyUntil, viewerFrom = w->viewer.busyUntil;
#define SOONER(t, from) \
	do \
	{ \
		const uint64_t x = (t) > (from) ? (t) : (from); \
		if (x < at) \
			at = x; \
	} while (0)
	if (w->there.head)
		SOONER(w->there.head->at, viewerFrom);
	if (w->back.head)
		SOONER(w->back.head->at, hostFrom);
	SOONER(w->hostAt, hostFrom);
	SOONER(w->viewerAt, viewerFrom);
	if (at > g_now)
		g_now = at;
	if (g_now >= viewerFrom)
	{
		land(&w->there, &w->viewer, w->host.address);
		w->viewerAt = dg_poll(w->viewer.d, g_now);
	}
	if (g_now >= hostFrom)
	{
		land(&w->back, &w->host, w->viewer.address);
		w->hostAt = dg_poll(w->host.d, g_now);
	}
	if (w->hostAt <= g_now)
		w->hostAt = g_now + 1000;
	if (w->viewerAt <= g_now)
		w->viewerAt = g_now + 1000;
	if (w->busy && rnd() % 100 == 0)
		(rnd() % 2 ? &w->host : &w->viewer)->busyUntil = g_now + rnd() % (15 * MS);
}

// ---- Pieces and parity ----

static void test_fec(void)
{
	for (int round = 0; round < 400; round++)
	{
		const int count = 1 + rnd() % FEC_MAX_DATA, lost = 1 + rnd() % (count < 40 ? count : 40);
		const size_t size = 1 + rnd() % 1400, last = 1 + rnd() % size;
		uint8_t *data[FEC_MAX_DATA], *was[FEC_MAX_DATA], *parity[FEC_MAX_PARITY];
		size_t lengths[FEC_MAX_DATA];
		bool have[FEC_MAX_DATA];
		int rows[FEC_MAX_PARITY];
		for (int i = 0; i < count; i++)
		{
			data[i] = malloc(size);
			was[i] = malloc(size);
			lengths[i] = i == count - 1 ? last : size;
			for (size_t k = 0; k < size; k++)
				data[i][k] = k < lengths[i] ? (uint8_t)rnd() : 0;
			memcpy(was[i], data[i], size);
			have[i] = true;
		}
		const int first = rnd() % (FEC_MAX_PARITY - lost + 1);
		for (int r = 0; r < lost; r++)
		{
			rows[r] = first + r;
			parity[r] = malloc(size);
			fec_parity((const uint8_t* const*)data, lengths, count, size, rows[r], parity[r]);
		}
		for (int r = 0; r < lost; r++)
		{
			const int i = rnd() % count;
			have[i] = false;
			memset(data[i], 0xaa, size);
		}
		CHECK(fec_recover(data, lengths, have, count, size, (const uint8_t* const*)parity, rows, lost), "not recovered");
		for (int i = 0; i < count; i++)
		{
			CHECK(!memcmp(data[i], was[i], lengths[i]), "piece %d of %d differs", i, count);
			free(data[i]);
			free(was[i]);
		}
		for (int r = 0; r < lost; r++)
			free(parity[r]);
	}
}

// ---- Contents and order ----

#define STREAMS 6
typedef struct
{
	uint32_t sent[STREAMS], got[STREAMS];
	uint32_t sentControl;
	const char* name;
} ledger;

static void fill(uint8_t* p, size_t n, uint32_t stream, uint32_t number, uint32_t control)
{
	uint32_t x = stream * 7919 + number * 104729 + 1;
	for (size_t i = 0; i < n; i++)
	{
		x = x * 1664525u + 1013904223u;
		p[i] = (uint8_t)(x >> 24);
	}
	if (n >= 4)
		memcpy(p, &control, 4);
}

static void check_got(side* s, uint32_t stream, uint32_t barrier, uint8_t* p, size_t n)
{
	ledger* l = s->user;
	(void)barrier;
	uint8_t* q = malloc(n);
	uint32_t control = 0;
	if (n >= 4)
		memcpy(&control, p, 4);
	fill(q, n, stream, l->got[stream]++, control);
	CHECK(!memcmp(p, q, n), "%s: stream %u message %u (%zu bytes) differs", l->name, stream, l->got[stream] - 1, n);
	CHECK(stream == 0 || n < 4 || l->got[0] >= control, "%s: stream %u came before control %u", l->name, stream, control);
	free(q);
	free(p);
}

static void put(side* s, ledger* l, uint32_t stream, size_t n)
{
	uint8_t* p = malloc(n);
	fill(p, n, stream, l->sent[stream]++, l->sent[0] - (stream == 0));
	dg_send(s->d, stream, p, n, rnd() % 40 == 0, g_now);
	free(p);
}

static void check_all(const char* what, ledger* a)
{
	for (int i = 0; i < STREAMS; i++)
		CHECK(a->sent[i] == a->got[i], "%s: stream %d: %u of %u arrived", what, i, a->got[i], a->sent[i]);
}

static void test_contents(const char* name, net there, net back, double seconds)
{
	world w;
	world_new(&w, there, back);
	ledger down = { .name = name }, up = { .name = name };
	w.viewer.got = w.host.got = check_got;
	w.viewer.user = &down;
	w.host.user = &up;
	const uint64_t end = g_now + (uint64_t)(seconds * 1e9);
	uint64_t next = g_now;
	while (g_now < end)
	{
		step(&w, next);
		if (g_now < next)
			continue;
		next = g_now + rnd() % (8 * MS);
		const int kind = rnd() % 10;
		put(&w.host, &down, rnd() % STREAMS, kind < 5 ? 1 + rnd() % 300 : kind < 9 ? 1 + rnd() % 60000 : 1 + rnd() % 700000);
		put(&w.viewer, &up, rnd() % STREAMS, kind < 9 ? 1 + rnd() % 60 : 1 + rnd() % 100000);
		w.hostAt = w.viewerAt = g_now;
	}
	bool all = false;
	const uint64_t patience = g_now + 60000 * MS;
	while (!all && g_now < patience)
	{
		step(&w, g_now + 10 * MS);
		all = !memcmp(down.sent, down.got, sizeof(down.sent)) && !memcmp(up.sent, up.got, sizeof(up.sent));
	}
	check_all(name, &down);
	check_all(name, &up);
	dg_stats s, v;
	dg_get_stats(w.host.d, &s);
	dg_get_stats(w.viewer.d, &v);
	printf("ok    %-22s %5llu messages, %4llu by TCP; %6llu datagrams of %u, %5.2f%% lost, %5llu again, %5llu recovered; rtt %.1f ms, %4.0f Mbit/s, usable %d %d\n",
	       name, (unsigned long long)s.messages, (unsigned long long)s.messagesByTcp, (unsigned long long)s.datagrams,
	       s.datagramSize, 100.0 * s.lost / (s.datagrams ? s.datagrams : 1), (unsigned long long)s.resent,
	       (unsigned long long)v.recovered, s.rttMs, s.rateMbps, s.usable, v.usable);
	world_free(&w);
}

// ---- A network that stops and comes back ----

static void test_fallback(void)
{
	const net good = { .mbps = 300, .delayMs = 2, .queueKB = 500 };
	world w;
	world_new(&w, good, good);
	ledger down = { .name = "fallback" }, up = { .name = "fallback" };
	w.viewer.got = w.host.got = check_got;
	w.viewer.user = &down;
	w.host.user = &up;
	uint64_t next = g_now;
	const uint64_t start = g_now;
	bool wasUsable = false, wentDown = false, cameBack = false;
	while (g_now < start + 12000 * MS)
	{
		step(&w, next);
		if (g_now < next)
			continue;
		next = g_now + 10 * MS;
		const double t = (g_now - start) / 1e9;
		w.there.n.blocked = w.back.n.blocked = t > 3 && t < 7;
		dg_stats s;
		dg_get_stats(w.host.d, &s);
		wasUsable |= t < 3 && s.usable;
		wentDown |= t > 3.7 && t < 7 && !s.usable;
		cameBack |= t > 8 && s.usable;
		put(&w.host, &down, 1 + rnd() % 3, 20000);
		put(&w.viewer, &up, 1, 30);
		w.hostAt = w.viewerAt = g_now;
	}
	while (g_now < start + 14000 * MS)
		step(&w, start + 14000 * MS);
	CHECK(wasUsable && wentDown && cameBack, "usable %d, down %d, back %d", wasUsable, wentDown, cameBack);
	check_all("fallback", &down);
	check_all("fallback", &up);
	world_free(&w);
}

// A gap at any moment around the start, with little to send: nothing gets stuck.
static void test_gaps(void)
{
	int stuck = 0, runs = 0;
	for (int i = 0; i < 3000; i++)
	{
		const net good = { .mbps = 300, .delayMs = 0.3 + 4 * unit(), .queueKB = 500 };
		world w;
		world_new(&w, good, good);
		ledger down = { .name = "gap" }, up = { .name = "gap" };
		w.viewer.got = w.host.got = check_got;
		w.viewer.user = &down;
		w.host.user = &up;
		const uint64_t start = g_now;
		const uint64_t from = start + rnd() % (60 * MS), to = from + rnd() % (600 * MS), every = (20 + rnd() % 400) * MS;
		uint64_t next = start;
		while (g_now < start + 4000 * MS)
		{
			w.there.n.blocked = w.back.n.blocked = g_now >= from && g_now < to;
			uint64_t until = next;
			if (g_now < from && from < until)
				until = from;
			else if (g_now < to && to < until)
				until = to;
			step(&w, until);
			if (g_now < next)
				continue;
			next = g_now + every;
			if (g_now > start + 2500 * MS)
				continue;
			put(&w.viewer, &up, rnd() % 2, 20);
			put(&w.host, &down, 1, 1 + rnd() % 30000);
			w.hostAt = w.viewerAt = g_now;
		}
		runs++;
		stuck += memcmp(down.sent, down.got, sizeof(down.sent)) || memcmp(up.sent, up.got, sizeof(up.sent));
		world_free(&w);
	}
	CHECK(!stuck, "%d of %d got stuck", stuck, runs);
}

// The viewer gets another address, or only small datagrams get through.
static void test_changes(void)
{
	const net good = { .mbps = 300, .delayMs = 2, .queueKB = 500 };
	for (int kind = 0; kind < 2; kind++)
	{
		world w;
		world_new(&w, good, good);
		ledger down = { .name = "changes" }, up = { .name = "changes" };
		w.viewer.got = w.host.got = check_got;
		w.viewer.user = &down;
		w.host.user = &up;
		const uint64_t start = g_now;
		uint64_t next = g_now;
		while (g_now < start + 10000 * MS)
		{
			step(&w, next);
			if (g_now < next)
				continue;
			next = g_now + 16 * MS;
			if (g_now > start + 2000 * MS)
			{
				if (kind)
					w.there.n.largest = w.back.n.largest = 1300;
				else
					memcpy(w.viewer.address, "moved", 5);
			}
			if (g_now > start + 9000 * MS)
				continue;
			put(&w.host, &down, 1, 40000);
			put(&w.viewer, &up, 1, 30);
			w.hostAt = w.viewerAt = g_now;
		}
		dg_stats h, v;
		dg_get_stats(w.host.d, &h);
		dg_get_stats(w.viewer.d, &v);
		CHECK(h.usable && v.usable, "kind %d: UDP did not come back (%d %d)", kind, h.usable, v.usable);
		CHECK(h.messagesByTcp < 150, "kind %d: %llu of %llu messages by TCP", kind, (unsigned long long)h.messagesByTcp,
		      (unsigned long long)h.messages);
		check_all("changes", &down);
		check_all("changes", &up);
		world_free(&w);
	}
}

// UDP stops for good: next to nothing goes on being sent.
static void test_quiet(void)
{
	const net good = { .mbps = 300, .delayMs = 2, .queueKB = 500 };
	world w;
	world_new(&w, good, good);
	ledger down = { .name = "quiet" }, up = { .name = "quiet" };
	w.viewer.got = w.host.got = check_got;
	w.viewer.user = &down;
	w.host.user = &up;
	const uint64_t start = g_now;
	uint64_t next = g_now, before = 0;
	while (g_now < start + 60000 * MS)
	{
		step(&w, next);
		if (g_now < next)
			continue;
		next = g_now + 100 * MS;
		w.there.n.noUDP = w.back.n.noUDP = g_now > start + 1000 * MS;
		if (g_now < start + 40000 * MS)
			before = w.back.count;
		put(&w.viewer, &up, 1, 30);
		w.viewerAt = g_now;
	}
	CHECK(w.back.count - before < 40, "%llu datagrams in 20 s", (unsigned long long)(w.back.count - before));
	world_free(&w);
}

// ---- Nobody else can use it ----

static void test_strangers(void)
{
	const net good = { .mbps = 300, .delayMs = 2, .queueKB = 500 };
	world w;
	world_new(&w, good, good);
	ledger l = { .name = "strangers" };
	w.viewer.got = w.host.got = check_got;
	w.viewer.user = w.host.user = &l;
	const uint8_t stranger[8] = "evil";
	uint8_t junk[1440];
	for (int i = 0; i < 2000; i++)
	{
		const size_t n = rnd() % sizeof(junk);
		for (size_t k = 0; k < n; k++)
			junk[k] = (uint8_t)rnd();
		junk[0] = 0xd6;
		junk[1] = 77;
		junk[2] = junk[3] = junk[4] = 0;
		CHECK(!dg_receive(w.host.d, stranger, 8, junk, n, g_now), "junk taken for a datagram");
	}
	CHECK(w.there.count == 0, "%llu answers to a stranger", (unsigned long long)w.there.count);

	// The viewer's own first datagram sent again from elsewhere: one answer, no larger, and nothing more.
	dg_poll(w.viewer.d, g_now);
	flight* f = w.back.head;
	CHECK(f != NULL, "no hello");
	const uint64_t before = w.there.bytes;
	for (int i = 0; i < 50; i++)
		dg_receive(w.host.d, stranger, 8, f->data, f->n, g_now);
	CHECK(w.there.bytes - before <= f->n, "answered %llu bytes to %zu", (unsigned long long)(w.there.bytes - before), f->n);
	uint8_t big[50000] = { 0 };
	const uint64_t count = w.there.count;
	dg_send(w.host.d, 1, big, sizeof(big), false, g_now);
	dg_poll(w.host.d, g_now);
	CHECK(w.there.count == count, "pictures went to an address that was not checked");
	world_free(&w);
}

// ---- Pictures as linkbench sends them ----

typedef struct
{
	double* v;
	size_t n, room;
} samples;
static void sample(samples* s, double v)
{
	if (s->n == s->room)
		s->v = realloc(s->v, (s->room = s->room ? s->room * 2 : 1024) * sizeof(double));
	s->v[s->n++] = v;
}
static int cmp(const void* a, const void* b)
{
	const double x = *(const double*)a, y = *(const double*)b;
	return x < y ? -1 : x > y;
}
static double pct(samples* s, double p)
{
	if (!s->n)
		return NAN;
	qsort(s->v, s->n, sizeof(double), cmp);
	const size_t i = (size_t)(s->n * p);
	return s->v[i < s->n ? i : s->n - 1];
}

typedef struct
{
	world* w;
	int outstanding;
	uint32_t number;
	uint64_t pending, lastAck, last;
	double bytes;
	samples latency, gap, input;
	uint8_t* junk;
} show;

static void show_pump(show* s)
{
	if (s->outstanding >= 2 && g_now - s->lastAck > 1000 * MS)
	{
		s->outstanding = 0;
		s->lastAck = g_now;
	}
	if (s->outstanding >= 2 || !s->pending)
		return;
	// macrdp has the encoder keep to what the network carries.
	dg_stats st;
	dg_get_stats(s->w->host.d, &st);
	const double most = st.rateMbps * 0.7e6 / 8 / 60;
	double size = fmin(s->bytes, most) * exp(0.6 * sqrt(-2 * log(unit() + 1e-9)) * cos(6.283185307 * unit()) - 0.18);
	if (!s->number++)
		size = s->bytes * 6;
	size = fmin(fmax(size, 200), 4e6);
	memcpy(s->junk, &s->pending, 8);
	s->pending = 0;
	s->outstanding++;
	dg_send(s->w->host.d, 1, s->junk, (size_t)size, false, g_now);
	s->w->hostAt = g_now;
}
static void show_picture(side* v, uint32_t stream, uint32_t barrier, uint8_t* p, size_t n)
{
	show* s = v->user;
	(void)barrier;
	(void)n;
	(void)stream;
	uint64_t at;
	memcpy(&at, p, 8);
	free(p);
	sample(&s->latency, (g_now - at) / 1e6);
	if (s->last)
		sample(&s->gap, (g_now - s->last) / 1e6);
	s->last = g_now;
	const uint8_t ack[8] = { 0 };
	dg_send(v->d, 1, ack, 8, false, g_now);
	s->w->viewerAt = g_now;
}
static void show_input(side* h, uint32_t stream, uint32_t barrier, uint8_t* p, size_t n)
{
	show* s = h->user;
	(void)barrier;
	(void)n;
	if (stream == 1)
	{
		s->outstanding -= s->outstanding > 0;
		s->lastAck = g_now;
		show_pump(s);
	}
	else
	{
		uint64_t at;
		memcpy(&at, p, 8);
		sample(&s->input, (g_now - at) / 1e6);
	}
	free(p);
}

static void bench(const char* name, net n, double mbps, double seconds, bool busy)
{
	world w;
	world_new(&w, n, n);
	w.busy = busy;
	show s = { .w = &w, .bytes = mbps * 1e6 / 8 / 60, .junk = calloc(1, 4 << 20), .lastAck = g_now };
	w.viewer.got = show_picture;
	w.host.got = show_input;
	w.viewer.user = w.host.user = &s;
	const uint64_t start = g_now, end = start + (uint64_t)(seconds * 1e9);
	uint64_t picture = g_now + 100 * MS, input = g_now + 100 * MS;
	while (g_now < end)
	{
		step(&w, picture < input ? picture : input);
		if (g_now >= picture)
		{
			picture += 1000 * MS / 60;
			s.pending = g_now;
			show_pump(&s);
		}
		if (g_now >= input)
		{
			input += 8 * MS;
			dg_send(w.viewer.d, 0, (const uint8_t*)&g_now, 8, false, g_now);
			w.viewerAt = g_now;
		}
	}
	int stalls = 0;
	for (size_t i = 0; i < s.gap.n; i++)
		stalls += s.gap.v[i] > 50;
	dg_stats h, v;
	dg_get_stats(w.host.d, &h);
	dg_get_stats(w.viewer.d, &v);
	printf("%-10s %4.0f Mbit/s %5.1f fps  pictures p50 %5.1f p95 %5.1f p99 %5.1f max %6.1f  gaps %3d longest %4.0f  input p50 %4.1f p99 %5.1f max %5.1f | "
	       "lost %4.1f%% again %5.2f%% rate %4.0f tcp %llu\n",
	       name, mbps, s.latency.n / seconds, pct(&s.latency, 0.5), pct(&s.latency, 0.95), pct(&s.latency, 0.99), pct(&s.latency, 1), stalls,
	       pct(&s.gap, 1), pct(&s.input, 0.5), pct(&s.input, 0.99), pct(&s.input, 1), 100.0 * w.there.dropped / w.there.count,
	       100.0 * h.resent / h.datagrams, h.rateMbps, (unsigned long long)h.messagesByTcp);
	free(s.junk);
	free(s.latency.v);
	free(s.gap.v);
	free(s.input.v);
	world_free(&w);
}

int main(int argc, char** argv)
{
	if (argc > 1 && !strcmp(argv[1], "bench"))
	{
		const double seconds = argc > 2 ? atof(argv[2]) : 30;
		const double rates[] = { 15, 40, 100 };
		const int only = argc > 3 ? atoi(argv[3]) : 0;
		for (int i = 0; i < 3; i++)
		{
			const double r = rates[i];
			if (only && only != (int)r)
				continue;
			for (int k = 0; k < NETS; k++)
				bench(g_nets[k].name, g_nets[k], r, seconds, argc > 4);
		}
		return 0;
	}
	if (argc > 1)
		g_seed = strtoull(argv[1], NULL, 10) * 2654435761u + 1;
	test_fec();
	test_strangers();
	test_fallback();
	test_gaps();
	test_changes();
	test_quiet();
	const net lan = { .mbps = 900, .delayMs = 0.5, .queueKB = 512 }, wifi = { .mbps = 200, .delayMs = 2, .jitterMs = 4, .loss = 0.01, .queueKB = 512 };
	net n;
	test_contents("lan", lan, lan, 5);
	test_contents("wifi", wifi, wifi, 5);
	n = (net){ .mbps = 100, .delayMs = 5, .loss = 0.2, .jitterMs = 3, .reorder = 0.05, .duplicate = 0.05, .corrupt = 0.02, .queueKB = 200 };
	test_contents("very bad", n, n, 5);
	n = (net){ .mbps = 300, .delayMs = 2, .gapEvery = 1, .gapMs = 300, .queueKB = 512 };
	test_contents("gaps", n, n, 5);
	n = lan;
	n.largest = 1250;
	test_contents("small datagrams", n, n, 3);
	n = lan;
	n.blocked = true;
	test_contents("blocked", n, n, 3);
	test_contents("blocked one way", lan, n, 3);
	test_contents("blocked other way", n, lan, 3);
	n = (net){ .mbps = 20, .delayMs = 40, .loss = 0.02, .queueKB = 100 };
	test_contents("far and narrow", n, n, 3);
	printf(failures ? "%d failures\n" : "all good\n", failures);
	return failures != 0;
}
