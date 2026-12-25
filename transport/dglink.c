// macrdp: messages over UDP: sockets, threads and a clock. See dglink.h.

#include "dglink.h"

#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <mach/mach_time.h>
#include <pthread/qos.h>
#endif

typedef struct arrived
{
	struct arrived* next;
	uint32_t stream, barrier;
	uint8_t* data;
	size_t n;
} arrived;

struct dglink
{
	dglink* next;
	dgport* port;
	uint32_t connection;
	dglink_callbacks cb;
	pthread_mutex_t lock;
	pthread_cond_t cond;
	pthread_t timer;
	dg* d;
	uint64_t at; // when the timer thread is to look again
	bool stop;
	arrived *first, *last;
	bool delivering;
	bool touched; // the port's thread: something has come since it last polled
};

struct dgport
{
	int fd;
	int wake[2];
	pthread_t thread;
	pthread_mutex_t lock; // links, and none goes while one of its datagrams is being read
	dglink* links;
	bool stop;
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

// When a datagram arrived, which is before now if this thread was busy or late.
static uint64_t arrival(struct msghdr* m)
{
	const uint64_t now = now_ns();
	for (struct cmsghdr* c = CMSG_FIRSTHDR(m); c; c = CMSG_NXTHDR(m, c))
	{
#ifdef __APPLE__
		if (c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_TIMESTAMP_MONOTONIC)
			continue;
		static mach_timebase_info_data_t base;
		if (!base.denom)
			mach_timebase_info(&base);
		uint64_t at;
		memcpy(&at, CMSG_DATA(c), sizeof(at));
		at = at * base.numer / base.denom;
#else
		if (c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_TIMESTAMPNS)
			continue;
		struct timespec t, wall;
		memcpy(&t, CMSG_DATA(c), sizeof(t));
		clock_gettime(CLOCK_REALTIME, &wall);
		const int64_t ago = (int64_t)(wall.tv_sec - t.tv_sec) * 1000000000 + wall.tv_nsec - t.tv_nsec;
		const uint64_t at = now - (uint64_t)(ago > 0 ? ago : 0);
#endif
		return at < now && now - at < 1000000000ull ? at : now;
	}
	return now;
}

static void name_thread(const char* name)
{
#ifdef __APPLE__
	pthread_setname_np(name);
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
#else
	(void)name;
#endif
}

// ---- Links ----

static void link_output(void* context, const void* address, size_t addressSize, const uint8_t* p, size_t n)
{
	dglink* l = context;
	// A full queue in the kernel is a loss like any other.
	while (sendto(l->port->fd, p, n, 0, address, (socklen_t)addressSize) < 0 && errno == EINTR)
	{
	}
}

static void link_deliver(void* context, uint32_t stream, uint32_t barrier, uint8_t* message, size_t n)
{
	dglink* l = context;
	arrived* a = malloc(sizeof(arrived));
	*a = (arrived){ NULL, stream, barrier, message, n };
	if (l->last)
		l->last->next = a;
	else
		l->first = a;
	l->last = a;
}

static bool link_seal(void* context, const uint8_t* nonce, const uint8_t* aad, size_t an, const uint8_t* in, size_t n, uint8_t* out)
{
	dglink* l = context;
	return l->cb.seal(l->cb.context, nonce, aad, an, in, n, out);
}
static bool link_open(void* context, const uint8_t* nonce, const uint8_t* aad, size_t an, const uint8_t* in, size_t n, uint8_t* out)
{
	dglink* l = context;
	return l->cb.open(l->cb.context, nonce, aad, an, in, n, out);
}
static void link_tcp(void* context, uint32_t stream, uint32_t number, uint32_t barrier, const uint8_t* message, size_t n)
{
	dglink* l = context;
	l->cb.tcp(l->cb.context, stream, number, barrier, message, n);
}

// With the lock held.
static void link_poll(dglink* l)
{
	const uint64_t at = dg_poll(l->d, now_ns());
	const bool sooner = at < l->at;
	l->at = at;
	if (sooner)
		pthread_cond_signal(&l->cond);
}

// With the lock held, which it lets go of around each message.
static void hand_over(dglink* l)
{
	if (l->delivering)
		return;
	l->delivering = true;
	while (l->first)
	{
		arrived* a = l->first;
		l->first = a->next;
		if (!l->first)
			l->last = NULL;
		pthread_mutex_unlock(&l->lock);
		l->cb.deliver(l->cb.context, a->stream, a->barrier, a->data, a->n);
		free(a);
		pthread_mutex_lock(&l->lock);
	}
	l->delivering = false;
	if (l->stop)
		pthread_cond_broadcast(&l->cond);
}

static void* timer_thread(void* arg)
{
	dglink* l = arg;
	name_thread("macrdp.udp.timer");
	pthread_mutex_lock(&l->lock);
	while (!l->stop)
	{
		const uint64_t now = now_ns();
		if (l->at <= now)
		{
			l->at = dg_poll(l->d, now);
			// It may want to be called again at once.
			if (l->at <= now)
				l->at = now + 50000;
			continue;
		}
		if (l->at == UINT64_MAX)
		{
			pthread_cond_wait(&l->cond, &l->lock);
			continue;
		}
#ifdef __APPLE__
		const uint64_t wait = l->at - now;
		const struct timespec t = { (time_t)(wait / 1000000000ull), (long)(wait % 1000000000ull) };
		pthread_cond_timedwait_relative_np(&l->cond, &l->lock, &t);
#else
		const struct timespec t = { (time_t)(l->at / 1000000000ull), (long)(l->at % 1000000000ull) };
		pthread_cond_timedwait(&l->cond, &l->lock, &t);
#endif
	}
	pthread_mutex_unlock(&l->lock);
	return NULL;
}

dglink* dglink_new(dgport* port, uint32_t connection, const struct sockaddr* peer, socklen_t peerSize, const dglink_callbacks* callbacks)
{
	dglink* l = calloc(1, sizeof(dglink));
	l->port = port;
	l->connection = connection;
	l->cb = *callbacks;
	const dg_callbacks cb = { l, link_seal, link_open, link_output, link_deliver, link_tcp };
	l->d = dg_new(peer != NULL, connection, peer, peerSize, &cb, now_ns());
	if (!l->d)
	{
		free(l);
		return NULL;
	}
	pthread_mutex_init(&l->lock, NULL);
	pthread_condattr_t attr;
	pthread_condattr_init(&attr);
#ifndef __APPLE__
	pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
#endif
	pthread_cond_init(&l->cond, &attr);
	pthread_condattr_destroy(&attr);
	pthread_mutex_lock(&port->lock);
	l->next = port->links;
	port->links = l;
	pthread_mutex_unlock(&port->lock);
	pthread_create(&l->timer, NULL, timer_thread, l);
	return l;
}

void dglink_free(dglink* l)
{
	if (!l)
		return;
	pthread_mutex_lock(&l->port->lock);
	for (dglink** at = &l->port->links; *at; at = &(*at)->next)
	{
		if (*at == l)
		{
			*at = l->next;
			break;
		}
	}
	pthread_mutex_unlock(&l->port->lock);
	pthread_mutex_lock(&l->lock);
	l->stop = true;
	pthread_cond_broadcast(&l->cond);
	while (l->delivering)
		pthread_cond_wait(&l->cond, &l->lock);
	pthread_mutex_unlock(&l->lock);
	pthread_join(l->timer, NULL);
	while (l->first)
	{
		arrived* a = l->first;
		l->first = a->next;
		free(a->data);
		free(a);
	}
	dg_free(l->d);
	pthread_cond_destroy(&l->cond);
	pthread_mutex_destroy(&l->lock);
	free(l);
}

void dglink_send(dglink* l, uint32_t stream, const void* message, size_t n, bool bulk)
{
	pthread_mutex_lock(&l->lock);
	dg_send(l->d, stream, message, n, bulk, now_ns());
	link_poll(l);
	pthread_mutex_unlock(&l->lock);
}

void dglink_receive_tcp(dglink* l, uint32_t stream, uint32_t number, uint32_t barrier, const void* message, size_t n)
{
	pthread_mutex_lock(&l->lock);
	dg_receive_tcp(l->d, stream, number, barrier, message, n);
	hand_over(l);
	pthread_mutex_unlock(&l->lock);
}

void dglink_stats(dglink* l, dg_stats* stats)
{
	pthread_mutex_lock(&l->lock);
	dg_get_stats(l->d, stats);
	pthread_mutex_unlock(&l->lock);
}

// ---- Ports ----

static void* port_thread(void* arg)
{
	dgport* p = arg;
	name_thread("macrdp.udp");
	uint8_t in[DG_MAX_DATAGRAM + 1];
	for (;;)
	{
		struct pollfd f[2] = { { .fd = p->fd, .events = POLLIN }, { .fd = p->wake[0], .events = POLLIN } };
		if (poll(f, 2, -1) < 0 && errno != EINTR)
			return NULL;
		pthread_mutex_lock(&p->lock);
		if (p->stop)
		{
			pthread_mutex_unlock(&p->lock);
			return NULL;
		}
		// What has come by now, then one answer to it.
		for (int i = 0; i < 64; i++)
		{
			struct sockaddr_storage from;
			uint8_t control[128];
			struct iovec part = { in, sizeof(in) };
			struct msghdr m = { .msg_name = &from, .msg_namelen = sizeof(from), .msg_iov = &part, .msg_iovlen = 1,
				                .msg_control = control, .msg_controllen = sizeof(control) };
			const ssize_t n = recvmsg(p->fd, &m, 0);
			if (n < 0)
				break;
			const uint32_t connection = dg_connection(in, (size_t)n);
			dglink* l = p->links;
			while (l && l->connection != connection)
				l = l->next;
			if (!connection || !l)
				continue;
			pthread_mutex_lock(&l->lock);
			dg_receive(l->d, &from, m.msg_namelen, in, (size_t)n, arrival(&m));
			l->touched = true;
			hand_over(l);
			pthread_mutex_unlock(&l->lock);
		}
		for (dglink* l = p->links; l; l = l->next)
		{
			if (!l->touched)
				continue;
			l->touched = false;
			pthread_mutex_lock(&l->lock);
			link_poll(l);
			pthread_mutex_unlock(&l->lock);
		}
		pthread_mutex_unlock(&p->lock);
	}
}

dgport* dgport_open(const struct sockaddr* address, socklen_t size)
{
	const int fd = socket(address->sa_family, SOCK_DGRAM, 0);
	if (fd < 0)
		return NULL;
	const int zero = 0, one = 1, tos = 0xb8; // DSCP EF: Wi-Fi sends it in the voice and video queues
	if (address->sa_family == AF_INET6)
	{
		setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof(zero));
		setsockopt(fd, IPPROTO_IPV6, IPV6_TCLASS, &tos, sizeof(tos));
	}
	setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, sizeof(tos));
