#include "palm_usb.h"

#include <stdlib.h>
#include <string.h>

static int ctrl_in(palm_dev_t *dev, uint8_t req, uint16_t val, uint16_t idx, uint8_t *out, uint16_t len) {
    uint8_t local[512];
    uint8_t *buf = out ? out : local;
    if (len > sizeof(local) && !out) return LIBUSB_ERROR_OVERFLOW;
    memset(buf, 0, len);
    return libusb_control_transfer(dev->handle, 0xc0, req, val, idx, buf, len, 3000);
}

static int bulk_send(palm_dev_t *dev, const uint8_t *data, int total) {
    int off = 0;
    while (off < total) {
        int chunk = (total - off > 16384) ? 16384 : (total - off);
        int tx = 0;
        int r = libusb_bulk_transfer(dev->handle, PALM_EP_OUT, (unsigned char *)(data + off), chunk, &tx, 5000);
        if (r < 0) return r;
        off += tx;
    }
    return off;
}

static int bulk_recv(palm_dev_t *dev, uint8_t *data, int total) {
    int off = 0;
    while (off < total) {
        int chunk = (total - off > 16384) ? 16384 : (total - off);
        int rx = 0;
        int r = libusb_bulk_transfer(dev->handle, PALM_EP_IN, (unsigned char *)(data + off), chunk, &rx, 5000);
        if (r < 0) return r;
        if (rx == 0) break;
        off += rx;
    }
    return off;
}

int palm_open(palm_dev_t *dev) {
    memset(dev, 0, sizeof(*dev));
    if (libusb_init(&dev->ctx) < 0) return -1;

    dev->handle = libusb_open_device_with_vid_pid(dev->ctx, PALM_VID, PALM_PID_SL);
    if (dev->handle) {
        dev->pid = PALM_PID_SL;
    } else {
        dev->handle = libusb_open_device_with_vid_pid(dev->ctx, PALM_VID, PALM_PID_V2);
        if (dev->handle) dev->pid = PALM_PID_V2;
    }
    if (!dev->handle) {
        libusb_exit(dev->ctx);
        dev->ctx = NULL;
        return -2;
    }

    int cfg = -1;
    if (libusb_get_configuration(dev->handle, &cfg) == 0 && cfg != 1) {
        libusb_set_configuration(dev->handle, 1);
    }

    if (libusb_claim_interface(dev->handle, 0) < 0) {
        libusb_close(dev->handle);
        libusb_exit(dev->ctx);
        dev->handle = NULL;
        dev->ctx = NULL;
        return -3;
    }

    dev->mask = malloc(PALM_IMG_SIZE);
    if (!dev->mask) {
        palm_close(dev);
        return -4;
    }
    return 0;
}

int palm_lights_scan(palm_dev_t *dev, int enable) {
    if (!dev || !dev->handle) return -1;
    uint16_t v = enable ? 1 : 0;
    ctrl_in(dev, 0x27, 0x07, v, NULL, 8);
    ctrl_in(dev, 0x27, 0x08, v, NULL, 8);
    ctrl_in(dev, 0x27, 0x00, v, NULL, 6);
    dev->lights_on = enable ? 1 : 0;
    return 0;
}

int palm_stop(palm_dev_t *dev) {
    if (!dev || !dev->handle) return -1;
    palm_lights_scan(dev, 0);
    for (int l = 0x05; l <= 0x0c; l++) {
        ctrl_in(dev, 0x27, (uint16_t)l, 0, NULL, 8);
    }
    ctrl_in(dev, 0x45, 0, 0, NULL, 3);
    return 0;
}

void palm_close(palm_dev_t *dev) {
    if (!dev) return;
    if (dev->handle) {
        palm_stop(dev);
        libusb_release_interface(dev->handle, 0);
        libusb_close(dev->handle);
        dev->handle = NULL;
    }
    if (dev->ctx) {
        libusb_exit(dev->ctx);
        dev->ctx = NULL;
    }
    free(dev->mask);
    dev->mask = NULL;
}

