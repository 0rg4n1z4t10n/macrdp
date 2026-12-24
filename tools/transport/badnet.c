// macrdp: a network of a given quality between a computer and itself. It
// makes a tunnel interface, 10.77.0.1, and sends everything for 10.77.0.2
// back as if that were another computer: a program that connects to
// 10.77.0.2 reaches this one's servers, through whatever nets.h says.
// Needs root.
//
//   badnet CONTROL      CONTROL is a file with a network's name; it is read
//                       again whenever it changes
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <net/if_utun.h>
#include <pthread/qos.h>
#include <sys/kern_control.h>
#include <sys/sys_domain.h>
#else
#include <linux/if.h>
#include <linux/if_tun.h>
#include <netinet/in.h>
#endif

#include "nets.h"

#define MTU 1500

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

static int open_tunnel(void)
{
#ifdef __APPLE__
	const int fd = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL);
	struct ctl_info info = { 0 };
	strcpy(info.ctl_name, UTUN_CONTROL_NAME);
	if (fd < 0 || ioctl(fd, CTLIOCGINFO, &info))
		return -1;
	struct sockaddr_ctl a = { .sc_len = sizeof(a), .sc_family = AF_SYSTEM, .ss_sysaddr = AF_SYS_CONTROL, .sc_id = info.ctl_id };
	if (connect(fd, (struct sockaddr*)&a, sizeof(a)))
		return -1;
	char name[32], command[200];
	socklen_t n = sizeof(name);
	if (getsockopt(fd, SYSPROTO_CONTROL, UTUN_OPT_IFNAME, name, &n))
		return -1;
	snprintf(command, sizeof(command), "/sbin/ifconfig %s 10.77.0.1 10.77.0.2 netmask 255.255.255.255 mtu %d up", name, MTU);
	return system(command) ? -1 : fd;
#else
	const int fd = open("/dev/net/tun", O_RDWR), s = socket(AF_INET, SOCK_DGRAM, 0);
	struct ifreq r = { 0 };
	r.ifr_flags = IFF_TUN | IFF_NO_PI;
	if (fd < 0 || ioctl(fd, TUNSETIFF, &r))
		return -1;
	struct sockaddr_in* a = (struct sockaddr_in*)&r.ifr_addr;
	a->sin_family = AF_INET;
	inet_pton(AF_INET, "10.77.0.1", &a->sin_addr);
	if (ioctl(s, SIOCSIFADDR, &r))
		return -1;
	inet_pton(AF_INET, "10.77.0.2", &a->sin_addr);
	if (ioctl(s, SIOCSIFDSTADDR, &r))
		return -1;
	r.ifr_mtu = MTU;
	if (ioctl(s, SIOCSIFMTU, &r) || ioctl(s, SIOCGIFFLAGS, &r))
		return -1;
	r.ifr_flags |= IFF_UP;
	if (ioctl(s, SIOCSIFFLAGS, &r))
		return -1;
	close(s);
	return fd;
#endif
}

typedef struct held
{
	struct held* next;
	uint64_t at;
	size_t n;
	uint8_t data[];
} held;

typedef struct
{
	held *head, *tail;
	uint64_t freeAt, lastAt;
	unsigned long long count, lost;
} way;

int main(int argc, char** argv)
{
	if (argc < 2)
		return fprintf(stderr, "usage: badnet CONTROL\n"), 2;
	const int fd = open_tunnel();
	if (fd < 0)
		return perror("badnet"), 1;
	fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
#ifdef __APPLE__
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
#endif
	setvbuf(stdout, NULL, _IOLBF, 0);
	const net* n = &g_nets[0];
	way ways[2] = { 0 };
	uint64_t looked = 0;
	unsigned seed = 1;
	for (;;)
	{
		uint64_t now = now_ns();
		if (now - looked > 50000000)
		{
			looked = now;
			FILE* f = fopen(argv[1], "r");
			char name[64] = "";
			if (f)
			{
				if (fscanf(f, "%63s", name) == 1 && net_named(name) && net_named(name) != n)
				{
					printf("badnet: %s: lost %.2f%% of %llu there, %.2f%% of %llu back\n", n->name,
					       100.0 * ways[0].lost / (ways[0].count + 1e-9), ways[0].count,
					       100.0 * ways[1].lost / (ways[1].count + 1e-9), ways[1].count);
					n = net_named(name);
					ways[0].count = ways[0].lost = ways[1].count = ways[1].lost = 0;
				}
				fclose(f);
			}
		}
		for (;;)
		{
			uint8_t buffer[4 + MTU];
#ifdef __APPLE__
			const ssize_t got = read(fd, buffer, sizeof(buffer)) - 4;
#else
			const ssize_t got = read(fd, buffer + 4, sizeof(buffer) - 4);
#endif
			uint8_t* p = buffer + 4;
			if (got < 28)
			{
				if (got < 0)
					break;
				continue;
			}
			if (p[0] >> 4 != 4)
				continue;
			// Swapping the addresses leaves every checksum as it is.
			uint8_t from[4];
			memcpy(from, p + 12, 4);
			memcpy(p + 12, p + 16, 4);
			memcpy(p + 16, from, 4);
			const uint8_t* ports = p + (p[0] & 15) * 4;
			// Servers have the lower port.
			way* w = &ways[(ports[0] << 8 | ports[1]) < (ports[2] << 8 | ports[3]) ? 0 : 1];
			now = now_ns();
			w->count++;
			if (w->freeAt < now)
				w->freeAt = now;
			if ((n->noUDP && p[9] == 17) || net_loses(n, now, rand_r(&seed) / (RAND_MAX + 1.0)) ||
			    (double)(w->freeAt - now) / 1e9 * n->mbps * 1e6 / 8 > n->queueKB * 1000)
			{
				w->lost++;
				continue;
			}
			w->freeAt += (uint64_t)((double)got * 8000 / n->mbps);
			held* h = malloc(sizeof(held) + 4 + (size_t)got);
			h->next = NULL;
			h->n = 4 + (size_t)got;
			memcpy(h->data, buffer, h->n);
			h->at = w->freeAt + (uint64_t)((n->delayMs + net_jitter(n, now)) * 1e6);
			if (h->at < w->lastAt)
				h->at = w->lastAt;
			w->lastAt = h->at;
			if (w->tail)
				w->tail->next = h;
			else
				w->head = h;
			w->tail = h;
		}
		uint64_t next = now_ns() + 50000000;
		for (int i = 0; i < 2; i++)
		{
			way* w = &ways[i];
			while (w->head && w->head->at <= now_ns())
			{
				held* h = w->head;
				w->head = h->next;
				if (!h->next)
					w->tail = NULL;
#ifdef __APPLE__
				(void)!write(fd, h->data, h->n);
#else
				(void)!write(fd, h->data + 4, h->n - 4);
#endif
				free(h);
			}
			if (w->head && w->head->at < next)
				next = w->head->at;
		}
		now = now_ns();
		const uint64_t wait = next > now ? (next - now) / 1000 : 0;
		struct timeval t = { 0, (int)wait };
		fd_set set;
		FD_ZERO(&set);
		FD_SET(fd, &set);
		select(fd + 1, &set, NULL, NULL, &t);
	}
}
