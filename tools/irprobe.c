// Measures what the Brio's IR interface delivers for one UVC format, frame and alt setting.
// Build and run through tools/irprobe.sh (needs root: it claims the IR interface for the run).
//
//   irprobe <format> <frame> [alt] [seconds] [dump-dir]
//
// format, frame  bFormatIndex and bFrameIndex for the probe. The IR interface declares one
//                format, index 4, with one frame, index 1: 340x340, 8 bit, 30 fps.
// alt            0 or left out: the smallest alt setting whose packet size carries the payload
//                size the camera answers the probe with (what a UVC host driver does).
// seconds        capture time, 3 by default, at most 10.
// dump-dir       writes every complete frame there as cap<n>-lit.raw or cap<n>-unlit.raw, mode
//                0600. For the tests' fixtures/cap1 and cap2 only: these are face images and
//                never leave the Mac or enter git.
//
// Output: the camera's probe answer, the alt setting used, one line per frame (time, bytes, the
// frame-illumination flag from the Microsoft metadata in the payload header, mean brightness of
// the top, middle and bottom third, mean step between neighbouring pixels) and a summary with
// frames per second. One alt setting per process: sweeping them in one run dropped the camera
// off the bus. SIGINT and SIGTERM end the capture through the normal clean-up.
#include <fcntl.h>
#include <libusb.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define VID 0x046d
#define PID 0x085e
#define IR_IF 2
#define IR_EP 0x82
#define NXFER 32
#define NPKT 8          // a multiple of 8: libusb on darwin schedules whole millisecond frames
#define MAXFRAME (640 * 480 * 2)
#define MAXLOG 400

static volatile sig_atomic_t g_stop;
static void on_signal(int s) { (void)s; g_stop = 1; }

typedef struct { double t; int bytes, lit, flagged, bad; float band[3], step; } row;

static struct {
  int psz, active, running, hdr_shown;
  unsigned char buf[MAXFRAME];
  int len, bad, last_fid, synced, lit, flagged;
  row rows[MAXLOG];
  int nrows;
  long pkt_err, pkts;
  const char *dump;
  double t0;
} g = {.last_fid = -1};

static double now_s(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e9; }

// Side of a square 8-bit frame of n bytes, or 0. 640x480 at 2 bytes per pixel is handled apart.
static void geometry(int n, int *w, int *h, int *bpp) {
  *w = *h = 0; *bpp = 1;
  if (n == 640 * 480 * 2) { *w = 640; *h = 480; *bpp = 2; return; }
  for (int s = 64; s <= 1024; s++) if (s * s == n) { *w = *h = s; return; }
}

static void finish_frame(void) {
  if (g.synced && g.len > 0 && g.nrows < MAXLOG) {
    row *r = &g.rows[g.nrows];
    r->t = now_s() - g.t0; r->bytes = g.len; r->lit = g.lit; r->flagged = g.flagged; r->bad = g.bad;
    int w, h, bpp; geometry(g.len, &w, &h, &bpp);
    if (w) {
      for (int b = 0; b < 3; b++) {
        long sum = 0; int y0 = h * b / 3, y1 = h * (b + 1) / 3;
        for (int y = y0; y < y1; y++) for (int x = 0; x < w; x++) sum += g.buf[(y * w + x) * bpp];
        r->band[b] = (float)sum / ((y1 - y0) * w);
      }
      long step = 0;   // a clean image has small steps between neighbours; a scrambled one does not
      for (int y = 1; y < h; y++) for (int x = 1; x < w; x++) {
        int p = g.buf[(y * w + x) * bpp];
        step += abs(p - g.buf[(y * w + x - 1) * bpp]) + abs(p - g.buf[((y - 1) * w + x) * bpp]);
      }
      r->step = (float)step / (2.0f * (w - 1) * (h - 1));
      if (g.dump && !g.bad) {
        char path[512]; snprintf(path, sizeof path, "%s/cap%03d-%s.raw", g.dump, g.nrows, g.lit ? "lit" : "unlit");
        int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
        if (fd >= 0) {
          for (int i = 0; i < w * h; i++) g.buf[i] = g.buf[i * bpp];
          if (write(fd, g.buf, (size_t)(w * h)) < 0) perror("dump");
          close(fd);
        }
      }
    }
    g.nrows++;
  }
  g.len = 0; g.bad = 0; g.lit = 0; g.flagged = 0;
}