int palm_init_session(palm_dev_t *dev) {
    uint8_t b[32];

    if (ctrl_in(dev, 0xa0, 0, 0, b, 3) < 0) return -1;
    if (ctrl_in(dev, 0x29, 0, 0, b, 4) < 0) return -1;
    dev->cap_flags = b[2];

    ctrl_in(dev, 0x66, 0, 0, b, 3);
    ctrl_in(dev, 0xa3, 0, 0, b, 4);

    memset(b, 0, sizeof(b));
    int pr = ctrl_in(dev, 0x28, 0, 21, b, 21);
    if (pr > 0) {
        memcpy(dev->part_number, b, pr < 31 ? pr : 31);
        dev->part_number[31] = '\0';
    }

    ctrl_in(dev, 0x29, 1, 4, b, 4);

    /* Generate cryptographically random XOR mask and exchange key via 0x35 */
    arc4random_buf(dev->mask, PALM_IMG_SIZE);

    uint8_t key[18];
    uint16_t r1 = (uint16_t)(arc4random() & 0xffff);
    uint16_t r2 = (uint16_t)(arc4random() & 0xffff);
    int kr = ctrl_in(dev, 0x35, r1, r2, key, 18);
    if (kr != 18) return -2;
    if (ctrl_in(dev, 0x36, 0, 0, b, 3) < 0) return -3;

    uint8_t *mask2 = malloc(PALM_IMG_SIZE);
    if (!mask2) return -4;
    for (int row = 0; row < PALM_HEIGHT; row++) {
        const uint8_t *k8 = (row % 2 == 0) ? &key[2] : &key[10];
        for (int col = 0; col < PALM_WIDTH; col++) {
            int idx = row * PALM_WIDTH + col;
            mask2[idx] = k8[col % 8] ^ dev->mask[idx];
        }
    }
    int wr = bulk_send(dev, mask2, PALM_IMG_SIZE);
    free(mask2);
    if (wr != PALM_IMG_SIZE) return -5;

    ctrl_in(dev, 0x29, 1, 0, b, 4);

    /* Ensure all lights start off */
    ctrl_in(dev, 0x27, 0, 0, NULL, 6);
    for (int l = 0x05; l <= 0x0c; l++) {
        ctrl_in(dev, 0x27, (uint16_t)l, 0, NULL, 8);
    }
    return 0;
}

