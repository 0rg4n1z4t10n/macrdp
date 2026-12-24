// macrdp: messages over UDP. See dgram.h and docs/viewer-transport.md.

#include "dgram.h"

#include <limits.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "fec.h"

#define MS 1000000ull
#define NEVER UINT64_MAX

enum
{
	HEADER = 13, // kind, connection, number
	DATA_HEADER = 23,
	KIND = 0xd6,
	PACKET_REFS = 8,
	MAX_RANGES = 32,
	MAX_MESSAGE = 64 << 20,
	MAX_WAITING = 128 << 20,
	MAX_MESSAGES = 4096, // waiting, incomplete or for others
	MAX_AHEAD = 1 << 16, // messages of a stream past the next one
	BULK = 256 << 10,
	KEPT = 2 << 20,
};

enum
{
	FRAME_PADDING = 0,
	FRAME_ACK = 1,
	FRAME_DATA = 2,
	FRAME_PING = 3,
	FRAME_HELLO = 4,
	FRAME_REPLY = 5,
	FRAME_CONFIRM = 6,
};

// ---- Sending ----

typedef enum
{
	UNSENT,
	FLYING,
	ARRIVED,
	LOST,
	AGAIN, // lost, and in line to be sent again
} piece_state;

typedef struct
{
	uint16_t need, arrived, flying, coming; // coming: unsent or in line to be sent again
} block;

typedef struct message
{
	struct message *next, *previous;
	uint32_t stream, number, barrier;
	uint8_t* data;
	uint32_t n;
	uint16_t size; // of a piece
	int count, blocks, rows, total; // data pieces, blocks, parity rows a block, all pieces
	uint8_t* state;
	block* block;
	int blocksLeft;
	int cursor; // the first piece never sent
	uint16_t* again;
	int againHead, againCount;
	uint64_t secondAt; // when the second copy of a message of one piece goes
	int references;
	bool unlinked;
} message;

// A message that went by TCP. If UDP comes back first, it goes that way too,
// so that what follows it does not have to wait for TCP.
typedef struct kept
{
	struct kept* next;
	uint64_t ns;
	uint32_t stream, number, barrier;
	size_t n;
	uint8_t data[];
} kept;

typedef struct
{
	uint64_t sentNs;
	uint32_t burst;
	uint16_t bytes;
	uint8_t state; // 0 not tracked, 1 flying, 2 arrived, 3 lost
	uint8_t count;
	struct
	{
		message* m;
		uint16_t piece;
	} refs[PACKET_REFS];
} packet;

typedef struct
{
	uint32_t id, next;
} stream;

typedef struct
{
	stream* v;
	uint32_t count, room; // open addressing, room a power of two
} streams;

// ---- Receiving ----

typedef struct incoming
{
	struct incoming* next;
	uint32_t stream, number, barrier;
	uint32_t n;
	uint16_t size;
	int count, blocks;
	uint8_t* data;
	bool* have;
	int left; // blocks with pieces missing
	struct
	{
		uint16_t need, have, parityCount;
		struct parity_piece* parity;
	} * block;
	bool complete;
	size_t cost;
} incoming;

typedef struct parity_piece
{
	struct parity_piece* next;
	int row;
	uint8_t data[];
} parity_piece;

typedef struct
{
	uint64_t low, high;
} range;

struct dg
{
	bool viewer;
	uint32_t connection;
	dg_callbacks cb;

	// The way to the other side
	uint8_t address[DG_MAX_ADDRESS];
	size_t addressSize;
	bool confirmed; // the other side can receive at address
	bool heard;     // the viewer: macrdp knows so
	bool down;
	uint32_t datagramSize;
	uint64_t token, challenge;
	uint8_t challenged[DG_MAX_ADDRESS];
	size_t challengedSize;
	uint32_t replySize;
	uint64_t helloAt;
	int hellos;

	// Sending
	uint64_t nextPacket;
	packet* packets; // ring
	size_t packetRoom;
	uint64_t firstPacket; // the oldest still in the ring
	uint64_t firstFlying; // no older one is under way
	message *head, *tail;
	streams out;
	kept *keptFirst, *keptLast;
	size_t keptBytes;
	uint64_t flyingBytes;
	int flyingCount;
	uint32_t burst;
	bool idle;
	uint64_t paceNs; // when the next datagram may go
	uint64_t wakeAt; // when it wanted to be called to send more
	double lateNs;   // how much later that is, lately
	uint64_t largestArrived;
	uint64_t largestArrivedSentNs;
	bool anyArrived;
	int reorder;
	int timeouts;
	uint64_t lastProgressNs; // when the other side last acknowledged something new
	uint64_t probeAt;
	int probes; // datagrams that may go although nothing is being acknowledged

	// The network
	double srtt, rttvar; // ns
	uint64_t minRtt, minRttNs;
	double rate; // bytes a second
	double fastest; // what has been seen to arrive, lately
	bool starting;
	double lossRate, parityLoss;
	int tried, triedLost;
	double slowedFor, usualLoss;
	int queuedFor;
	uint64_t judgedNs; // when the rate last had reason to change
	uint64_t slowedNs, packetNs; // packetNs: when the last datagram went
	int resolved, resolvedLost;
	int lostRun;
	uint64_t receiverTime; // µs, unwrapped
	bool haveReceiverTime;
	int64_t base[2]; // the shortest way there in this and the last spell, µs
	uint64_t baseNs;
	double queueUs;
	struct
	{
		bool on;
		uint32_t burst;
		uint64_t sentNs, receiverUs, lastSentNs, lastReceiverUs;
		uint64_t bytes;
		int count, lost;
		int64_t delay;
	} window;

	// Receiving
	range ranges[MAX_RANGES];
	int rangeCount;
	uint64_t floor; // everything below has been seen or is too old
	uint64_t largestNs;
	uint64_t lastReceivedNs;
	int unacknowledged;
	uint64_t ackAt;
	streams in;
	incoming* waiting;
	size_t waitingBytes;
	int waitingCount;

	dg_stats stats;
};

// ---- Bytes ----

static void w16(uint8_t* p, uint32_t v)
{
	p[0] = (uint8_t)v;
	p[1] = (uint8_t)(v >> 8);
}
static void w32(uint8_t* p, uint32_t v)
{
	w16(p, v);
	w16(p + 2, v >> 16);
}
static void w64(uint8_t* p, uint64_t v)
{
	w32(p, (uint32_t)v);
	w32(p + 4, (uint32_t)(v >> 32));
}
static uint16_t r16(const uint8_t* p)
{
	return (uint16_t)(p[0] | (p[1] << 8));
}
static uint32_t r32(const uint8_t* p)
{
	return (uint32_t)r16(p) | ((uint32_t)r16(p + 2) << 16);
}
static uint64_t r64(const uint8_t* p)
{
	return (uint64_t)r32(p) | ((uint64_t)r32(p + 4) << 32);
}

