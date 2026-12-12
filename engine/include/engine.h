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
// control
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
// control. Returns the length needed, or 0 for an unusable rate (outside 8000..384000 Hz); writes only if capacity is at least that.
size_t   engine_sweep(float sample_rate, float* out, size_t capacity);
// control. false = rejected. Either out pointer may be null.
bool     engine_measure(const float* recording, size_t n, const float* sweep, size_t m,
                        float* out_delay_samples, float* out_level_db);
// control
void     engine_alignment(const float* latency_ms, const float* nudge_ms, size_t count, float* out_added_ms);
// control
void     engine_trims_db(const float* level_db, size_t count, float* out_trim_db);

#ifdef __cplusplus
}
#endif

#endif
