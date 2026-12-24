// macrdp: how pictures and input travel between macrdp and macrdp Viewer over
// a given network, without a screen or an encoder. Pictures of made-up bytes
// are paced as viewer.m paces real ones (60 a second, two on their way, the
// newest replaces one that waits), and small input messages go the other way.
//
//   linkbench serve PORT CERT KEY tcp|udp [Mbit/s] [fps]
//   linkbench view HOST PORT SECONDS NAME
//
// The viewer's side prints what arrived; macrdp's side what the input took.
// Both on one Mac, so on one clock; tools/transport/net.sh makes the network.

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <pthread/qos.h>
#endif

#include <openssl/err.h>
#include <openssl/rand.h>
#include <openssl/ssl.h>

#include "../../transport/crypto_openssl.h"
#include "../../transport/dglink.h"

enum
{
	T_HELLO = 1,
	T_ACK = 3,
	T_INPUT = 4,
	T_PICTURE = 66,
	T_OFFER = 71,
	T_NUMBERED = 72,
};

static uint64_t now_ns(void)
{
#ifdef __APPLE__
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#else
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
#endif
}

static void urgent(void)
{
#ifdef __APPLE__
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
#endif
}

static void w32(uint8_t* p, uint32_t v)
{
	memcpy(p, &v, 4);
}
static void w64(uint8_t* p, uint64_t v)
{
	memcpy(p, &v, 8);
}
static uint32_t r32(const uint8_t* p)
{
	uint32_t v;
	memcpy(&v, p, 4);
	return v;
}
static uint64_t r64(const uint8_t* p)
{
	uint64_t v;
	memcpy(&v, p, 8);
	return v;
}

// ---- Numbers ----

typedef struct
{
	double* v;
	size_t n, room;
} samples;

static void sample(samples* s, double v)
{
	if (s->n == s->room)
	{
		s->room = s->room ? s->room * 2 : 1024;
		s->v = realloc(s->v, s->room * sizeof(double));
	}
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
	const size_t i = (size_t)((double)s->n * p);
	return s->v[i < s->n ? i : s->n - 1];
}

// ---- One TLS connection: a queue out, whole messages in ----

typedef struct out
{
	struct out* next;
	size_t n;
	uint8_t data[];
} out;

typedef struct conn
{
	int fd;
	SSL* ssl;
	int wake[2];
	pthread_mutex_t lock;
	out *head, *tail;
	size_t at;
	atomic_bool closed;
	dgcrypto* crypto;
	dgport* port;
	_Atomic(dglink*) link;
	void (*got)(struct conn*, uint8_t type, const uint8_t* p, size_t n);
	void* user;
} conn;

static void conn_send(conn* c, uint8_t type, const void* a, size_t an, const void* b, size_t bn)
{
	out* o = malloc(sizeof(out) + 5 + an + bn);
	o->next = NULL;
	o->n = 5 + an + bn;
	w32(o->data, (uint32_t)(1 + an + bn));
	o->data[4] = type;
	memcpy(o->data + 5, a, an);
	if (bn)
		memcpy(o->data + 5 + an, b, bn);
	pthread_mutex_lock(&c->lock);
	if (c->tail)
		c->tail->next = o;
	else
		c->head = o;
	c->tail = o;
	pthread_mutex_unlock(&c->lock);
	const char w = 1;
	(void)!write(c->wake[1], &w, 1);
}

// ---- The same messages by UDP ----

enum
{
	S_INPUT = 0,
	S_PICTURES = 1,
	S_ACKS = 2,
};

