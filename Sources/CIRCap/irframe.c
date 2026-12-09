// Frame parser, ported from the first capture prototype. No USB in this file.
#include "ircap.h"
#include <stdlib.h>
#include <string.h>

struct irasm {
  uint8_t buf[IR_FRAME_BYTES]; // frame being received
  uint8_t ready[IR_FRAME_BYTES]; // last complete frame
  int len, bad, last_fid, synced, have, lit, ready_lit;
  uint32_t pts, ready_pts;
  long count[4];
};

irasm *irasm_new(void) {
  irasm *a = calloc(1, sizeof *a);
  if (a) a->last_fid = -1;
  return a;
}

void irasm_free(irasm *a) { free(a); }

static int is_header(const uint8_t *b, int len) {
  // byte 1: PTS and SCR always set; FID in bit 0; bits 1 and 4 come and go on idle packets
  return len >= IR_HDR && b[0] == IR_HDR && (b[1] & 0x0c) == 0x0c && b[12] == 6 && b[16] == 0x10;
}

// Close the frame under assembly: publish it if it is exactly one full frame, else count it.
static int finish_frame(irasm *a) {
  int published = 0;
  if (a->synced && a->len == IR_FRAME_BYTES && !a->bad) {
    if (a->have) a->count[2]++;
    memcpy(a->ready, a->buf, IR_FRAME_BYTES);
    a->ready_pts = a->pts;
    a->ready_lit = a->lit;
    a->have = published = 1;
    a->count[0]++;
  } else if (a->synced && (a->len > 0 || a->bad)) {
    a->count[1]++;
  }
  a->len = 0;
  a->bad = 0;
  return published;
}

// Frames are delimited by the FID toggle (header byte 1 bit 0); EOF is not set on the last data packet.
int irasm_feed(irasm *a, const uint8_t *pkt, int len, int status) {
  if (status) { a->count[3]++; a->bad = 1; return 0; }
  if (len == 0) return 0;
  // Longer than the endpoint's packet size cannot have come off the wire.
  if (!pkt || len < 0 || len > IR_PSZ || !is_header(pkt, len)) { a->bad = 1; return 0; }
  int published = 0;
  int fid = pkt[1] & 1;
  if (a->last_fid >= 0 && fid != a->last_fid) { published = finish_frame(a); a->synced = 1; }
  a->last_fid = fid;
  if (pkt[1] & 0x40) { a->bad = 1; return published; }   // UVC ERR: the camera says this payload is damaged
  int n = len - IR_HDR;
  if (n == 0) return published;
  // Bytes 12..27 are Microsoft's frame-illumination metadata (id 6, 16 bytes): bit 0 of its
  // flags is set on the frames the emitter lit. The camera lights every other frame.
  if (a->len == 0) { memcpy(&a->pts, pkt + 2, 4); a->lit = pkt[20] & 1; }
  if (n > IR_FRAME_BYTES - a->len) { a->bad = 1; return published; }
  memcpy(a->buf + a->len, pkt + IR_HDR, (size_t)n);
  a->len += n;
  return published;
}

int irasm_take(irasm *a, uint8_t *out, uint32_t *pts, int *lit) {
  if (!a->have) return 0;
  memcpy(out, a->ready, IR_FRAME_BYTES);
  if (pts) *pts = a->ready_pts;
  if (lit) *lit = a->ready_lit;
  a->have = 0;
  return 1;
}

long irasm_count(const irasm *a, int which) { return which >= 0 && which < 4 ? a->count[which] : -1; }