static void feed(const unsigned char *b, int len, int status) {
  g.pkts++;
  if (status) { g.pkt_err++; g.bad = 1; return; }
  if (len < 2) return;
  int hdr = b[0];
  if (hdr < 2 || hdr > len) { g.bad = 1; return; }
  if (g.hdr_shown < 3 && len > hdr) {
    printf("header %d bytes:", hdr);
    for (int i = 0; i < hdr; i++) printf(" %02x", b[i]);
    printf("  payload %d\n", len - hdr);
    g.hdr_shown++;
  }
  int fid = b[1] & 1;
  if (g.last_fid >= 0 && fid != g.last_fid) { finish_frame(); g.synced = 1; }
  g.last_fid = fid;
  if (b[1] & 0x40) g.bad = 1;
  // Microsoft standard-format metadata after the 12-byte UVC header: id 6 is frame
  // illumination, 16 bytes, bit 0 of its flags says the emitter was on for this frame.
  if (hdr >= 28 && b[12] == 6 && b[16] == 0x10) { g.flagged = 1; if (b[20] & 1) g.lit = 1; }
  int n = len - hdr;
  if (n <= 0) return;
  if (n > MAXFRAME - g.len) { g.bad = 1; return; }
  memcpy(g.buf + g.len, b + hdr, (size_t)n);
  g.len += n;
}

static void LIBUSB_CALL on_transfer(struct libusb_transfer *t) {
  if (t->status == LIBUSB_TRANSFER_COMPLETED)
    for (int i = 0; i < t->num_iso_packets; i++) {
      int n = (int)t->iso_packet_desc[i].actual_length;
      feed(libusb_get_iso_packet_buffer_simple(t, i), n > g.psz ? 0 : n, t->iso_packet_desc[i].status);
    }
  if (!g.running || libusb_submit_transfer(t)) g.active--;
}

static void pump(int ms) { struct timeval tv = {0, ms * 1000}; libusb_handle_events_timeout(NULL, &tv); }

// Packet size of an alt setting of the IR interface; with want > 0 and alt 0, the smallest alt
// that carries `want` bytes. Returns the alt, 0 when none fits.
static int pick_alt(libusb_device_handle *h, int alt, unsigned want, int *psz) {
  struct libusb_config_descriptor *cfg;
  if (libusb_get_active_config_descriptor(libusb_get_device(h), &cfg)) return 0;
  int best = 0, best_sz = 0;
  for (int i = 0; i < cfg->bNumInterfaces; i++)
    for (int j = 0; j < cfg->interface[i].num_altsetting; j++) {
      const struct libusb_interface_descriptor *d = &cfg->interface[i].altsetting[j];
      if (d->bInterfaceNumber != IR_IF || d->bNumEndpoints < 1 || d->endpoint[0].bEndpointAddress != IR_EP) continue;
      int sz = d->endpoint[0].wMaxPacketSize & 0x7ff;
      printf("alt %d carries %d bytes per microframe\n", d->bAlternateSetting, sz);
      if (alt ? d->bAlternateSetting == alt : ((unsigned)sz >= want && (!best || sz < best_sz))) { best = d->bAlternateSetting; best_sz = sz; }
    }
  libusb_free_config_descriptor(cfg);
  *psz = best_sz;
  return best;
}

static unsigned le32(const unsigned char *p) { return p[0] | p[1] << 8 | p[2] << 16 | (unsigned)p[3] << 24; }