static void link_deliver(void* context, uint32_t stream, uint32_t barrier, uint8_t* m, size_t n)
{
	conn* c = context;
	(void)stream;
	(void)barrier;
	c->got(c, m[0], m + 1, n - 1);
	free(m);
}
static void link_tcp(void* context, uint32_t stream, uint32_t number, uint32_t barrier, const uint8_t* m, size_t n)
{
	uint8_t head[12];
	w32(head, stream);
	w32(head + 4, number);
	w32(head + 8, barrier);
	conn_send(context, T_NUMBERED, head, 12, m, n);
}
static bool link_seal(void* c, const uint8_t* nonce, const uint8_t* aad, size_t an, const uint8_t* in, size_t n, uint8_t* out)
{
	return dgcrypto_seal(((conn*)c)->crypto, nonce, aad, an, in, n, out);
}
static bool link_open(void* c, const uint8_t* nonce, const uint8_t* aad, size_t an, const uint8_t* in, size_t n, uint8_t* out)
{
	return dgcrypto_open(((conn*)c)->crypto, nonce, aad, an, in, n, out);
}
static const dglink_callbacks g_link = { NULL, link_seal, link_open, link_deliver, link_tcp };

static void conn_link(conn* c, dgport* port, uint32_t id, const uint8_t* sendKey, const uint8_t* receiveKey, const struct sockaddr* peer, socklen_t size)
{
	c->crypto = dgcrypto_new(sendKey, receiveKey);
	dglink_callbacks cb = g_link;
	cb.context = c;
	c->link = dglink_new(port, id, peer, size, &cb);
}

static void put(conn* c, uint32_t stream, uint8_t type, const void* a, size_t an, const void* b, size_t bn)
{
	if (!c->link)
	{
		conn_send(c, type, a, an, b, bn);
		return;
	}
	uint8_t* m = malloc(1 + an + bn);
	m[0] = type;
	memcpy(m + 1, a, an);
	if (bn)
		memcpy(m + 1 + an, b, bn);
	dglink_send(c->link, stream, m, 1 + an + bn, false);
	free(m);
}

static void offered(conn* c, const uint8_t* p)
{
	struct sockaddr_in here = { .sin_family = AF_INET }, there;
	socklen_t n = sizeof(there);
	getpeername(c->fd, (struct sockaddr*)&there, &n);
	c->port = dgport_open((struct sockaddr*)&here, sizeof(here));
	conn_link(c, c->port, r32(p), p + 4 + DG_KEY_SIZE, p + 4, (struct sockaddr*)&there, n);
}

static void conn_got(conn* c, uint8_t type, const uint8_t* p, size_t n)
{
	if (type == T_OFFER && n == 4 + 2 * DG_KEY_SIZE)
		offered(c, p);
	else if (type == T_NUMBERED && n > 12 && c->link)
		dglink_receive_tcp(c->link, r32(p), r32(p + 4), r32(p + 8), p + 12, n - 12);
	else
		c->got(c, type, p, n);
}

static void conn_run(conn* c, uint64_t until)
{
	size_t have = 0, room = 1 << 20;
	uint8_t* in = malloc(room);
	fcntl(c->fd, F_SETFL, fcntl(c->fd, F_GETFL) | O_NONBLOCK);
	while (!until || now_ns() < until)
	{
		bool wantWrite = false;
		for (;;)
		{
			pthread_mutex_lock(&c->lock);
			out* o = c->head;
			pthread_mutex_unlock(&c->lock);
			if (!o)
				break;
			const int n = SSL_write(c->ssl, o->data + c->at, (int)(o->n - c->at));
			if (n <= 0)
			{
				const int e = SSL_get_error(c->ssl, n);
				if (e != SSL_ERROR_WANT_WRITE && e != SSL_ERROR_WANT_READ)
					goto end;
				wantWrite = true;
				break;
			}
			c->at += (size_t)n;
			if (c->at == o->n)
			{
				pthread_mutex_lock(&c->lock);
				c->head = o->next;
				if (!c->head)
					c->tail = NULL;
				pthread_mutex_unlock(&c->lock);
				free(o);
				c->at = 0;
			}
		}
		for (;;)
		{
			if (room - have < 65536)
				in = realloc(in, room *= 2);
			const int n = SSL_read(c->ssl, in + have, 65536);
			if (n <= 0)
			{
				const int e = SSL_get_error(c->ssl, n);
				if (e != SSL_ERROR_WANT_READ && e != SSL_ERROR_WANT_WRITE)
					goto end;
				break;
			}
			have += (size_t)n;
			size_t used = 0;
			while (have - used >= 4 && have - used - 4 >= r32(in + used))
			{
				const uint32_t len = r32(in + used);
				conn_got(c, in[used + 4], in + used + 5, len - 1);
				used += 4 + len;
			}
			if (used)
				memmove(in, in + used, have -= used);
		}
		struct pollfd f[2] = { { .fd = c->fd, .events = (short)(POLLIN | (wantWrite ? POLLOUT : 0)) },
			                   { .fd = c->wake[0], .events = POLLIN } };
		poll(f, 2, 100);
		if (f[1].revents & POLLIN)
		{
			char drain[64];
			while (read(c->wake[0], drain, sizeof(drain)) > 0)
			{
			}
		}
	}
end:
	c->closed = true;
	free(in);
}

