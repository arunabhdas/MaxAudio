// C interface to the MaxAudio DSP core (implemented in Rust, see dsp/src/lib.rs).
//
// Signal chain: rumble high-pass -> 3-band EQ -> boost gain -> look-ahead limiter.
//
// Threading: one audio thread may call ma_dsp_process_*; the ma_dsp_set_* and
// ma_dsp_read_meters functions are safe to call from any other thread at the
// same time. Processing never locks and never allocates.

#ifndef MAXAUDIO_DSP_H
#define MAXAUDIO_DSP_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

typedef struct MaDsp MaDsp;

typedef struct MaMeters {
    /// Largest absolute input sample since the previous read (linear, 1.0 = full scale).
    float input_peak;
    /// Largest absolute output sample since the previous read (linear).
    float output_peak;
    /// Deepest limiter gain reduction since the previous read, in dB (>= 0).
    float gain_reduction_db;
} MaMeters;

/// Creates a processor. `channels` is clamped to 1...8. `lookahead_ms` sets the
/// limiter look-ahead, which is also the processing latency.
MaDsp *ma_dsp_create(double sample_rate, uint32_t channels, float lookahead_ms);
void ma_dsp_destroy(MaDsp *_Nullable dsp);

/// Clears filter and limiter memory. Must not run while a process call is in flight.
void ma_dsp_reset(const MaDsp *_Nullable dsp);

/// Boost in dB, clamped to -24...+48.
void ma_dsp_set_gain_db(const MaDsp *_Nullable dsp, float gain_db);
/// Low shelf (150 Hz), mid peak (2.5 kHz) and high shelf (6 kHz), each clamped to +/-12 dB.
void ma_dsp_set_eq_db(const MaDsp *_Nullable dsp, float low_db, float mid_db, float high_db);
/// Rumble filter corner frequency in Hz; 0 turns it off.
void ma_dsp_set_highpass_hz(const MaDsp *_Nullable dsp, float hz);
/// Limiter ceiling in dBFS, clamped to -24...0.
void ma_dsp_set_ceiling_db(const MaDsp *_Nullable dsp, float ceiling_db);
/// When bypassed the signal is only delayed by the look-ahead.
void ma_dsp_set_bypass(const MaDsp *_Nullable dsp, bool bypass);

uint32_t ma_dsp_latency_frames(const MaDsp *_Nullable dsp);
void ma_dsp_read_meters(const MaDsp *_Nullable dsp, MaMeters *_Nullable out);

/// Processes non-interleaved float audio in place.
void ma_dsp_process_planar(const MaDsp *_Nullable dsp,
                           float *_Nullable const *_Nullable channels,
                           uint32_t channel_count,
                           uint32_t frames);

/// Processes interleaved float audio in place.
void ma_dsp_process_interleaved(const MaDsp *_Nullable dsp,
                                float *_Nullable data,
                                uint32_t channel_count,
                                uint32_t frames);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif // MAXAUDIO_DSP_H
