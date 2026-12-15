// macrdp: the settings that trade picture quality against speed. One table
// drives the app's menu, the --set command line option and the line in the
// log that says which settings a session used.
#pragma once

#include <stdbool.h>
#include <stddef.h>

#include "config.h"

typedef struct
{
	int value;
	const char *name;  // on the command line and in the log
	const char *label; // in the menu
} mrdp_choice;

typedef struct
{
	const char *key;   // --set key=name; the app keeps it as Setting.<key>
	const char *title; // in the menu
	const char *help;  // the menu item's tooltip
	size_t offset;     // the int in mrdp_config
	int defaultValue;
	const mrdp_choice *choices;
	int count;
} mrdp_setting;

extern const mrdp_setting mrdp_settings[];
extern const int mrdp_settings_count;

int *mrdp_setting_field(mrdp_config *config, const mrdp_setting *setting);
// The choice a setting has, or NULL when its value is none of them (--fps 45).
const mrdp_choice *mrdp_setting_choice(const mrdp_setting *setting, int value);
bool mrdp_setting_valid(const mrdp_setting *setting, int value);
void mrdp_settings_defaults(mrdp_config *config);
// "key=name" (or key=number); false if unknown.
bool mrdp_settings_parse(mrdp_config *config, const char *assignment);
// "retina=on picture-size=auto ...", for the log.
void mrdp_settings_describe(const mrdp_config *config, char *buf, size_t size);
// Lists the settings and their choices, for --help.
void mrdp_settings_usage(void);