int palm_detect(palm_dev_t *dev, int first, palm_detect_t *out) {
    uint8_t d[56];
    ctrl_in(dev, 0x4d, 0x78, 240, NULL, 5);
    int r = ctrl_in(dev, 0x58, first ? 0xffce : 0x0000, 0x0f0f, d, 56);
    if (r < 56) return -1;
    out->status0 = d[0];
    out->status1 = d[1];
    memcpy(out->dist, &d[2], 4);
    memcpy(out->raw, d, 56);
    long s = 0;
    for (int i = 6; i < 55; i++) s += d[i];
    out->bg_mean = (double)s / 49.0;
    return 0;
}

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
) {
    uint8_t b[16];
    ctrl_in(dev, 0x4e, 0, 0, NULL, 3);
    ctrl_in(dev, 0x4e, 1, 0, NULL, 3);
    ctrl_in(dev, 0x4e, 2, 0, NULL, 3);
    ctrl_in(dev, 0x4e, 3, 0, NULL, 3);

    /* Configure ch0 (vein channel) */
    ctrl_in(dev, 0x46, exp_ch0, 0, NULL, 3);
    ctrl_in(dev, 0x47, 0x10, 0, NULL, 3);
    ctrl_in(dev, 0x49, 0x100, 0, NULL, 3);
    ctrl_in(dev, 0x4a, 0x78, 240, NULL, 5);

    /* Configure ch3 (4-dot IR channel) */
    ctrl_in(dev, 0x46, exp_ch3, 3, NULL, 3);
    ctrl_in(dev, 0x47, 0x10, 3, NULL, 3);
    ctrl_in(dev, 0x49, 0x100, 3, NULL, 3);

    /* Trigger capture of ch0 (1st) and ch3 (2nd) */
    ctrl_in(dev, 0x42, 0x0100, 0x0002, NULL, 3);
    if (ctrl_in(dev, 0x43, 0, 0, b, 3) < 0) return -1;

    /* Read full 640x480 from ch0 */
    ctrl_in(dev, 0x4a, 0, 480, NULL, 5);

    /* ch0 LED ON */
    ctrl_in(dev, 0x44, 0, 0, b, 6);
    if (bulk_recv(dev, ch0_on_raw, PALM_IMG_SIZE) != PALM_IMG_SIZE) return -2;
    memcpy(ch0_on_unmasked, ch0_on_raw, PALM_IMG_SIZE);
    for (int i = 0; i < 240 * PALM_WIDTH; i++) {
        ch0_on_unmasked[i + 120 * PALM_WIDTH] ^= dev->mask[i];
    }

    /* ch0 LED OFF */
    ctrl_in(dev, 0x44, 0, 1, b, 6);
    if (bulk_recv(dev, ch0_off, PALM_IMG_SIZE) != PALM_IMG_SIZE) return -3;

    /* ch0 DIFF (ON - OFF) */
    ctrl_in(dev, 0x44, 0, 2, b, 6);
    if (bulk_recv(dev, ch0_diff_unmasked, PALM_IMG_SIZE) != PALM_IMG_SIZE) return -4;
    for (int i = 0; i < 240 * PALM_WIDTH; i++) {
        ch0_diff_unmasked[i + 120 * PALM_WIDTH] ^= dev->mask[i];
    }

    /* Read full 640x480 from ch3 */
    ctrl_in(dev, 0x4d, 0, 480, NULL, 5);

    ctrl_in(dev, 0x44, 3, 0, b, 6);
    if (bulk_recv(dev, ch3_on, PALM_IMG_SIZE) != PALM_IMG_SIZE) return -5;

    ctrl_in(dev, 0x44, 3, 1, b, 6);
    if (bulk_recv(dev, ch3_off, PALM_IMG_SIZE) != PALM_IMG_SIZE) return -6;

    ctrl_in(dev, 0x44, 3, 2, b, 6);
    if (bulk_recv(dev, ch3_diff, PALM_IMG_SIZE) != PALM_IMG_SIZE) return -7;

    return 0;
}

int palm_capture_ch3(
    palm_dev_t *dev,
    uint16_t exp_ch3,
    uint8_t *ch3_on,
    uint8_t *ch3_off,
    uint8_t *ch3_diff
) {
    uint8_t b[16];
    ctrl_in(dev, 0x4e, 3, 0, NULL, 3);
    ctrl_in(dev, 0x46, exp_ch3, 3, NULL, 3);
    ctrl_in(dev, 0x47, 0x10, 3, NULL, 3);
    ctrl_in(dev, 0x49, 0x100, 3, NULL, 3);
    ctrl_in(dev, 0x4d, 0, 480, NULL, 5);
    ctrl_in(dev, 0x42, 0x0000, 0x0001, NULL, 3);
    if (ctrl_in(dev, 0x43, 0, 0, b, 3) < 0) return -1;

    ctrl_in(dev, 0x44, 3, 0, b, 6);
    if (bulk_recv(dev, ch3_on, PALM_IMG_SIZE) != PALM_IMG_SIZE) return -2;

    ctrl_in(dev, 0x44, 3, 1, b, 6);
    if (bulk_recv(dev, ch3_off, PALM_IMG_SIZE) != PALM_IMG_SIZE) return -3;

    ctrl_in(dev, 0x44, 3, 2, b, 6);
    if (bulk_recv(dev, ch3_diff, PALM_IMG_SIZE) != PALM_IMG_SIZE) return -4;

    return 0;
}
