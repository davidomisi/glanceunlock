// USB side of the capture core, ported from the first capture prototype.
// Reads the Brio's second UVC VideoStreaming interface (interface 2, iso IN 0x82). Needs root.
#include "ircap.h"
#include <libusb.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define IR_VID 0x046d
#define IR_PID 0x085e
#define IR_IF 2
#define IR_EP 0x82
#define IR_ALT 3    // the smallest setting that carries the payload size the camera asks for
#define IR_FORMAT 4 // the IR interface's one format: 340x340, 8 bit, 30 fps (tools/irprobe.c)
#define IR_FRAME 1
#define IR_NXFER 32 // 32 ms queued: a stalled process loses packets once the queue runs dry
#define IR_NPKT 8   // must stay a multiple of 8: libusb darwin schedules in whole ms frames

struct ircap {
  libusb_device_handle *h;
  struct libusb_transfer *xfer[IR_NXFER];
  int inited, detached, claimed, active, running;
  irasm *a;
};

static volatile sig_atomic_t g_cancel;
void ircap_cancel(void) { g_cancel = 1; }

static double now_s(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9; }

static void LIBUSB_CALL on_transfer(struct libusb_transfer *t) {
  ircap *c = t->user_data;
  if (t->status == LIBUSB_TRANSFER_COMPLETED)
    for (int i = 0; i < t->num_iso_packets; i++) {
      // The buffer holds IR_PSZ bytes per packet; a longer actual_length is a lie, not data,
      // and the parser drops the frame for it.
      unsigned n = t->iso_packet_desc[i].actual_length;
      irasm_feed(c->a, libusb_get_iso_packet_buffer_simple(t, i), n > IR_PSZ ? IR_PSZ + 1 : (int)n,
                 t->iso_packet_desc[i].status);
    }
  if (!c->running || libusb_submit_transfer(t)) c->active--;
}

static void pump(int ms) {
  struct timeval tv = {0, ms * 1000};
  libusb_handle_events_timeout(NULL, &tv);
}

// The endpoint must be exactly what the buffers are sized for: iso IN 0x82 on interface 2
// alt 3 with wMaxPacketSize IR_PSZ, one transaction per microframe.
static int check_endpoint(ircap *c) {
  struct libusb_config_descriptor *cfg;
  int r = libusb_get_active_config_descriptor(libusb_get_device(c->h), &cfg);
  if (r) return r;
  r = LIBUSB_ERROR_NOT_SUPPORTED;
  for (int i = 0; i < cfg->bNumInterfaces; i++)
    for (int j = 0; j < cfg->interface[i].num_altsetting; j++) {
      const struct libusb_interface_descriptor *d = &cfg->interface[i].altsetting[j];
      if (d->bInterfaceNumber != IR_IF || d->bAlternateSetting != IR_ALT) continue;
      for (int k = 0; k < d->bNumEndpoints; k++)
        if (d->endpoint[k].bEndpointAddress == IR_EP &&
            (d->endpoint[k].bmAttributes & 3) == LIBUSB_TRANSFER_TYPE_ISOCHRONOUS &&
            d->endpoint[k].wMaxPacketSize == IR_PSZ)
          r = 0;
    }
  libusb_free_config_descriptor(cfg);
  return r;
}

// Standard UVC VS probe/commit for the format the IR interface declares. No vendor (XU)
// requests. Asked for an index the interface does not have (1, until 2026-12-03) the camera
// streams raw 640x480 at 4 fps instead of refusing, so its answer is checked.
static int negotiate(ircap *c) {
  unsigned char pc[26] = {0};
  unsigned interval = 333333;
  pc[0] = 1; pc[2] = IR_FORMAT; pc[3] = IR_FRAME;
  memcpy(pc + 4, &interval, 4);
  int r = libusb_control_transfer(c->h, 0x21, 0x01, 0x0100, IR_IF, pc, 26, 1000); // SET_CUR probe
  if (r != 26) return r < 0 ? r : LIBUSB_ERROR_IO;   // a short answer is no negotiation
  r = libusb_control_transfer(c->h, 0xA1, 0x81, 0x0100, IR_IF, pc, 26, 1000);     // GET_CUR probe
  if (r != 26) return r < 0 ? r : LIBUSB_ERROR_IO;
  if (pc[2] != IR_FORMAT || pc[3] != IR_FRAME) return LIBUSB_ERROR_NOT_SUPPORTED;
  r = libusb_control_transfer(c->h, 0x21, 0x01, 0x0200, IR_IF, pc, 26, 1000);     // SET_CUR commit
  return r == 26 ? 0 : r < 0 ? r : LIBUSB_ERROR_IO;
}

int ircap_location_matches(uint8_t bus, const uint8_t *ports, int n, uint32_t location) {
  if (n < 0 || n > 6 || bus != (location >> 24)) return 0;
  for (int i = 0; i < 6; i++)
    if (((location >> (20 - 4 * i)) & 0xf) != (i < n ? ports[i] : 0u)) return 0;
  return 1;
}

