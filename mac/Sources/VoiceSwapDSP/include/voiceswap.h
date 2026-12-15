// Voice Swap real-time engine: DSP, Core Audio I/O and MIDI input, in C so the audio
// thread never allocates, locks or touches Swift reference counting.
#ifndef VOICESWAP_H
#define VOICESWAP_H

#include <CoreAudio/CoreAudio.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct vs_engine vs_engine;

// ---- Engine (signal processing) -------------------------------------------
vs_engine *vs_create(double sample_rate);
void vs_destroy(vs_engine *e);

// Channel routing inside the device the engine runs on. -1 = not connected.
// For mono output (one ear), pass the same channel for left and right.
void vs_set_routing(vs_engine *e, int mic_a, int mic_b,
                    int out_a_left, int out_a_right, int out_b_left, int out_b_right);

// solo: 1 = one person, knob A shifts their own voice. shift_both: 1 = you also hear
// your own voice shifted by the other person's knob; 0 = your own voice stays natural.
void vs_set_mode(vs_engine *e, int solo, int shift_both);
void vs_set_semitones(vs_engine *e, int who, float semitones);   // who: 0 = A, 1 = B
void vs_set_levels(vs_engine *e, float self_level, float other_level, float trim_a, float trim_b);
// Extra gain on what one person hears (1 = none, 4 = +12 dB), applied before the limiter.
void vs_set_boost(vs_engine *e, int who, float gain);
// Feedback guard: shifts both mics up by this many hertz to stop howling (0 = off; 5-10 is typical).
void vs_set_feedback_guard(vs_engine *e, float hz);
// Howl brake: turns a person's headphones down while they screech (on by default).
void vs_set_howl_brake(vs_engine *e, int on);
// How far the howl brake has turned a person's headphones down, in dB (0 = not at all).
float vs_howl_brake_db(vs_engine *e, int who);
void vs_set_noise(vs_engine *e, int rumble_filter, float gate_db);   // gate_db <= -100: gate off
void vs_set_grain(vs_engine *e, float grain_ms);
void vs_beep(vs_engine *e, int who);

float vs_meter_db(vs_engine *e, int who);       // mic level (after trim, before gate), dBFS
int vs_gate_open(vs_engine *e, int who);
float vs_output_peak(vs_engine *e, int who);    // peak of what that person hears, linear

// Process one block. in/out are arrays of channel pointers (non-interleaved float).
void vs_process(vs_engine *e, const float *const *in, int num_in,
                float *const *out, int num_out, int frames);

// ---- Core Audio I/O ---------------------------------------------------------
typedef struct vs_io vs_io;

// Runs `e` on `device` (normally the app's private aggregate device). enable_input = 0
// runs output only. Returns NULL on failure and writes a message to err.
vs_io *vs_io_start(AudioDeviceID device, vs_engine *e, int enable_input,
                   int num_in, int num_out, int buffer_frames, char *err, int err_len);
void vs_io_stop(vs_io *io);
unsigned long long vs_io_callbacks(vs_io *io);   // number of audio callbacks so far
int vs_io_last_frames(vs_io *io);                // frames in the most recent callback

// ---- MIDI input -------------------------------------------------------------
// Calls cb for every Control Change message from any connected MIDI source
// (on a CoreMIDI thread). channel is 0-15.
typedef void (*vs_midi_cc_cb)(void *ctx, int channel, int controller, int value);
int vs_midi_start(vs_midi_cc_cb cb, void *ctx);

#ifdef __cplusplus
}
#endif
#endif
