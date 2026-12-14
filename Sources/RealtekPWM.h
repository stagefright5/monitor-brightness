#ifndef REALTEK_PWM_H
#define REALTEK_PWM_H

#include <stdbool.h>
#include <stdint.h>

/// Result of probing an external display for Realtek RTD2xxx hardware PWM backlight control
/// over the scaler's debug I2C slave (7-bit address 0x35, active when OSD DDC/CI is off).
typedef struct {
    bool supported;
    bool inverted;
    bool osdSync;
    uint8_t dutyReg;
    int percent;
} RealtekPWMInfo;

/// Pure mapping helpers between slider percentage (0..100) and the 8-bit PWM0 duty register (0xFF4A).
uint8_t rtd_pwm_percent_to_reg(int percent, bool inverted);
int rtd_pwm_reg_to_percent(uint8_t reg, bool inverted);

/// Read-only probe for a display identified by its CoreGraphics UUID string.
/// Verifies Realtek RTD2xxx debug I2C fingerprint (0xFF23 == 0x6A, 0xFF24 == 0x3A)
/// and confirms hardware PWM0 is enabled and routed before reporting supported = true.
RealtekPWMInfo rtd_pwm_probe(const char *displayUUID);

/// Reads the current hardware backlight percentage (0..100) for a verified Realtek display.
/// Returns -1 on communication failure.
int rtd_pwm_get(const char *displayUUID);

/// Writes the hardware backlight percentage (0..100) to PWM0 (0xFF4A) and reads it back.
/// Returns the verified readback percentage (0..100), or -1 on communication failure.
int rtd_pwm_set(const char *displayUUID, int percent);

#endif
