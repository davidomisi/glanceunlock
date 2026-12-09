// Capture core for the Logitech Brio infrared stream. Two halves:
//   irasm_*  the frame parser: pure, no USB, fed one iso packet at a time. The camera is hostile
//            input, so every length is checked here and the tests feed it garbage.
//   ircap_*  USB I/O on libusb (needs root). ircap_close is the one clean-up path.
#ifndef IRCAP_H
#define IRCAP_H
#include <stdint.h>

#define IR_W 340
#define IR_H 340
#define IR_FRAME_BYTES (IR_W * IR_H)     // wire format: one luminance byte per pixel
#define IR_HDR 28                        // payload header on every packet
#define IR_PSZ 944                       // wMaxPacketSize of alt setting 3 (DECISIONS.md)

typedef struct irasm irasm;
irasm *irasm_new(void);
void irasm_free(irasm *a);
// Feed one iso packet (UVC payload). status != 0 marks a transfer error.
// Returns 1 when this packet closed a complete frame, which irasm_take then hands out.
int irasm_feed(irasm *a, const uint8_t *pkt, int len, int status);
// Copies the last complete frame (IR_W * IR_H luminance bytes) to out. *lit is 1 when the camera
// says its emitter was on for that frame, else 0. Returns 1, or 0 when none is waiting.
int irasm_take(irasm *a, uint8_t *out, uint32_t *pts, int *lit);
// which: 0 complete, 1 incomplete (dropped), 2 overrun, 3 packet errors.
long irasm_count(const irasm *a, int which);

typedef struct ircap ircap;
// 1 when a device on `bus` behind the hub ports `ports[0..n)` sits at the IOKit locationID: the
// bus in the top byte, then the port on each hub down to the device, one per nibble. No USB.
int ircap_location_matches(uint8_t bus, const uint8_t *ports, int n, uint32_t location);
// How many Brios sit at this IOKit locationID (bus in the top byte, then one hub port per
// nibble). Needs no root. <0 is a libusb error.
int ircap_count_at(uint32_t location);
// Opens the one Brio at that location and claims the IR interface. A Brio anywhere else is not
// touched. NULL on failure, *err is the libusb error (NO_DEVICE when none or several are there).
ircap *ircap_open(uint32_t location, int *err);
int ircap_start(ircap *c);
// Waits for the next complete frame. 1 on a frame, 0 on timeout, <0 when streaming stopped
// or ircap_cancel was called.
int ircap_read_frame(ircap *c, uint8_t *out, uint32_t *pts, int *lit, int timeout_ms);
// The one clean-up path: cancel transfers, alt setting 0, release, re-attach, close.
// Safe on NULL and on a half-opened handle. One exception: transfers that have not come back
// a second after the cancel still point at the handle, so nothing is closed and the camera
// stays claimed until glanced restarts (known ceiling, docs/security-design.md).
void ircap_close(ircap *c);
// Async-signal-safe. Makes every later ircap_read_frame return at once; never reset.
void ircap_cancel(void);
#endif