static uint64_t random64(void)
{
#ifdef __APPLE__
	uint64_t v;
	arc4random_buf(&v, sizeof(v));
	return v;
#else
	extern long int random(void);
	return ((uint64_t)random() << 42) ^ ((uint64_t)random() << 21) ^ (uint64_t)random();
#endif
}

// ---- Streams ----

static stream* find_stream(streams* s, uint32_t id)
{
	if ((s->count + 1) * 2 > s->room)
	{
		streams old = *s;
		s->room = old.room ? old.room * 2 : 16;
		s->v = calloc(s->room, sizeof(stream));
		s->count = 0;
		for (uint32_t i = 0; i < old.room; i++)
		{
			if (old.v[i].next)
				*find_stream(s, old.v[i].id) = old.v[i];
		}
		free(old.v);
	}
	// next starts at 1, so that 0 marks a free place.
	uint32_t i = (id * 2654435761u) & (s->room - 1);
	while (s->v[i].next && s->v[i].id != id)
		i = (i + 1) & (s->room - 1);
	if (!s->v[i].next)
	{
		s->v[i] = (stream){ id, 1 };
		s->count++;
	}
	return &s->v[i];
}

// ---- Messages being sent ----

static int block_of(const message* m, int piece)
{
	return (piece < m->count ? piece : piece - m->count) % m->blocks;
}

static void free_message(message* m)
{
	free(m->data);
	free(m->state);
	free(m->block);
	free(m->again);
	free(m);
}

static void release(message* m)
{
	if (--m->references == 0 && m->unlinked)
		free_message(m);
}

static void unlink_message(dg* d, message* m)
{
	if (m->previous)
		m->previous->next = m->next;
	else
		d->head = m->next;
	if (m->next)
		m->next->previous = m->previous;
	else
		d->tail = m->previous;
	m->unlinked = true;
	if (!m->references)
		free_message(m);
}

// Enough parity that a message seldom has to wait for a piece to be sent again.
static int parity_rows(const dg* d, int need, bool single)
{
	if (single)
		return 1;
	const double loss = fmin(d->parityLoss, 0.3), mean = need * loss;
	const int rows = 1 + (loss > 0.0005 ? (int)ceil(mean + 1.5 * sqrt(mean)) : 0);
	return rows < need / 2 + 1 ? rows : need / 2 + 1;
}

static void trim_kept(dg* d, uint64_t now, size_t room)
{
	while (d->keptFirst && (d->keptBytes > room || (int64_t)(now - d->keptFirst->ns) > (int64_t)(3000 * MS)))
	{
		kept* k = d->keptFirst;
		d->keptFirst = k->next;
		if (!k->next)
			d->keptLast = NULL;
		d->keptBytes -= k->n;
		free(k);
	}
}

static void by_tcp(dg* d, uint32_t id, uint32_t number, uint32_t barrier, const uint8_t* data, size_t n, bool bulk, uint64_t now)
{
	d->stats.messagesByTcp++;
	if (!bulk && n < KEPT)
	{
		trim_kept(d, now, KEPT - n);
		kept* k = malloc(sizeof(kept) + n);
		*k = (kept){ NULL, now, id, number, barrier, n };
		memcpy(k->data, data, n);
		if (d->keptLast)
			d->keptLast->next = k;
		else
			d->keptFirst = k;
		d->keptLast = k;
		d->keptBytes += n;
	}
	d->cb.tcp(d->cb.context, id, number, barrier, data, n);
}

// Returns false if it has too many pieces.
static bool enqueue(dg* d, uint32_t id, uint32_t number, uint32_t barrier, const uint8_t* data, size_t n, uint64_t now)
{
	if (!d->flyingCount && !d->head)
		d->lastProgressNs = now;
	message* m = calloc(1, sizeof(message));
	m->stream = id;
	m->number = number;
	m->barrier = barrier;
	m->n = (uint32_t)n;
	m->data = malloc(n);
	memcpy(m->data, data, n);
	const uint32_t most = d->datagramSize - HEADER - DG_TAG_SIZE - DATA_HEADER;
	const bool single = n <= most;
	m->size = (uint16_t)(single ? n : most);
	m->count = (int)((n + m->size - 1) / m->size);
	m->blocks = (m->count + FEC_MAX_DATA - 1) / FEC_MAX_DATA;
	const int need = (m->count + m->blocks - 1) / m->blocks;
	m->rows = parity_rows(d, need, single);
	if (m->rows > FEC_MAX_PARITY)
		m->rows = FEC_MAX_PARITY;
	m->total = m->count + m->rows * m->blocks;
	// Pieces are numbered with 16 bits.
	if (m->total > 65535)
	{
		m->rows = 0;
		m->total = m->count;
	}
	if (m->total > 65535)
	{
		free_message(m);
		return false;
	}
	m->state = calloc((size_t)m->total, 1);
	m->block = calloc((size_t)m->blocks, sizeof(block));
	m->blocksLeft = m->blocks;
	for (int i = 0; i < m->blocks; i++)
	{
		m->block[i].need = (uint16_t)((m->count - i + m->blocks - 1) / m->blocks);
		m->block[i].coming = (uint16_t)(m->block[i].need + m->rows);
	}
	m->again = malloc((size_t)m->total * sizeof(uint16_t));
	m->previous = d->tail;
	if (d->tail)
		d->tail->next = m;
	else
		d->head = m;
	d->tail = m;
	return true;
}

void dg_send(dg* d, uint32_t id, const uint8_t* data, size_t n, bool bulk, uint64_t now)
{
	if (!n || n > MAX_MESSAGE)
		return;
	const uint32_t barrier = id == DG_CONTROL ? 0 : find_stream(&d->out, DG_CONTROL)->next;
	const uint32_t number = find_stream(&d->out, id)->next++;
	bulk = bulk && n > BULK;
	d->stats.messages++;
	if (!d->confirmed || d->down || bulk || !enqueue(d, id, number, barrier, data, n, now))
		by_tcp(d, id, number, barrier, data, n, bulk, now);
}

static void became_usable(dg* d, uint64_t now)
{
	d->confirmed = true;
	d->down = false;
	d->lastProgressNs = now;
	d->timeouts = 0;
	trim_kept(d, now, KEPT);
	for (const kept* k = d->keptFirst; k; k = k->next)
		enqueue(d, k->stream, k->number, k->barrier, k->data, k->n, now);
	trim_kept(d, now, 0);
}