#ifdef __APPLE__
	setsockopt(fd, SOL_SOCKET, SO_TIMESTAMP_MONOTONIC, &one, sizeof(one));
#else
	setsockopt(fd, SOL_SOCKET, SO_TIMESTAMPNS, &one, sizeof(one));
#endif
#ifdef IP_DONTFRAG
	setsockopt(fd, IPPROTO_IP, IP_DONTFRAG, &one, sizeof(one));
#endif
#ifdef IPV6_DONTFRAG
	setsockopt(fd, IPPROTO_IPV6, IPV6_DONTFRAG, &one, sizeof(one));
#endif
#ifdef SO_NOSIGPIPE
	setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif
#ifdef SO_NET_SERVICE_TYPE
	const int service = NET_SERVICE_TYPE_VI;
	setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &service, sizeof(service));
#endif
	for (int buffer = 4 << 20; buffer >= 256 << 10; buffer /= 2)
	{
		if (!setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buffer, sizeof(buffer)))
			break;
	}
	for (int buffer = 2 << 20; buffer >= 128 << 10; buffer /= 2)
	{
		if (!setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buffer, sizeof(buffer)))
			break;
	}
	dgport* p = calloc(1, sizeof(dgport));
	p->fd = fd;
	if (bind(fd, address, size) || pipe(p->wake))
	{
		close(fd);
		free(p);
		return NULL;
	}
	fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
	pthread_mutex_init(&p->lock, NULL);
	pthread_create(&p->thread, NULL, port_thread, p);
	return p;
}

void dgport_close(dgport* p)
{
	if (!p)
		return;
	pthread_mutex_lock(&p->lock);
	p->stop = true;
	pthread_mutex_unlock(&p->lock);
	const char c = 1;
	while (write(p->wake[1], &c, 1) < 0 && errno == EINTR)
	{
	}
	pthread_join(p->thread, NULL);
	close(p->fd);
	close(p->wake[0]);
	close(p->wake[1]);
	pthread_mutex_destroy(&p->lock);
	free(p);
}
