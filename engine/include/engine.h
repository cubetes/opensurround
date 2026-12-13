#ifndef ENGINE_H
#define ENGINE_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct Engine Engine;

// Thread rules: "control" = any one non-audio thread; "capture" = the capture IOProc;
// "render" = that speaker's own output IOProc. Every function ignores a null engine.

// control. Returns NULL for an unusable rate (outside 1000..1e6 Hz).
Engine*  engine_new(double capture_rate);
// control
void     engine_free(Engine*);
// control. Returns the speaker id, or -1 when full (8 speakers) or the rate is invalid.
int32_t  engine_add_speaker(Engine*, double device_rate);
// control
void     engine_remove_speaker(Engine*, uint32_t id);
// control. 12 floats: left driver x 6 bed gains, then right driver x 6 (bed order L R C LFE Ls Rs).
void     engine_set_matrix(Engine*, uint32_t id, const float m[12]);
// control
void     engine_set_delay_ms(Engine*, uint32_t id, float added_ms);
// control
void     engine_set_master(Engine*, float gain);
// control
void     engine_set_surround_level(Engine*, float level);
// control. 0 stereo (L, R only), 1 ambience, 2 spatial (3D; delays all speakers equally by 1024
// capture frames; engine_set_surround_level is its strength). Other values are ignored.
// Takes effect at the next push, crossfaded over 20 ms.
void     engine_set_upmix_mode(Engine*, uint32_t mode);
// control. Tone matching: 10 gains in dB for bands 31.5 63 125 250 500 1k 2k 4k 8k 16k Hz, each
// clamped to -12..0 (NaN = 0). All 0 is a bypass, the default for a new speaker. Takes effect at that
// speaker's next render, cross-faded over 20 ms. NULL gains or a bad id are ignored.
void     engine_set_eq(Engine*, uint32_t slot, const float* gains_db10);
// control. Night mode, amount 0..1 (out of range clamped, NaN/inf = 0; 0 is a bypass, the default).
// A compressor linked across all bed channels (threshold -30 dBFS RMS, 4:1, attack 10 ms, release
// 250 ms, then a limiter at -1 dBFS; it hears the LFE after its trim), a -9 dB low shelf at 120 Hz on every
// channel but the LFE, and the LFE -12 dB, all at amount 1. Cut-only: quiet passages keep their level,
// loud ones drop. Applied to the bed at the next push, before every speaker's mix; a change ramps over
// 200 ms (0 to 1), advancing only while audio is pushed. Adds no latency.
void     engine_set_night(Engine*, float amount);
// control. Dialogue lift, amount 0..1 (cleaned like engine_set_night; 0 is a bypass, the default): every bed
// channel except C is cut by up to 6 dB. Has no useful effect when the bed's centre is empty: a stereo
// source with upmix mode 0 (stereo) or 1 (ambience; only spatial fills C), where it only makes everything
// quieter. A change ramps over 200 ms. Adds no latency.
void     engine_set_dialogue(Engine*, float amount);
// control. Dropouts heard on that speaker: a starvation that recovers within 0.5 s, a hard re-align
// (timing error past 5 ms, or the reader overrun) and a stall cut (error past 100 ms). Not a re-align for a delay change.
uint64_t engine_underruns(Engine*, uint32_t id);
// any thread
double   engine_base_ms(void);

// capture. Frames, not samples: stereo is frames x 2 floats, bed is frames x 6.
void     engine_push_stereo(Engine*, const float* stereo, size_t frames, uint64_t host_ns);
// capture
void     engine_push_bed(Engine*, const float* bed, size_t frames, uint64_t host_ns);
// control (calibration): feeds one speaker only.
void     engine_push_solo(Engine*, uint32_t id, const float* stereo, size_t frames, uint64_t host_ns);
// render: only that speaker's output thread.
void     engine_render(Engine*, uint32_t id, float* out_stereo, size_t frames, uint64_t host_ns);

typedef struct { float x, y, width; bool has_bass; } EngineSpeakerGeom;
// control. out_matrices: count x 12. out_distance_gains: count. Either out pointer may be null.
// Returns whether any driver point is behind the listener.
bool     engine_steer(float listener_x, float listener_y, const EngineSpeakerGeom* speakers, size_t count,
                      float* out_matrices, float* out_distance_gains);
// control. The calibration sweep: 0.8 s, log 40 Hz..16 kHz (at most 0.45 x rate), peak 0.5.
// Returns the length needed, or 0 for an unusable rate (outside 8000..384000 Hz); writes only if capacity is at least that.
size_t   engine_sweep(float sample_rate, float* out, size_t capacity);
// control. false = rejected. Either out pointer may be null.
bool     engine_measure(const float* recording, size_t n, const float* sweep, size_t m,
                        float* out_delay_samples, float* out_level_db);
// control
void     engine_alignment(const float* latency_ms, const float* nudge_ms, size_t count, float* out_added_ms);
// control
void     engine_trims_db(const float* level_db, size_t count, float* out_trim_db);
// control. Per band (the 10 of engine_set_eq), the level in dB of the recorded sweep relative to the
// reference sweep at `rate`, the sweep starting `delay_samples` into `rec` (from engine_measure).
// valid10[b] = 0 where the band was not measured: outside the sweep (63 Hz..16 kHz at 48 kHz; never 31.5 Hz),
// above 0.45 x rate, or less than 10 dB above the noise before the sweep. All are 0 when `rec` holds
// under 60 ms before the sweep, or only digital silence there (no noise floor to check). Returns the number of
// valid bands; 0 and nothing written for a NULL pointer or n = 0.
uint32_t engine_band_response(const float* rec, uint32_t n, double rate, double delay_samples,
                              float* out_db10, uint8_t* valid10);
// control. db and valid: speakers x 10, as engine_band_response gives them. Writes speakers x 10 cut-only
// gains (-12..0 dB) for engine_set_eq, corrected for how the bands overlap. A band below 250 Hz more than 6 dB
// below the speaker's own 250 Hz..4 kHz level counts as bass it cannot play (gain 0, not in the common
// target); from 250 Hz up a deficit is matched.
// out_level_db: per speaker, its mean level over the bands it plays among 250 Hz..4 kHz (NaN if fewer than 2).
// out_loss_db: per speaker, the mean real cut of its gains over those same bands (<= 0).
// Level for engine_trims_db: level_db + loss_db with tone matching on, level_db with it off; where level_db
// is NaN, use engine_measure's level instead. Either of the last two pointers may be NULL. Nothing is
// written for a NULL db, valid or out_gains, 0 speakers, or more than 8.
void     engine_match_gains(const float* db, const uint8_t* valid, uint32_t speakers, float* out_gains,
                            float* out_level_db, float* out_loss_db);

#ifdef __cplusplus
}
#endif

#endif