// Puts lost pieces in line again where what has arrived and what is under way
// would not make the block whole.
static void fill_block(dg* d, message* m, int b)
{
	block* k = &m->block[b];
	if (k->arrived >= k->need || k->arrived + k->flying + k->coming >= k->need)
		return;
	int want = k->need - k->arrived - k->flying - k->coming;
	if (d->lossRate > 0.01 || d->timeouts)
		want++;
	for (int pass = 0; pass < 2 && want > 0; pass++)
	{
		const int first = pass ? m->count : 0, end = pass ? m->total : m->count;
		for (int i = first + b; i < end && want > 0; i += m->blocks)
		{
			if (m->state[i] != LOST)
				continue;
			m->state[i] = AGAIN;
			m->again[(m->againHead + m->againCount++) % m->total] = (uint16_t)i;
			k->coming++;
			want--;
		}
	}
}

static void piece_lost(dg* d, message* m, int piece)
{
	if (m->unlinked || m->state[piece] != FLYING)
		return;
	const int b = block_of(m, piece);
	m->state[piece] = LOST;
	m->block[b].flying--;
	fill_block(d, m, b);
}

static void piece_arrived(dg* d, message* m, int piece)
{
	if (m->unlinked || m->state[piece] == ARRIVED)
		return;
	block* k = &m->block[block_of(m, piece)];
	if (m->state[piece] == FLYING)
		k->flying--;
	else if (m->state[piece] == AGAIN)
	{
		// It was only late.
		for (int i = 0; i < m->againCount; i++)
		{
			const int at = (m->againHead + i) % m->total;
			if (m->again[at] != piece)
				continue;
			for (int j = i; j + 1 < m->againCount; j++)
				m->again[(m->againHead + j) % m->total] = m->again[(m->againHead + j + 1) % m->total];
			m->againCount--;
			break;
		}
		k->coming--;
	}
	m->state[piece] = ARRIVED;
	if (++k->arrived == k->need && --m->blocksLeft == 0)
		unlink_message(d, m);
}

// ---- Datagrams being sent ----

static packet* packet_at(dg* d, uint64_t number)
{
	return &d->packets[number % d->packetRoom];
}

static packet* new_packet(dg* d, uint64_t now)
{
	if (d->nextPacket - d->firstPacket == d->packetRoom)
	{
		const size_t room = d->packetRoom ? d->packetRoom * 2 : 1024;
		packet* p = calloc(room, sizeof(packet));
		for (uint64_t i = d->firstPacket; i < d->nextPacket; i++)
			p[i % room] = d->packets[i % d->packetRoom];
		free(d->packets);
		d->packets = p;
		d->packetRoom = room;
	}
	packet* p = packet_at(d, d->nextPacket++);
	memset(p, 0, sizeof(*p));
	p->sentNs = d->packetNs = now;
	return p;
}

static uint64_t first_flying(dg* d)
{
	while (d->firstFlying < d->nextPacket && packet_at(d, d->firstFlying)->state != 1)
		d->firstFlying++;
	return d->firstFlying;
}

static void send_packet(dg* d, packet* p, uint8_t* plain, size_t n, size_t padTo, const void* address, size_t addressSize)
{
	if (padTo > HEADER + DG_TAG_SIZE + n)
	{
		memset(plain + n, 0, padTo - HEADER - DG_TAG_SIZE - n);
		n = padTo - HEADER - DG_TAG_SIZE;
	}
	uint8_t out[DG_MAX_DATAGRAM], nonce[DG_NONCE_SIZE] = { 0 };
	const uint64_t number = d->nextPacket - 1;
	out[0] = KIND;
	w32(out + 1, d->connection);
	w64(out + 5, number);
	w64(nonce + 4, number);
	if (!d->cb.seal(d->cb.context, nonce, out, HEADER, plain, n, out + HEADER))
		return;
	p->bytes = (uint16_t)(HEADER + n + DG_TAG_SIZE);
	d->stats.datagrams++;
	d->cb.output(d->cb.context, address, addressSize, out, p->bytes);
}

static size_t put_ack(dg* d, uint8_t* p, uint64_t now)
{
	const range* r = d->ranges;
	p[0] = FRAME_ACK;
	w64(p + 1, r[0].high);
	w32(p + 9, (uint32_t)(d->largestNs / 1000));
	w32(p + 13, (uint32_t)((now - d->largestNs) / 1000));
	uint8_t* count = p + 17;
	*count = 0;
	size_t n = 18;
	for (int i = 0; i < d->rangeCount; i++)
	{
		const uint64_t length = r[i].high - r[i].low, gap = i ? r[i - 1].low - r[i].high : 0;
		if (gap > 65535)
			break;
		w16(p + n, (uint32_t)gap);
		w16(p + n + 2, (uint32_t)(length < 65535 ? length : 65535));
		n += 4;
		(*count)++;
		if (length >= 65535)
			break;
	}
	d->unacknowledged = 0;
	d->ackAt = NEVER;
	return n;
}

static size_t put_piece(dg* d, packet* p, message* m, int piece, uint8_t* out)
{
	const bool parity = piece >= m->count;
	size_t n = m->size;
	if (piece == m->count - 1)
		n = m->n - (size_t)piece * m->size;
	out[0] = FRAME_DATA;
	w32(out + 1, m->stream);
	w32(out + 5, m->number);
	w32(out + 9, m->barrier);
	w32(out + 13, m->n);
	w16(out + 17, m->size);
	w16(out + 19, (uint32_t)piece);
	w16(out + 21, (uint32_t)n);
	const int b = block_of(m, piece);
	if (!parity)
		memcpy(out + DATA_HEADER, m->data + (size_t)piece * m->size, n);
	else if (m->count == 1)
		memcpy(out + DATA_HEADER, m->data, n);
	else
	{
		const uint8_t* data[FEC_MAX_DATA];
		size_t lengths[FEC_MAX_DATA];
		int count = 0;
		for (int i = b; i < m->count; i += m->blocks)
		{
			data[count] = m->data + (size_t)i * m->size;
			lengths[count++] = i == m->count - 1 ? m->n - (size_t)i * m->size : m->size;
		}
		fec_parity(data, lengths, count, m->size, (piece - m->count) / m->blocks, out + DATA_HEADER);
	}
	if (m->state[piece] == AGAIN)
		d->stats.resent++;
	m->state[piece] = FLYING;
	m->block[b].coming--;
	m->block[b].flying++;
	m->references++;
	p->refs[p->count].m = m;
	p->refs[p->count++].piece = (uint16_t)piece;
	return DATA_HEADER + n;
}