static int at_location(libusb_device *d, uint32_t location) {
  uint8_t ports[7];
  return ircap_location_matches(libusb_get_bus_number(d), ports, libusb_get_port_numbers(d, ports, 7), location);
}

// Counts the Brios at the location and, with `found`, hands out a reference to the last one.
// libusb must be initialised.
static int find_at(uint32_t location, libusb_device **found) {
  libusb_device **list;
  ssize_t n = libusb_get_device_list(NULL, &list);
  if (n < 0) return (int)n;
  int count = 0;
  for (ssize_t i = 0; i < n; i++) {
    struct libusb_device_descriptor d;
    if (libusb_get_device_descriptor(list[i], &d) || d.idVendor != IR_VID || d.idProduct != IR_PID) continue;
    if (!at_location(list[i], location)) continue;
    count++;
    if (found) {
      if (*found) libusb_unref_device(*found);
      *found = libusb_ref_device(list[i]);
    }
  }
  libusb_free_device_list(list, 1);
  return count;
}

int ircap_count_at(uint32_t location) {
  int r = libusb_init(NULL);
  if (r) return r;
  r = find_at(location, NULL);
  libusb_exit(NULL);
  return r;
}

ircap *ircap_open(uint32_t location, int *err) {
  int r = LIBUSB_ERROR_NO_MEM;
  libusb_device *dev = NULL;
  ircap *c = calloc(1, sizeof *c);
  if (!c) goto fail;
  if (!(c->a = irasm_new())) goto fail;
  if ((r = libusb_init(NULL))) goto fail;
  c->inited = 1;
  r = find_at(location, &dev);
  if (r < 0) goto fail;
  if (r != 1) { r = LIBUSB_ERROR_NO_DEVICE; goto fail; } // not there, or two claim the same port
  r = libusb_open(dev, &c->h);
  if (r) { c->h = NULL; goto fail; }
  libusb_unref_device(dev);
  dev = NULL;
  if ((r = check_endpoint(c))) goto fail;
  // No driver to detach is fine; whether the interface is ours is the claim's answer.
  if (libusb_detach_kernel_driver(c->h, IR_IF) == 0) c->detached = 1;   // close re-attaches it
  if ((r = libusb_claim_interface(c->h, IR_IF))) goto fail;
  c->claimed = 1;
  return c;
fail:
  if (err) *err = r;
  if (dev) libusb_unref_device(dev);
  ircap_close(c);
  return NULL;
}

int ircap_start(ircap *c) {
  int r = negotiate(c);
  if (r) return r;
  if ((r = libusb_set_interface_alt_setting(c->h, IR_IF, IR_ALT))) return r;
  c->running = 1;
  for (int k = 0; k < IR_NXFER; k++) {
    struct libusb_transfer *t = c->xfer[k] = libusb_alloc_transfer(IR_NPKT);
    unsigned char *buf = t ? malloc(IR_NPKT * IR_PSZ) : NULL;
    if (!buf) return LIBUSB_ERROR_NO_MEM;
    libusb_fill_iso_transfer(t, c->h, IR_EP, buf, IR_NPKT * IR_PSZ, IR_NPKT, on_transfer, c, 1000);
    libusb_set_iso_packet_lengths(t, IR_PSZ);
    if ((r = libusb_submit_transfer(t))) return r;
    c->active++;
  }
  return 0;
}

int ircap_read_frame(ircap *c, uint8_t *out, uint32_t *pts, int *lit, int timeout_ms) {
  double end = now_s() + timeout_ms / 1000.0;
  for (;;) {
    if (g_cancel) return LIBUSB_ERROR_INTERRUPTED;
    if (irasm_take(c->a, out, pts, lit)) return 1;
    if (c->active <= 0) return LIBUSB_ERROR_IO;
    if (now_s() >= end) return 0;
    pump(5);
  }
}

void ircap_close(ircap *c) {
  if (!c) return;
  if (c->h) {
    c->running = 0;
    for (int k = 0; k < IR_NXFER; k++)
      if (c->xfer[k]) libusb_cancel_transfer(c->xfer[k]);
    for (double end = now_s() + 1.0; c->active > 0 && now_s() < end;) pump(5);
    // A transfer that never came back still points at c and at the handle: all of it is
    // leaked, nothing is closed or freed under libusb's feet. The interface stays claimed, so
    // the next open answers busy until glanced is restarted.
    if (c->active > 0) return;
    for (int k = 0; k < IR_NXFER; k++)
      if (c->xfer[k]) { free(c->xfer[k]->buffer); libusb_free_transfer(c->xfer[k]); }
    if (c->claimed) {
      libusb_set_interface_alt_setting(c->h, IR_IF, 0);
      libusb_release_interface(c->h, IR_IF);
    }
    if (c->detached) libusb_attach_kernel_driver(c->h, IR_IF); // hand the camera back to macOS
    libusb_close(c->h);
  }
  if (c->inited) libusb_exit(NULL);
  irasm_free(c->a);
  free(c);
}
