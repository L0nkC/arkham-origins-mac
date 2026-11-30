#pragma once
#include <stdint.h>

void ao_display_configure(unsigned native_width, unsigned native_height);
unsigned ao_display_width(void);
unsigned ao_display_height(void);
void ao_display_client(unsigned width, unsigned height);
unsigned ao_client_width(void);
unsigned ao_client_height(void);
const char *ao_display_adapter_description(void);
void ao_display_set_refresh(int hz);
int ao_display_refresh(void);
void ao_display_set_max_fps(int fps);
int ao_display_max_fps(void);
void ao_display_set_vsync(int enabled);
int ao_display_vsync(void);