// The next piece to send, or false. What was lost goes first, then short
// messages, then the others in order.
static bool next_piece(dg* d, uint64_t now, message** found, int* piece, bool* again)
{
	message *shortOne = NULL, *longOne = NULL, *second = NULL;
	for (message* m = d->head; m; m = m->next)
	{
		if (m->againCount)
		{
			*found = m;
			*piece = m->again[m->againHead];
			*again = true;
			return true;
		}
		if (m->cursor == m->total)
			continue;
		if (m->count > 1)
			longOne = longOne ? longOne : m;
		else if (!m->cursor)
			shortOne = shortOne ? shortOne : m;
		else if (!second && now >= m->secondAt)
			second = m;
	}
	message* m = shortOne ? shortOne : second ? second : longOne;
	if (!m)
		return false;
	*found = m;
	*piece = m->cursor;
	*again = false;
	return true;
}

static void take_piece(message* m, bool again, uint64_t now)
{
	if (again)
	{
		m->againHead = (m->againHead + 1) % m->total;
		m->againCount--;
		return;
	}
	m->cursor++;
	if (m->count == 1)
		m->secondAt = now + 3 * MS;
}

static bool can_send_acks(const dg* d)
{
	return d->confirmed && d->rangeCount && d->ackAt != NEVER;
}

// One datagram with an acknowledgement if one is due and what there is to
// send. Returns false if there was nothing.
static bool build(dg* d, uint64_t now, bool acksOnly, bool ping)
{
	uint8_t plain[DG_MAX_DATAGRAM];
	const size_t room = d->datagramSize - HEADER - DG_TAG_SIZE;
	size_t n = 0;
	packet draft = { 0 };
	const bool ack = can_send_acks(d) && (d->ackAt <= now || acksOnly || (d->head && d->unacknowledged));
	if (ack)
		n = put_ack(d, plain, now);
	while (!acksOnly && draft.count < PACKET_REFS)
	{
		message* m;
		int piece;
		bool again;
		if (!next_piece(d, now, &m, &piece, &again))
			break;
		// The two copies of a message, or a piece twice, in one datagram are no use.
		bool twice = false;
		for (int i = 0; i < draft.count; i++)
			twice |= draft.refs[i].m == m && m->count == 1;
		if (twice || n + DATA_HEADER + m->size > room)
			break;
		take_piece(m, again, now);
		n += put_piece(d, &draft, m, piece, plain + n);
	}
	if (ping && !draft.count)
		plain[n++] = FRAME_PING;
	if (!n)
		return false;
	packet* p = new_packet(d, now);
	draft.sentNs = now;
	*p = draft;
	send_packet(d, p, plain, n, 0, d->address, d->addressSize);
	if (draft.count || ping)
	{
		p->state = 1;
		p->burst = d->burst;
		d->flyingBytes += p->bytes;
		d->flyingCount++;
	}
	return true;
}

static void hello(dg* d, uint8_t frame, uint64_t a, uint64_t b, uint32_t size, const void* address, size_t addressSize, uint64_t now)
{
	uint8_t plain[DG_MAX_DATAGRAM];
	plain[0] = frame;
	w64(plain + 1, a);
	w64(plain + 9, b);
	packet* p = new_packet(d, now);
	send_packet(d, p, plain, 17, size, address, addressSize);
}

// ---- What the network can carry ----

static uint64_t timeout_ns(const dg* d)
{
	const double base = d->srtt > 0 ? d->srtt + 4 * d->rttvar + 2.0 * MS : 100.0 * MS;
	const double t = base * pow(1.5, fmin(d->timeouts, 8));
	return (uint64_t)fmax(base, fmin(t, 25.0 * MS));
}

// What arrived between two acknowledgements of one burst, against what was
// sent: the network's rate, if it was sent faster than that.
static void judge(dg* d, bool whole)
{
	const double tooLong = 5000; // µs waiting in the network's queues
	const double received = (double)(d->window.lastReceiverUs - d->window.receiverUs);
	const double sent = (double)(d->window.lastSentNs - d->window.sentNs) / 1000;
	const int64_t base = d->base[0] < d->base[1] ? d->base[0] : d->base[1];
	const double queue = (double)(d->window.delay - base);
	if (received < 300 || sent <= 0)
		return;
	const double in = (double)d->window.bytes / received * 1e6, out = (double)d->window.bytes / sent * 1e6 * (d->window.count + d->window.lost) / d->window.count;
	d->queueUs = queue;
	d->judgedNs = d->packetNs;
	if (in > d->fastest)
		d->fastest = in;
	// Once can be this Mac or the other one being busy.
	d->queuedFor = queue > tooLong ? d->queuedFor + 1 : 0;
	if (d->queuedFor == 1)
		return;
	if (d->queuedFor)
	{
		d->rate = fmin(d->rate, fmax(in < 0.8 * out ? in * 0.95 : d->rate * 0.92, d->rate * 0.6));
		d->fastest = fmin(d->fastest, fmax(in, d->rate));
		d->starting = false;
		return;
	}

	// A queue too short to show in the delay only shows as loss, and so does a
	// bad radio. Slowing down tells them apart: only the first gets better.
	if (d->slowedFor <= 0 || d->window.sentNs >= d->slowedNs)
	{
		d->tried += d->window.count + d->window.lost;
		d->triedLost += d->window.lost;
	}
	if (d->tried >= 100)
	{
		const double loss = (double)d->triedLost / d->tried;
		if (d->slowedFor > 0)
		{
			if (loss > 0.6 * d->slowedFor)
				d->usualLoss = fmin(fmax(d->usualLoss, loss), 0.12);
			d->slowedFor = 0;
		}
		else if (loss > 0.02 + 1.5 * d->usualLoss)
		{
			d->slowedFor = loss;
			d->slowedNs = d->packetNs;
			d->rate = fmin(d->rate, fmax(in * 0.95, d->rate * 0.6));
			d->fastest = fmin(d->fastest, fmax(in, d->rate));
			d->starting = false;
		}
		d->tried = d->triedLost = 0;
	}
	if (d->slowedFor > 0)
		return;
	if (out > 0.6 * d->rate || !whole)
		d->rate *= d->starting ? 1.5 : 1.08;
	d->rate = fmin(d->rate, d->fastest * (d->starting ? 2 : 1.25));
}

static void rate_window(dg* d, const packet* p, uint64_t receiverUs, int64_t delay)
{
	const bool same = d->window.on && d->window.burst == p->burst;
	if (same)
	{
		if (delay < d->window.delay || !d->window.lastSentNs)
			d->window.delay = delay;
		d->window.lastSentNs = p->sentNs;
		d->window.lastReceiverUs = receiverUs;
		if (receiverUs - d->window.receiverUs < 3000 || d->window.count < 12)
			return;
		judge(d, true);
	}
	else if (d->window.on && d->window.lastSentNs && d->window.count + d->window.lost >= 16)
		judge(d, false);
	d->rate = fmin(fmax(d->rate, 0.5e6), 125e6);
	d->window.on = true;
	d->window.burst = p->burst;
	d->window.sentNs = p->sentNs;
	d->window.receiverUs = receiverUs;
	d->window.lastSentNs = 0;
	d->window.bytes = 0;
	d->window.count = d->window.lost = 0;
	d->window.delay = delay;
}

