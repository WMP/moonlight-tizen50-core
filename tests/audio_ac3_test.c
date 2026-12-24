#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "audio_ac3.h"
#include "esplus_stats.h"
#include "esplusplayer_tv50.h"

enum {
  CHANNELS = 6, RATE = 48000, FRAME_MS = 32, FRAME_BYTES = 1792,
  CHUNK_MS = 5, CHUNK_SAMPLES = RATE * CHUNK_MS / 1000, REFERENCE_FRAMES = 180
};

esplus_stats_t esplus_stats;
static unsigned char reference[REFERENCE_FRAMES][FRAME_BYTES], last_frame[FRAME_BYTES];
static uint64_t last_pts;
static unsigned captured, attempts, expected_epoch, audio_ms;
static uint32_t fixture_state;
static int save_reference, submit_result;

int esplus_submit_ep(const esplusplayer_es_packet *packet, unsigned epoch) {
  assert(epoch == expected_epoch);
  assert(packet->type == ESPLUSPLAYER_STREAM_TYPE_AUDIO);
  assert(packet->buffer_size == FRAME_BYTES && packet->duration == FRAME_MS * 1000000ull);
  const unsigned char *bytes = (const unsigned char *)packet->buffer;
  assert(bytes[0] == 0x0b && bytes[1] == 0x77);       /* AC-3 sync word */
  assert((bytes[4] >> 6) == 0);                     /* 48 kHz */
  assert((bytes[6] >> 5) == 7 && (bytes[6] & 1));    /* 3/2 with LFE */
  attempts++;
  if (submit_result != ESPLUSPLAYER_SUBMIT_STATUS_SUCCESS) return submit_result;
  if (save_reference) {
    assert(captured < REFERENCE_FRAMES);
    if (captured) assert(packet->pts == last_pts + FRAME_MS * 1000000ull);
    memcpy(reference[captured], bytes, FRAME_BYTES);
  }
  memcpy(last_frame, bytes, FRAME_BYTES);
  last_pts = packet->pts;
  captured++;
  return submit_result;
}

void mldiag_anative(unsigned frames, unsigned underruns, unsigned overruns, unsigned drops, int buf_ms) {
  assert(frames == esplus_stats.aout_frames && underruns == esplus_stats.aout_underruns);
  assert(overruns == 0 && drops == esplus_stats.aout_drops && buf_ms == esplus_stats.aout_buf_ms);
}

static void start(void) {
  memset(&esplus_stats, 0, sizeof esplus_stats);
  captured = attempts = audio_ms = 0;
  expected_epoch = 1;
  fixture_state = 1;
  submit_result = ESPLUSPLAYER_SUBMIT_STATUS_SUCCESS;
  ml_ac3_select(1);
  assert(ml_ac3_waiting());
  assert(!ml_ac3_open(44100, CHANNELS));
  assert(!ml_ac3_open(RATE, 2));
  assert(ml_ac3_open(RATE, CHANNELS));
  ml_ac3_ready(1);
}

static void feed_chunk(void) {
  short input[CHUNK_SAMPLES * CHANNELS];
  for (unsigned i = 0; i < sizeof input / sizeof input[0]; i++) {
    fixture_state = fixture_state * 1664525u + 1013904223u;
    input[i] = (short)((int)(fixture_state >> 20) - 2048);
  }
  ml_ac3_feed(input, CHUNK_SAMPLES);
  audio_ms += CHUNK_MS;
}

static void run_steady(unsigned until_ms) {
  while (audio_ms < until_ms) {
    feed_chunk();
    if (audio_ms % 20 == 0) ml_ac3_submit(audio_ms, expected_epoch);
  }
}

static void test_stream(void) {
  start();
  save_reference = 1;
  run_steady(REFERENCE_FRAMES * FRAME_MS);
  assert(captured == REFERENCE_FRAMES && esplus_stats.aout_frames == REFERENCE_FRAMES);
  assert(esplus_stats.aout_drops == 0 && esplus_stats.aout_underruns == 0);
  save_reference = 0;
  ml_ac3_close();
}

static void test_resume(unsigned gap_ms, int rebuild) {
  start();
  /* Pick a point in steady state where a 150 ms pause crosses the resync threshold. */
  run_steady(340);
  unsigned before_gap = captured;
  unsigned resume_ms = audio_ms + gap_ms;
  while (audio_ms < resume_ms) feed_chunk();
  unsigned latest = audio_ms / FRAME_MS;
  assert(latest > before_gap + 1 && latest < REFERENCE_FRAMES);
  if (rebuild) expected_epoch++;
  uint64_t pts_ms = rebuild ? 0 : resume_ms;

  /* The player can reject the first resumed submit. Retry the same queued packet. */
  unsigned before_retry = attempts;
  submit_result = ESPLUSPLAYER_SUBMIT_STATUS_NOT_PREPARED;
  ml_ac3_submit(pts_ms, expected_epoch);
  assert(attempts == before_retry + 1 && captured == before_gap);
  assert(esplus_stats.aout_buf_ms == FRAME_MS);
  submit_result = ESPLUSPLAYER_SUBMIT_STATUS_FULL;
  ml_ac3_submit(pts_ms, expected_epoch);
  assert(attempts == before_retry + 2 && captured == before_gap);
  assert(esplus_stats.aout_buf_ms == FRAME_MS);
  submit_result = ESPLUSPLAYER_SUBMIT_STATUS_SUCCESS;
  ml_ac3_submit(pts_ms, expected_epoch);

  assert(captured == before_gap + 1 && esplus_stats.aout_frames == captured);
  assert(last_pts == pts_ms * 1000000ull);
  assert(memcmp(last_frame, reference[latest - 1], FRAME_BYTES) == 0);
  assert(esplus_stats.aout_drops == latest - before_gap - 1);
  assert(esplus_stats.aout_underruns == (unsigned)!rebuild && esplus_stats.aout_buf_ms == 0);

  while (audio_ms / FRAME_MS == latest) feed_chunk();
  ml_ac3_submit(pts_ms + FRAME_MS, expected_epoch);
  assert(captured == before_gap + 2 && last_pts == (pts_ms + FRAME_MS) * 1000000ull);
  assert(memcmp(last_frame, reference[latest], FRAME_BYTES) == 0);
  ml_ac3_close();
}

int main(void) {
  test_stream();
  test_resume(150, 0);
  test_resume(300, 0);
  test_resume(500, 0);
  test_resume(2000, 1);
  puts("audio_ac3_test: 180 AC-3 5.1 packets, 150/300/500 ms pauses, 2 s rebuild, player retries OK");
  return 0;
}