static conn* conn_new(int fd, SSL_CTX* ctx, bool server)
{
	conn* c = calloc(1, sizeof(conn));
	c->fd = fd;
	pthread_mutex_init(&c->lock, NULL);
	(void)!pipe(c->wake);
	fcntl(c->wake[0], F_SETFL, O_NONBLOCK);
	fcntl(c->wake[1], F_SETFL, O_NONBLOCK);
	const int one = 1, lowat = 16384;
	setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
	if (server)
		setsockopt(fd, IPPROTO_TCP, TCP_NOTSENT_LOWAT, &lowat, sizeof(lowat));
	c->ssl = SSL_new(ctx);
	SSL_set_fd(c->ssl, fd);
	if ((server ? SSL_accept(c->ssl) : SSL_connect(c->ssl)) != 1)
	{
		fprintf(stderr, "linkbench: TLS failed\n");
		return NULL;
	}
	return c;
}

// ---- macrdp's side ----

typedef struct
{
	conn* c;
	pthread_mutex_t lock;
	double bytes; // of a picture, on average
	int fps;
	int outstanding;
	uint32_t number;
	uint64_t pending, lastAck;
	uint32_t resets, skipped;
	samples input;
	unsigned seed;
	uint8_t* junk;
} source;

#define JUNK (4u << 20)

// With the lock held.
static void pump(source* s)
{
	const uint64_t now = now_ns();
	if (s->outstanding >= 2 && now - s->lastAck > 1000000000ull)
	{
		s->outstanding = 0;
		s->lastAck = now;
		s->resets++;
	}
	if (s->outstanding >= 2 || !s->pending)
		return;
	// Screen contents: most pictures small, some several times the average.
	const double u = (rand_r(&s->seed) + 1.0) / (RAND_MAX + 2.0), v = (rand_r(&s->seed) + 1.0) / (RAND_MAX + 2.0);
	double size = s->bytes * exp(0.6 * sqrt(-2 * log(u)) * cos(6.283185307 * v) - 0.18);
	if (s->number == 0)
		size = s->bytes * 6;
	size = fmin(fmax(size, 200), JUNK);
	uint8_t head[12];
	w32(head, ++s->number);
	w64(head + 4, s->pending);
	s->pending = 0;
	s->outstanding++;
	put(s->c, S_PICTURES, T_PICTURE, head, 12, s->junk, (size_t)size);
}

static void source_got(conn* c, uint8_t type, const uint8_t* p, size_t n)
{
	source* s = c->user;
	if (type == T_ACK)
	{
		pthread_mutex_lock(&s->lock);
		if (s->outstanding > 0)
			s->outstanding--;
		s->lastAck = now_ns();
		pump(s);
		pthread_mutex_unlock(&s->lock);
	}
	else if (type == T_INPUT && n >= 8)
		sample(&s->input, (double)(now_ns() - r64(p)) / 1e6);
}