static void count_loss(dg* d, bool lost)
{
	d->resolved++;
	d->resolvedLost += lost;
	// A gap in the radio is not what parity is for.
	d->lostRun = lost ? d->lostRun + 1 : 0;
	if (d->lostRun == 12)
		d->resolvedLost -= 12;
	else if (d->lostRun > 12)
		d->resolvedLost--;
	if (d->resolved < 50)
		return;
	const double seen = fmax(0, (double)d->resolvedLost / d->resolved);
	d->lossRate += 0.1 * (seen - d->lossRate);
	d->parityLoss = fmax(d->lossRate, d->parityLoss * 0.998);
	d->resolved = d->resolvedLost = 0;
}

// ---- Acknowledgements ----

static void packet_done(dg* d, packet* p, bool arrived)
{
	for (int i = 0; i < p->count; i++)
	{
		message* m = p->refs[i].m;
		if (arrived)
			piece_arrived(d, m, p->refs[i].piece);
		else
			piece_lost(d, m, p->refs[i].piece);
	}
	if (p->state == 1)
	{
		d->flyingBytes -= p->bytes;
		d->flyingCount--;
	}
	p->state = arrived ? 2 : 3;
}

static void forget_packet(packet* p)
{
	for (int i = 0; i < p->count; i++)
		release(p->refs[i].m);
	p->count = 0;
}

static void lose_packet(dg* d, packet* p)
{
	packet_done(d, p, false);
	d->stats.lost++;
}

// Datagrams that later ones have overtaken by enough.
static uint64_t find_lost(dg* d, uint64_t now)
{
	uint64_t next = NEVER;
	if (!d->anyArrived)
		return next;
	const uint64_t late = (uint64_t)fmax(d->srtt * 1.25, d->srtt + 1.0 * MS);
	for (uint64_t i = first_flying(d); i < d->largestArrived; i++)
	{
		packet* p = packet_at(d, i);
		if (p->state != 1)
			continue;
		const uint64_t at = p->sentNs + late;
		if (d->largestArrived - i >= (uint64_t)d->reorder || at <= now)
		{
			lose_packet(d, p);
			d->window.lost++;
			count_loss(d, true);
		}
		else if (at < next)
			next = at;
	}
	return next;
}

static void trim_packets(dg* d, uint64_t now)
{
	while (d->firstPacket < d->nextPacket)
	{
		packet* p = packet_at(d, d->firstPacket);
		if (p->state == 1)
			break;
		// A lost one stays a while: its acknowledgement may only be late.
		if (p->state == 3 && (int64_t)(now - p->sentNs) < (int64_t)(500 * MS))
			break;
		forget_packet(p);
		d->firstPacket++;
		if (d->firstFlying < d->firstPacket)
			d->firstFlying = d->firstPacket;
	}
}

static void got_ack(dg* d, const uint8_t* p, int count, uint64_t now)
{
	const uint64_t largest = r64(p);
	const uint32_t receiver = r32(p + 8);
	const uint64_t waited = (uint64_t)r32(p + 12) * 1000;
	if (largest >= d->nextPacket)
		return;
	p += 17;
	bool progress = false;
	packet* newest = NULL;
	uint64_t high = largest;
	for (int i = 0; i < count; i++, p += 4)
	{
		const uint32_t gap = r16(p), length = r16(p + 2);
		if (high < gap)
			break;
		high -= gap;
		const uint64_t low = high >= length ? high - length : 0;
		if (high < d->firstPacket)
			break;
		for (uint64_t k = high + 1; k-- > (low > d->firstPacket ? low : d->firstPacket);)
		{
			packet* q = packet_at(d, k);
			if (q->state == 3)
			{
				// Not lost, only late: allow for more of that.
				if (d->reorder < 32 && d->largestArrived - k < 256)
					d->reorder++;
				d->stats.lost--;
				packet_done(d, q, true);
				progress = true;
				if (k == largest)
					newest = q;
				continue;
			}
			if (q->state != 1)
				continue;
			progress = true;
			packet_done(d, q, true);
			d->window.bytes += q->bytes;
			d->window.count++;
			count_loss(d, false);
			if (k == largest)
				newest = q;
		}
		high = low;
	}
	if (!d->anyArrived || largest > d->largestArrived)
	{
		d->largestArrived = largest;
		d->anyArrived = true;
	}
	if (newest)
	{
		const uint64_t whole = now - newest->sentNs;
		const double rtt = (double)(whole > waited ? whole - waited : whole);
		if (d->srtt <= 0)
		{
			d->srtt = rtt;
			d->rttvar = rtt / 2;
		}
		else
		{
			d->rttvar += 0.25 * (fabs(d->srtt - rtt) - d->rttvar);
			d->srtt += 0.125 * (rtt - d->srtt);
		}
		if (!d->minRtt || rtt < (double)d->minRtt || now - d->minRttNs > 10000 * MS)
		{
			d->minRtt = (uint64_t)rtt;
			d->minRttNs = now;
		}
		if (!d->haveReceiverTime)
		{
			d->receiverTime = receiver;
			d->haveReceiverTime = true;
		}
		else
			d->receiverTime += (uint64_t)(int64_t)(int32_t)(receiver - (uint32_t)d->receiverTime);
		const int64_t delay = (int64_t)d->receiverTime - (int64_t)(newest->sentNs / 1000);
		if (now - d->baseNs > 1500 * MS)
		{
			d->base[1] = now - d->baseNs > 3000 * MS ? delay : d->base[0];
			d->base[0] = delay;
			d->baseNs = now;
			d->fastest *= 0.9;
			d->usualLoss *= 0.95;
		}
		else if (delay < d->base[0])
			d->base[0] = delay;
		rate_window(d, newest, d->receiverTime, delay);
		// Bursts too short to tell anything must not keep it slow for good.
		if (d->rate < 12.5e6 && (int64_t)(now - d->judgedNs) > (int64_t)(200 * MS))
		{
			d->rate *= 1.1;
			d->fastest = fmax(d->fastest, d->rate);
			d->judgedNs = now;
		}
	}
	if (progress)
	{
		d->lastProgressNs = now;
		d->timeouts = 0;
		d->probes = 0;
		if (d->down)
			became_usable(d, now);
	}
	find_lost(d, now);
	trim_packets(d, now);
}

// ---- Messages coming in ----

static void free_incoming(dg* d, incoming* m)
{
	d->waitingBytes -= m->cost;
	d->waitingCount--;
	for (int b = 0; m->block && b < m->blocks; b++)
	{
		while (m->block[b].parity)
		{
			parity_piece* next = m->block[b].parity->next;
			free(m->block[b].parity);
			m->block[b].parity = next;
		}
	}
	free(m->block);
	free(m->have);
	free(m->data);
	free(m);
}

