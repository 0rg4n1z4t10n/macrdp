// macrdp: logging.
#pragma once

#include <stdio.h>
#include <time.h>

extern int mrdp_log_level; // 0 error, 1 info, 2 debug

#define MRDP_LOG_(lvl, tag, fmt, ...)                                                      \
	do                                                                                     \
	{                                                                                      \
		if (mrdp_log_level >= (lvl))                                                       \
		{                                                                                  \
			struct timespec ts_;                                                           \
			clock_gettime(CLOCK_REALTIME, &ts_);                                           \
			struct tm tm_;                                                                 \
			localtime_r(&ts_.tv_sec, &tm_);                                                \
			fprintf(stderr, "%02d:%02d:%02d.%03ld [%s] " fmt "\n", tm_.tm_hour, tm_.tm_min, \
			        tm_.tm_sec, ts_.tv_nsec / 1000000, tag, ##__VA_ARGS__);                \
		}                                                                                  \
	} while (0)

#define MRDP_ERR(fmt, ...) MRDP_LOG_(0, "error", fmt, ##__VA_ARGS__)
#define MRDP_INFO(fmt, ...) MRDP_LOG_(1, "info", fmt, ##__VA_ARGS__)
#define MRDP_DBG(fmt, ...) MRDP_LOG_(2, "debug", fmt, ##__VA_ARGS__)