static void* capture_thread(void* arg)
{
	source* s = arg;
	urgent();
	uint64_t next = now_ns();
	while (!s->c->closed)
	{
		next += 1000000000ull / (uint64_t)s->fps;
		const uint64_t now = now_ns();
		if (next > now)
			usleep((useconds_t)((next - now) / 1000));
		pthread_mutex_lock(&s->lock);
		if (s->pending)
			s->skipped++;
		s->pending = now_ns();
		pump(s);
		pthread_mutex_unlock(&s->lock);
	}
	return NULL;
}

static int serve(int argc, char** argv)
{
	const int port = atoi(argv[2]);
	SSL_CTX* ctx = SSL_CTX_new(TLS_server_method());
	SSL_CTX_set_mode(ctx, SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
	if (SSL_CTX_use_certificate_chain_file(ctx, argv[3]) != 1 || SSL_CTX_use_PrivateKey_file(ctx, argv[4], SSL_FILETYPE_PEM) != 1)
		return 1;
	const double mbps = argc > 6 ? atof(argv[6]) : 40;
	const int fps = argc > 7 ? atoi(argv[7]) : 60;
	const int fd = socket(AF_INET, SOCK_STREAM, 0), one = 1;
	setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons((uint16_t)port) };
	if (bind(fd, (struct sockaddr*)&a, sizeof(a)) || listen(fd, 4))
		return perror("linkbench"), 1;
	dgport* udp = NULL;
	if (!strcmp(argv[5], "udp") && !(udp = dgport_open((struct sockaddr*)&a, sizeof(a))))
		return perror("linkbench: UDP"), 1;
	uint8_t* junk = malloc(JUNK);
	for (size_t i = 0; i < JUNK; i++)
		junk[i] = (uint8_t)(i * 2654435761u >> 13);
	for (;;)
	{
		const int in = accept(fd, NULL, NULL);
		if (in < 0)
			continue;
		conn* c = conn_new(in, ctx, true);
		if (!c)
			continue;
		source s = { .c = c, .bytes = mbps * 1e6 / 8 / fps, .fps = fps, .seed = 7, .junk = junk, .lastAck = now_ns() };
		pthread_mutex_init(&s.lock, NULL);
		c->user = &s;
		c->got = source_got;
		if (udp)
		{
			uint8_t offer[4 + 2 * DG_KEY_SIZE];
			RAND_bytes(offer, sizeof(offer));
			offer[0] |= 1;
			conn_link(c, udp, r32(offer), offer + 4, offer + 4 + DG_KEY_SIZE, NULL, 0);
			conn_send(c, T_OFFER, offer, sizeof(offer), NULL, 0);
		}
		pthread_t t;
		pthread_create(&t, NULL, capture_thread, &s);
		conn_run(c, 0);
		pthread_join(t, NULL);
		if (c->link)
		{
			dg_stats u;
			dglink_stats(c->link, &u);
			dglink_free(c->link);
			printf("  UDP: %llu datagrams of %u, %.2f%% lost, %.2f%% sent again; round trip %.1f ms, the network takes %.0f Mbit/s; %llu of %llu messages by TCP\n",
			       (unsigned long long)u.datagrams, u.datagramSize, 100.0 * (double)u.lost / (double)u.datagrams,
			       100.0 * (double)u.resent / (double)u.datagrams, u.rttMs, u.rateMbps, (unsigned long long)u.messagesByTcp,
			       (unsigned long long)u.messages);
		}
		printf("  input to macrdp: p50 %.1f ms, p95 %.1f, p99 %.1f, max %.1f (%zu); pictures sent %u, replaced %u, started again %u\n",
		       pct(&s.input, 0.5), pct(&s.input, 0.95), pct(&s.input, 0.99), pct(&s.input, 1), s.input.n, s.number, s.skipped,
		       s.resets);
		fflush(stdout);
		close(in);
	}
}