static void deliver(dg* d)
{
	bool again = true;
	while (again)
	{
		again = false;
		const uint32_t control = find_stream(&d->in, DG_CONTROL)->next;
		for (incoming** at = &d->waiting; *at;)
		{
			incoming* m = *at;
			stream* s = find_stream(&d->in, m->stream);
			if (!m->complete || m->number != s->next || (m->stream != DG_CONTROL && (int32_t)(m->barrier - control) > 0))
			{
				at = &m->next;
				continue;
			}
			s->next++;
			*at = m->next;
			uint8_t* data = m->data;
			m->data = NULL;
			d->cb.deliver(d->cb.context, m->stream, m->barrier, data, m->n);
			free_incoming(d, m);
			again = true;
			if (s->id == DG_CONTROL)
				break;
		}
	}
}

static incoming* find_incoming(dg* d, uint32_t id, uint32_t number, bool* old)
{
	const int32_t ahead = (int32_t)(number - find_stream(&d->in, id)->next);
	*old = ahead < 0 || ahead > MAX_AHEAD;
	for (incoming* m = d->waiting; m; m = m->next)
	{
		if (m->stream == id && m->number == number)
			return m;
	}
	return NULL;
}

static bool whole_block(dg* d, incoming* m, int b)
{
	const int need = m->block[b].need;
	if (m->block[b].have < need)
	{
		uint8_t* data[FEC_MAX_DATA];
		size_t lengths[FEC_MAX_DATA];
		bool have[FEC_MAX_DATA];
		const uint8_t* parity[FEC_MAX_PARITY];
		int rows[FEC_MAX_PARITY], count = 0, n = 0;
		for (int i = b; i < m->count; i += m->blocks, n++)
		{
			data[n] = m->data + (size_t)i * m->size;
			lengths[n] = i == m->count - 1 ? m->n - (size_t)i * m->size : m->size;
			have[n] = m->have[i];
		}
		for (parity_piece* p = m->block[b].parity; p && count < FEC_MAX_PARITY; p = p->next)
		{
			parity[count] = p->data;
			rows[count++] = p->row;
		}
		if (!fec_recover(data, lengths, have, n, m->size, parity, rows, count))
			return false;
		d->stats.recovered += (uint64_t)(need - m->block[b].have);
	}
	return true;
}

// Returns false if there is no room for it, so that it is not acknowledged.
static bool got_piece(dg* d, const uint8_t* p, const uint8_t* data, size_t n)
{
	const uint32_t id = r32(p), number = r32(p + 4), barrier = r32(p + 8), whole = r32(p + 12);
	const uint16_t size = r16(p + 16), piece = r16(p + 18);
	if (!whole || whole > MAX_MESSAGE || !size)
		return true;
	bool old;
	incoming* m = find_incoming(d, id, number, &old);
	if (old || (m && m->complete))
		return true;
	if (!m)
	{
		const size_t count = (whole + (size_t)size - 1) / size;
		if (count > 65535 || d->waitingBytes + count * size > MAX_WAITING || d->waitingCount >= MAX_MESSAGES)
			return false;
		m = calloc(1, sizeof(incoming));
		m->stream = id;
		m->number = number;
		m->barrier = barrier;
		m->n = whole;
		m->size = size;
		m->count = (int)count;
		m->blocks = (m->count + FEC_MAX_DATA - 1) / FEC_MAX_DATA;
		m->data = malloc(count * size);
		m->have = calloc(count, sizeof(bool));
		m->block = calloc((size_t)m->blocks, sizeof(*m->block));
		m->left = m->blocks;
		for (int b = 0; b < m->blocks; b++)
			m->block[b].need = (uint16_t)((m->count - b + m->blocks - 1) / m->blocks);
		m->cost = count * size;
		d->waitingBytes += m->cost;
		d->waitingCount++;
		m->next = d->waiting;
		d->waiting = m;
	}
	if (m->n != whole || m->size != size)
		return true;
	const bool parity = piece >= m->count;
	const size_t expected = piece == m->count - 1 ? m->n - (size_t)piece * size : size;
	if (n != expected)
		return true;
	const int b = (parity ? piece - m->count : piece) % m->blocks;
	if (m->block[b].have + m->block[b].parityCount >= m->block[b].need)
		return true; // whole already
	if (!parity)
	{
		if (m->have[piece])
			return true;
		m->have[piece] = true;
		m->block[b].have++;
		memcpy(m->data + (size_t)piece * size, data, n);
	}
	else
	{
		const int row = (piece - m->count) / m->blocks;
		if (row >= FEC_MAX_PARITY)
			return true;
		for (parity_piece* q = m->block[b].parity; q; q = q->next)
		{
			if (q->row == row)
				return true;
		}
		parity_piece* q = malloc(sizeof(parity_piece) + size);
		q->row = row;
		memcpy(q->data, data, n);
		q->next = m->block[b].parity;
		m->block[b].parity = q;
		m->block[b].parityCount++;
		if (m->count == 1)
		{
			memcpy(m->data, data, n);
			m->block[b].have = 1;
			m->block[b].parityCount = 0;
		}
	}
	if (m->block[b].have + m->block[b].parityCount < m->block[b].need)
		return true;
	if (!whole_block(d, m, b))
		return true;
	if (--m->left == 0)
	{
		m->complete = true;
		d->ackAt = 0;
		deliver(d);
	}
	return true;
}

void dg_receive_tcp(dg* d, uint32_t id, uint32_t number, uint32_t barrier, const uint8_t* data, size_t n)
{
	bool old;
	incoming* m = find_incoming(d, id, number, &old);
	if (!n || old || (m && m->complete) || d->waitingBytes + n > MAX_WAITING || d->waitingCount >= 4 * MAX_MESSAGES)
		return;
	if (m)
	{
		incoming** at = &d->waiting;
		while (*at != m)
			at = &(*at)->next;
		*at = m->next;
		free_incoming(d, m);
	}
	m = calloc(1, sizeof(incoming));
	m->stream = id;
	m->number = number;
	m->barrier = barrier;
	m->n = (uint32_t)n;
	m->data = malloc(n);
	memcpy(m->data, data, n);
	m->complete = true;
	m->cost = n;
	d->waitingBytes += n;
	d->waitingCount++;
	m->next = d->waiting;
	d->waiting = m;
	deliver(d);
}

// ---- Datagrams coming in ----

uint32_t dg_connection(const uint8_t* p, size_t n)
{
	return n >= HEADER + DG_TAG_SIZE && p[0] == KIND ? r32(p + 1) : 0;
}

