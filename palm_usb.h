#ifndef PALM_USB_H
#define PALM_USB_H

#include <stdint.h>
#include <stddef.h>
#include <libusb-1.0/libusb.h>

#define PALM_VID         0x04c5
#define PALM_PID_SL      0x125a
#define PALM_PID_V2      0x1084
#define PALM_EP_OUT      0x01
#define PALM_EP_IN       0x82
#define PALM_WIDTH       640
#define PALM_HEIGHT      480
#define PALM_IMG_SIZE    (PALM_WIDTH * PALM_HEIGHT)

typedef struct {
    libusb_context *ctx;
    libusb_device_handle *handle;
    uint16_t pid;
    char part_number[32];
    uint8_t cap_flags;
    uint8_t *mask; /* PALM_IMG_SIZE bytes */
    int lights_on;
} palm_dev_t;

typedef struct {
    uint8_t status0;
    uint8_t status1;
    uint8_t dist[4];
    uint8_t raw[56];
    double bg_mean;
} palm_detect_t;

int palm_open(palm_dev_t *dev);
void palm_close(palm_dev_t *dev);

int palm_init_session(palm_dev_t *dev);
int palm_lights_scan(palm_dev_t *dev, int enable);
int palm_stop(palm_dev_t *dev);

int palm_detect(palm_dev_t *dev, int first, palm_detect_t *out);

/* Capture ch0 (vein channel) and ch3 (4-dot IR channel) at given exposures */
int palm_capture_all(
    palm_dev_t *dev,
    uint16_t exp_ch0,
    uint16_t exp_ch3,
    uint8_t *ch0_on_raw,
    uint8_t *ch0_on_unmasked,
    uint8_t *ch0_off,
    uint8_t *ch0_diff_unmasked,
    uint8_t *ch3_on,
    uint8_t *ch3_off,
    uint8_t *ch3_diff
);

/* Capture only ch3 at specified exposure (no encryption/mask) */
int palm_capture_ch3(
    palm_dev_t *dev,
    uint16_t exp_ch3,
    uint8_t *ch3_on,
    uint8_t *ch3_off,
    uint8_t *ch3_diff
);

#endif /* PALM_USB_H */
