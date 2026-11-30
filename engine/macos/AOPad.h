#pragma once
#include <stdint.h>

typedef struct {
    uint32_t packet;
    uint16_t buttons;
    uint8_t left_trigger, right_trigger;
    int16_t lx, ly, rx, ry;
} AOPadState;

void ao_pad_physical_state(const AOPadState *state, int connected);
int ao_pad_connected(void);
int ao_analog_enabled(void);
void ao_pad_snapshot(AOPadState *state);
void ao_pad_reset(void);
void ao_pad_set_rumble(uint16_t left_motor, uint16_t right_motor);
int ao_pad_consume_rumble(uint16_t *left_motor, uint16_t *right_motor);