static bool seen(const dg* d, uint64_t number)
{
	if (number < d->floor)
		return true;
	for (int i = 0; i < d->rangeCount; i++)
	{
		if (number > d->ranges[i].high)
			return false;
		if (number >= d->ranges[i].low)
			return true;
	}
	return false;
}

static void note(dg* d, uint64_t number)
{
	range* r = d->ranges;
	int i = 0;
	while (i < d->rangeCount && number < r[i].low)
		i++;
	// Between r[i - 1] and r[i]
	const bool above = i > 0 && r[i - 1].low == number + 1, below = i < d->rangeCount && r[i].high + 1 == number;
	if (above && below)
	{
		r[i - 1].low = r[i].low;
		memmove(r + i, r + i + 1, (size_t)(d->rangeCount - i - 1) * sizeof(range));
		d->rangeCount--;
	}
	else if (above)
		r[i - 1].low = number;
	else if (below)
		r[i].high = number;
	else
	{
		if (d->rangeCount == MAX_RANGES)
		{
			d->floor = r[MAX_RANGES - 1].high + 1;
			d->rangeCount--;
			if (i == MAX_RANGES)
				return;
		}
		memmove(r + i + 1, r + i, (size_t)(d->rangeCount - i) * sizeof(range));
		r[i] = (range){ number, number };
		d->rangeCount++;
	}
}

static bool same_address(const void* a, size_t an, const void* b, size_t bn)
{
	return an == bn && !memcmp(a, b, an);
}

bool dg_receive(dg* d, const void* address, size_t addressSize, const uint8_t* in, size_t n, uint64_t now)
{
	if (dg_connection(in, n) != d->connection || n > DG_MAX_DATAGRAM || addressSize > DG_MAX_ADDRESS)
		return false;
	const uint64_t number = r64(in + 5);
	uint8_t plain[DG_MAX_DATAGRAM], nonce[DG_NONCE_SIZE] = { 0 };
	w64(nonce + 4, number);
	if (seen(d, number) || !d->cb.open(d->cb.context, nonce, in, HEADER, in + HEADER, n - HEADER, plain))
		return false;
	const size_t length = n - HEADER - DG_TAG_SIZE;
	bool wantsAck = false, stored = true;
	const uint64_t ackWas = d->ackAt;
	for (size_t i = 0; i < length;)
	{
		const uint8_t* p = plain + i;
		const size_t left = length - i;
		size_t used = left;
		switch (p[0])
		{
			case FRAME_PING:
				used = 1;
				wantsAck = true;
				break;
			case FRAME_ACK:
				if (left < 18 || left < 18 + 4u * p[17])
					break;
				used = 18 + 4u * p[17];
				d->heard = true;
				got_ack(d, p + 1, p[17], now);
				break;
			case FRAME_DATA:
			{
				if (left < DATA_HEADER || left - DATA_HEADER < r16(p + 21))
					break;
				const size_t size = r16(p + 21);
				used = DATA_HEADER + size;
				wantsAck = true;
				stored = got_piece(d, p + 1, p + DATA_HEADER, size) && stored;
				break;
			}
			case FRAME_HELLO:
				// Answered to where it came from, with no more than came; nothing
				// else goes there until that answer's challenge comes back.
				if (!d->viewer && left >= 17)
				{
					if (!d->challenge || !same_address(address, addressSize, d->challenged, d->challengedSize))
					{
						d->challenge = random64();
						memcpy(d->challenged, address, addressSize);
						d->challengedSize = addressSize;
					}
					hello(d, FRAME_REPLY, r64(p + 1), d->challenge, (uint32_t)n, address, addressSize, now);
				}
				break;
			case FRAME_REPLY:
				if (d->viewer && left >= 17 && r64(p + 1) == d->token && n >= DG_MIN_DATAGRAM)
				{
					if (n > d->replySize)
						d->replySize = (uint32_t)n;
					d->datagramSize = d->replySize;
					d->challenge = r64(p + 9);
					hello(d, FRAME_CONFIRM, d->challenge, d->replySize, 0, d->address, d->addressSize, now);
					if (!d->confirmed || d->down)
						became_usable(d, now);
					d->helloAt = now + 30 * MS;
				}
				break;
			case FRAME_CONFIRM:
				if (!d->viewer && left >= 17 && d->challenge && r64(p + 1) == d->challenge &&
				    same_address(address, addressSize, d->challenged, d->challengedSize))
				{
					const uint64_t size = r64(p + 9);
					memcpy(d->address, address, addressSize);
					d->addressSize = addressSize;
					if (size >= DG_MIN_DATAGRAM && size <= DG_MAX_DATAGRAM && size > d->datagramSize)
						d->datagramSize = (uint32_t)size;
					if (!d->confirmed || d->down)
						became_usable(d, now);
					wantsAck = true;
					d->ackAt = 0;
				}
				break;
			default: // padding, or from a later version
				break;
		}
		i += used;
	}
	if (!stored)
	{
		d->ackAt = ackWas;
		return true;
	}
	const bool gap = d->rangeCount && number > d->ranges[0].high + 1;
	const bool newest = !d->rangeCount || number > d->ranges[0].high;
	note(d, number);
	if (newest)
		d->largestNs = now;
	if (wantsAck)
	{
		d->unacknowledged++;
		if (gap || d->unacknowledged >= 16 || now - d->lastReceivedNs > 2 * MS)
			d->ackAt = 0;
		else if (d->ackAt == NEVER)
			d->ackAt = now + 1 * MS;
	}
	d->lastReceivedNs = now;
	return true;
}

// ---- Time ----

static void give_up(dg* d, uint64_t now)
{
	d->down = true;
	d->heard = false;
	// Perhaps only the large ones don't get through any more.
	d->datagramSize = DG_MIN_DATAGRAM;
	d->replySize = 0;
	while (d->head)
	{
		message* m = d->head;
		by_tcp(d, m->stream, m->number, m->barrier, m->data, m->n, false, now);
		unlink_message(d, m);
	}
}

static uint64_t sooner(uint64_t a, uint64_t b)
{
	return a < b ? a : b;
}