// ---- The viewer's side ----

typedef struct
{
	samples latency, gap;
	uint64_t last, start;
	double bytes;
} sink;

static void sink_got(conn* c, uint8_t type, const uint8_t* p, size_t n)
{
	sink* s = c->user;
	if (type != T_PICTURE || n < 12)
		return;
	const uint64_t now = now_ns();
	sample(&s->latency, (double)(now - r64(p + 4)) / 1e6);
	if (s->last)
		sample(&s->gap, (double)(now - s->last) / 1e6);
	s->last = now;
	s->bytes += (double)n;
	put(c, S_ACKS, T_ACK, p, 4, NULL, 0);
}

static samples g_sleeps; // how long 8 ms take here

static void* input_thread(void* arg)
{
	conn* c = arg;
	urgent();
	while (!c->closed)
	{
		const uint64_t before = now_ns();
		usleep(8000);
		sample(&g_sleeps, (double)(now_ns() - before) / 1e6);
		uint8_t m[8];
		w64(m, now_ns());
		put(c, S_INPUT, T_INPUT, m, 8, NULL, 0);
	}
	return NULL;
}

static int view(char** argv)
{
	const double seconds = atof(argv[4]);
	SSL_CTX* ctx = SSL_CTX_new(TLS_client_method());
	SSL_CTX_set_mode(ctx, SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
	const int fd = socket(AF_INET, SOCK_STREAM, 0);
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons((uint16_t)atoi(argv[3])) };
	inet_pton(AF_INET, argv[2], &a.sin_addr);
	if (connect(fd, (struct sockaddr*)&a, sizeof(a)))
		return perror("linkbench"), 1;
	conn* c = conn_new(fd, ctx, false);
	if (!c)
		return 1;
	sink s = { .start = now_ns() };
	c->user = &s;
	c->got = sink_got;
	pthread_t t;
	pthread_create(&t, NULL, input_thread, c);
	conn_run(c, now_ns() + (uint64_t)(seconds * 1e9));
	pthread_join(t, NULL);
	dglink_free(c->link);
	dgport_close(c->port);
	int stalls = 0;
	for (size_t i = 0; i < s.gap.n; i++)
		stalls += s.gap.v[i] > 50;
	const double took = (double)(now_ns() - s.start) / 1e9;
	printf("%-30s %5.1f fps %5.1f Mbit/s  latency p50 %6.1f p95 %6.1f p99 %6.1f max %6.1f ms  gaps over 50 ms: %d, longest %.0f ms\n",
	       argv[5], (double)s.latency.n / took, s.bytes * 8 / took / 1e6, pct(&s.latency, 0.5), pct(&s.latency, 0.95),
	       pct(&s.latency, 0.99), pct(&s.latency, 1), stalls, pct(&s.gap, 1));
	struct rusage u;
	getrusage(RUSAGE_SELF, &u);
	printf("  viewer: %.0f%% of a processor, %.0f switches/s; 8 ms sleeps take p50 %.1f p95 %.1f ms\n",
	       100 * ((double)(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + (double)(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6) / took,
	       (double)(u.ru_nvcsw + u.ru_nivcsw) / took, pct(&g_sleeps, 0.5), pct(&g_sleeps, 0.95));
	SSL_shutdown(c->ssl);
	close(fd);
	return 0;
}

int main(int argc, char** argv)
{
	signal(SIGPIPE, SIG_IGN);
	urgent();
	if (argc >= 6 && !strcmp(argv[1], "serve"))
		return serve(argc, argv);
	if (argc >= 6 && !strcmp(argv[1], "view"))
		return view(argv);
	fprintf(stderr, "usage: linkbench serve PORT CERT KEY tcp [Mbit/s] [fps] | view HOST PORT SECONDS NAME\n");
	return 2;
}