int main(int argc, char **argv) {
  if (argc < 3) { fprintf(stderr, "usage: irprobe <format> <frame> [alt] [seconds] [dump-dir]\n"); return 2; }
  int format = atoi(argv[1]), frame = atoi(argv[2]);
  int alt = argc > 3 ? atoi(argv[3]) : 0;
  double seconds = argc > 4 ? atof(argv[4]) : 3;
  if (seconds <= 0 || seconds > 10) seconds = 3;
  g.dump = argc > 5 ? argv[5] : NULL;
  signal(SIGINT, on_signal); signal(SIGTERM, on_signal);

  int rc = 1, detached = 0, claimed = 0;
  struct libusb_transfer *xfer[NXFER] = {0};
  if (libusb_init(NULL)) { fprintf(stderr, "libusb_init failed\n"); return 1; }
  libusb_device_handle *h = libusb_open_device_with_vid_pid(NULL, VID, PID);
  if (!h) { fprintf(stderr, "no Brio, or not root\n"); libusb_exit(NULL); return 1; }
  if (libusb_detach_kernel_driver(h, IR_IF) == 0) detached = 1;
  int r = libusb_claim_interface(h, IR_IF);
  if (r) { fprintf(stderr, "claim: %s\n", libusb_error_name(r)); goto out; }
  claimed = 1;

  unsigned char pc[26] = {0};
  unsigned interval = 333333;
  pc[0] = 1; pc[2] = (unsigned char)format; pc[3] = (unsigned char)frame;
  memcpy(pc + 4, &interval, 4);
  r = libusb_control_transfer(h, 0x21, 0x01, 0x0100, IR_IF, pc, 26, 1000);
  if (r != 26) { fprintf(stderr, "probe set: %s\n", r < 0 ? libusb_error_name(r) : "short"); goto out; }
  r = libusb_control_transfer(h, 0xA1, 0x81, 0x0100, IR_IF, pc, 26, 1000);
  if (r != 26) { fprintf(stderr, "probe get: %s\n", r < 0 ? libusb_error_name(r) : "short"); goto out; }
  printf("asked format %d frame %d; camera answers format %d frame %d interval %u frame bytes %u payload bytes %u\n",
         format, frame, pc[2], pc[3], le32(pc + 4), le32(pc + 18), le32(pc + 22));
  r = libusb_control_transfer(h, 0x21, 0x01, 0x0200, IR_IF, pc, 26, 1000);
  if (r != 26) { fprintf(stderr, "commit: %s\n", r < 0 ? libusb_error_name(r) : "short"); goto out; }

  alt = pick_alt(h, alt, le32(pc + 22), &g.psz);
  if (!alt) { fprintf(stderr, "no alt setting carries that payload; name one\n"); goto out; }
  printf("using alt %d, %d bytes per microframe\n", alt, g.psz);
  if ((r = libusb_set_interface_alt_setting(h, IR_IF, alt))) { fprintf(stderr, "alt: %s\n", libusb_error_name(r)); goto out; }

  g.running = 1; g.t0 = now_s();
  for (int k = 0; k < NXFER; k++) {
    struct libusb_transfer *t = xfer[k] = libusb_alloc_transfer(NPKT);
    unsigned char *buf = t ? malloc((size_t)(NPKT * g.psz)) : NULL;
    if (!buf) goto stop;
    libusb_fill_iso_transfer(t, h, IR_EP, buf, NPKT * g.psz, NPKT, on_transfer, NULL, 1000);
    libusb_set_iso_packet_lengths(t, (unsigned)g.psz);
    if (libusb_submit_transfer(t)) goto stop;
    g.active++;
  }
  while (!g_stop && g.active > 0 && now_s() - g.t0 < seconds) pump(5);
  rc = 0;

stop:
  g.running = 0;
  for (int k = 0; k < NXFER; k++) if (xfer[k]) libusb_cancel_transfer(xfer[k]);
  for (double end = now_s() + 1.0; g.active > 0 && now_s() < end;) pump(5);
  if (g.active > 0) { fprintf(stderr, "transfers did not come back; leaving the handle alone. Replug the Brio.\n"); return 1; }
  for (int k = 0; k < NXFER; k++) if (xfer[k]) { free(xfer[k]->buffer); libusb_free_transfer(xfer[k]); }
out:
  if (claimed) { libusb_set_interface_alt_setting(h, IR_IF, 0); libusb_release_interface(h, IR_IF); }
  if (detached) libusb_attach_kernel_driver(h, IR_IF);
  libusb_close(h);
  libusb_exit(NULL);

  int complete = 0, lit = 0, common = 0;
  for (int i = 0; i < g.nrows; i++) {            // the frame size seen most often is the format's
    int same = 0;
    for (int j = 0; j < g.nrows; j++) same += g.rows[j].bytes == g.rows[i].bytes;
    if (same > g.nrows / 2) common = g.rows[i].bytes;
  }
  printf("   n    ms   bytes flag lit  top  mid  bot  step\n");
  for (int i = 0; i < g.nrows; i++) {
    row *w = &g.rows[i];
    printf("%4d %5.0f %7d %4d %3d %4.0f %4.0f %4.0f %5.1f%s\n", i, w->t * 1000, w->bytes, w->flagged, w->lit,
           w->band[0], w->band[1], w->band[2], w->step, w->bad ? " bad" : "");
    if (w->bytes == common && !w->bad) { complete++; lit += w->lit; }
  }
  double span = g.nrows > 1 ? g.rows[g.nrows - 1].t - g.rows[0].t : 0;
  int cw, ch, bpp; geometry(common, &cw, &ch, &bpp);
  printf("summary: %d frames, %d complete at %d bytes (%dx%d, %d byte per pixel), %d flagged lit, %.1f fps, %ld of %ld packets in error\n",
         g.nrows, complete, common, cw, ch, bpp, lit, span > 0 ? (g.nrows - 1) / span : 0, g.pkt_err, g.pkts);
  return rc;
}