uint64_t dg_poll(dg* d, uint64_t now)
{
	if (d->wakeAt && now >= d->wakeAt)
	{
		const double late = fmin((double)(now - d->wakeAt), 4.0 * MS);
		d->lateNs = fmax(late, d->lateNs + 0.05 * (late - d->lateNs));
	}
	d->wakeAt = 0;
	uint64_t next = NEVER;
	if (d->viewer)
	{
		if (d->confirmed && !d->down && !d->heard && now >= d->helloAt)
		{
			hello(d, FRAME_CONFIRM, d->challenge, d->replySize, 0, d->address, d->addressSize, now);
			d->helloAt = now + 30 * MS;
		}
		else if ((!d->confirmed || d->down) && now >= d->helloAt)
		{
			hello(d, FRAME_HELLO, d->token, 0, DG_MIN_DATAGRAM, d->address, d->addressSize, now);
			hello(d, FRAME_HELLO, d->token, 0, DG_MAX_DATAGRAM, d->address, d->addressSize, now);
			d->hellos++;
			d->helloAt = now + (d->hellos < 5 ? 50 * MS * (uint64_t)d->hellos : d->hellos < 10 ? 1000 * MS : 5000 * MS);
		}
		if (!d->confirmed || d->down || !d->heard)
			next = sooner(next, d->helloAt);
	}
	if (!d->confirmed)
		return next;

	const uint64_t overtaken = find_lost(d, now);
	trim_packets(d, now);
	if (d->flyingCount)
	{
		uint64_t i = first_flying(d);
		const uint64_t timeout = timeout_ns(d);
		uint64_t due = packet_at(d, i)->sentNs + timeout;
		if (due <= now)
		{
			// The first time, a few: if the other side was only busy, its answer
			// spares the rest, and if they are gone, it says so.
			for (int most = d->timeouts ? INT_MAX : 10; i < d->nextPacket && most > 0; i++)
			{
				packet* p = packet_at(d, i);
				if (p->state != 1)
					continue;
				if (p->sentNs + timeout > now)
					break;
				lose_packet(d, p);
				most--;
			}
			d->timeouts++;
			d->probes = 2;
			d->window.on = false;
			due = d->flyingCount ? packet_at(d, first_flying(d))->sentNs + timeout_ns(d) : NEVER;
		}
		next = sooner(next, due);
	}
	else if (!d->down && !d->head)
		d->lastProgressNs = now;
	else if (!d->down && d->timeouts >= 2 && d->probes <= 0)
		d->probes = 2; // the last ones were overtaken, not timed out
	if (!d->down && (d->head || d->flyingCount))
	{
		if (now - d->lastProgressNs > 500 * MS && d->timeouts >= 2)
		{
			give_up(d, now);
			d->probeAt = now;
			d->helloAt = now;
			d->hellos = 0;
			next = now;
		}
		else if (d->timeouts >= 2)
			next = sooner(next, d->lastProgressNs + 501 * MS);
	}
	next = sooner(next, overtaken);

	if (d->down)
	{
		if (now >= d->probeAt)
		{
			build(d, now, false, true);
			const uint64_t since = now - d->lastProgressNs;
			d->probeAt = now + (since < 3000 * MS ? 50 * MS : since < 20000 * MS ? 250 * MS : 2000 * MS);
		}
		else if (can_send_acks(d) && d->ackAt <= now)
			build(d, now, true, false);
		return sooner(sooner(next, d->probeAt), can_send_acks(d) ? d->ackAt : NEVER);
	}

	// While nothing is being acknowledged, only a datagram or two at a time.
	const bool stuck = d->timeouts >= 2;
	const double window = d->rate * ((double)d->minRtt / 1e9 + 0.012) + 20.0 * d->datagramSize;
	// The less punctual this Mac's timers, the more goes at once.
	const uint64_t slack = (uint64_t)fmin(1.0 * MS, 1e9 * 10.0 * d->datagramSize / d->rate) + (uint64_t)d->lateNs;
	bool any = true;
	while (any)
	{
		message* m;
		int piece;
		bool again;
		if (!next_piece(d, now, &m, &piece, &again))
		{
			d->idle = true;
			break;
		}
		const bool small = m->count == 1;
		if (stuck && d->probes <= 0)
			break;
		if (!small && !stuck && d->flyingBytes >= window)
			break;
		if (!small && d->paceNs > now + slack)
		{
			d->wakeAt = d->paceNs - slack / 2;
			next = sooner(next, d->wakeAt);
			break;
		}
		if (d->idle)
		{
			d->burst++;
			d->idle = false;
			if (d->paceNs < now)
				d->paceNs = now;
		}
		// A thread that woke late makes up for it.
		else if (d->paceNs + 5 * MS < now)
			d->paceNs = now - 5 * MS;
		any = build(d, now, false, false);
		if (any)
		{
			d->probes--;
			const uint64_t cost = (uint64_t)(1e9 * packet_at(d, d->nextPacket - 1)->bytes / d->rate);
			d->paceNs += cost;
		}
	}
	if (stuck && d->probes > 0 && !d->flyingCount)
	{
		build(d, now, false, true);
		d->probes = 0;
	}
	if (can_send_acks(d))
	{
		if (d->ackAt <= now)
			build(d, now, true, false);
		else
			next = sooner(next, d->ackAt);
	}
	for (message* m = d->head; m; m = m->next)
	{
		if (m->count == 1 && m->cursor == 1 && m->total > 1)
			next = sooner(next, m->secondAt > now ? m->secondAt : now + MS / 2);
	}
	if (d->flyingCount)
		next = sooner(next, packet_at(d, first_flying(d))->sentNs + timeout_ns(d));
	return next;
}

// ---- The rest ----

dg* dg_new(bool viewer, uint32_t connection, const void* address, size_t addressSize, const dg_callbacks* callbacks, uint64_t now)
{
	dg* d = calloc(1, sizeof(dg));
	if (!d || addressSize > DG_MAX_ADDRESS)
	{
		free(d);
		return NULL;
	}
	d->viewer = viewer;
	d->connection = connection;
	d->cb = *callbacks;
	if (addressSize)
		memcpy(d->address, address, addressSize);
	d->addressSize = addressSize;
	d->datagramSize = DG_MIN_DATAGRAM;
	d->token = random64();
	d->helloAt = now;
	d->reorder = 3;
	d->rate = 12.5e6;
	d->fastest = 12.5e6;
	d->starting = true;
	d->idle = true;
	d->ackAt = NEVER;
	d->lastProgressNs = now;
	return d;
}

void dg_free(dg* d)
{
	if (!d)
		return;
	for (uint64_t i = d->firstPacket; i < d->nextPacket; i++)
		forget_packet(packet_at(d, i));
	while (d->head)
		unlink_message(d, d->head);
	trim_kept(d, d->keptLast ? d->keptLast->ns : 0, 0);
	while (d->waiting)
	{
		incoming* next = d->waiting->next;
		free_incoming(d, d->waiting);
		d->waiting = next;
	}
	free(d->packets);
	free(d->in.v);
	free(d->out.v);
	free(d);
}

void dg_get_stats(dg* d, dg_stats* s)
{
	*s = d->stats;
	s->usable = d->confirmed && !d->down;
	s->rttMs = d->srtt / 1e6;
	s->lossRate = d->lossRate;
	s->rateMbps = d->rate * 8 / 1e6;
	s->queueMs = d->queueUs / 1000;
	s->datagramSize = d->datagramSize;
}
