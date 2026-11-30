//! MaxAudio DSP core.
//!
//! Signal chain per frame:
//!   rumble high-pass -> 3-band EQ -> smoothed boost gain -> look-ahead limiter
//!
//! Threading model: one audio thread calls `ma_dsp_process_*`; any other
//! thread may call the `ma_dsp_set_*` and `ma_dsp_read_meters` functions at
//! any time. Parameters and meters cross threads through atomics only, so the
//! audio thread never locks and never allocates.

mod biquad;
mod limiter;

use biquad::{Coeffs, State as Biquad};
use core::cell::UnsafeCell;
use core::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use limiter::Limiter;

pub const MAX_CHANNELS: usize = 8;
pub const MIN_GAIN_DB: f32 = -24.0;
pub const MAX_GAIN_DB: f32 = 48.0;
pub const MAX_EQ_DB: f32 = 12.0;

const EQ_LOW_HZ: f64 = 150.0;
const EQ_MID_HZ: f64 = 2_500.0;
const EQ_MID_Q: f64 = 0.9;
const EQ_HIGH_HZ: f64 = 6_000.0;
const HIGHPASS_Q: f64 = 0.707;
const GAIN_SMOOTHING_MS: f64 = 20.0;
const LIMITER_RELEASE_MS: f32 = 150.0;

struct AtomicF32(AtomicU32);

impl AtomicF32 {
    fn new(v: f32) -> Self {
        AtomicF32(AtomicU32::new(v.to_bits()))
    }
    fn get(&self) -> f32 {
        f32::from_bits(self.0.load(Ordering::Relaxed))
    }
    fn set(&self, v: f32) {
        self.0.store(v.to_bits(), Ordering::Relaxed)
    }
}

struct Params {
    gain_db: AtomicF32,
    eq_low_db: AtomicF32,
    eq_mid_db: AtomicF32,
    eq_high_db: AtomicF32,
    /// 0 disables the high-pass.
    highpass_hz: AtomicF32,
    ceiling_db: AtomicF32,
    bypass: AtomicBool,
}

/// Peak meters accumulate between reads; reading resets them. For
/// non-negative floats the IEEE-754 bit pattern orders the same way as the
/// value, so `fetch_max` / `fetch_min` on the raw bits is exact.
struct Meters {
    input_peak: AtomicU32,
    output_peak: AtomicU32,
    min_gain: AtomicU32,
}

#[derive(Clone, Copy, Default)]
struct ChannelFilters {
    highpass: Biquad,
    low: Biquad,
    mid: Biquad,
    high: Biquad,
}

struct State {
    sample_rate: f64,
    channels: usize,
    filters: [ChannelFilters; MAX_CHANNELS],
    highpass_c: Coeffs,
    low_c: Coeffs,
    mid_c: Coeffs,
    high_c: Coeffs,
    highpass_on: bool,
    eq_on: bool,
    /// Parameter values the coefficients were last computed from.
    applied_eq: [f32; 3],
    applied_highpass_hz: f32,
    gain: f32,
    gain_coef: f32,
    limiter: Limiter,
    frame: [f32; MAX_CHANNELS],
}

pub struct MaDsp {
    params: Params,
    meters: Meters,
    state: UnsafeCell<State>,
}

// SAFETY: `state` is only touched by the single audio thread (and by `reset`,
// which the caller must not run concurrently with processing). Everything
// else is atomic.
unsafe impl Sync for MaDsp {}
unsafe impl Send for MaDsp {}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct MaMeters {
    /// Largest absolute input sample since the previous read (linear).
    pub input_peak: f32,
    /// Largest absolute output sample since the previous read (linear).
    pub output_peak: f32,
    /// Deepest limiter gain reduction since the previous read, in dB (>= 0).
    pub gain_reduction_db: f32,
}

#[inline]
fn db_to_linear(db: f32) -> f32 {
    10f32.powf(db / 20.0)
}

impl MaDsp {
    pub fn new(sample_rate: f64, channels: usize, lookahead_ms: f32) -> MaDsp {
        let sample_rate = if sample_rate.is_finite() && sample_rate >= 8_000.0 { sample_rate } else { 48_000.0 };
        let channels = channels.clamp(1, MAX_CHANNELS);
        let smoothing_samples = sample_rate * GAIN_SMOOTHING_MS / 1000.0;
        MaDsp {
            params: Params {
                gain_db: AtomicF32::new(0.0),
                eq_low_db: AtomicF32::new(0.0),
                eq_mid_db: AtomicF32::new(0.0),
                eq_high_db: AtomicF32::new(0.0),
                highpass_hz: AtomicF32::new(0.0),
                ceiling_db: AtomicF32::new(-1.0),
                bypass: AtomicBool::new(false),
            },
            meters: Meters {
                input_peak: AtomicU32::new(0f32.to_bits()),
                output_peak: AtomicU32::new(0f32.to_bits()),
                min_gain: AtomicU32::new(1f32.to_bits()),
            },
            state: UnsafeCell::new(State {
                sample_rate,
                channels,
                filters: [ChannelFilters::default(); MAX_CHANNELS],
                highpass_c: Coeffs::IDENTITY,
                low_c: Coeffs::IDENTITY,
                mid_c: Coeffs::IDENTITY,
                high_c: Coeffs::IDENTITY,
                highpass_on: false,
                eq_on: false,
                applied_eq: [f32::NAN; 3],
                applied_highpass_hz: f32::NAN,
                gain: 1.0,
                gain_coef: (1.0 - (-1.0 / smoothing_samples).exp()) as f32,
                limiter: Limiter::new(sample_rate, channels, lookahead_ms, LIMITER_RELEASE_MS),
                frame: [0.0; MAX_CHANNELS],
            }),
        }
    }

    pub fn set_gain_db(&self, db: f32) {
        if db.is_finite() {
            self.params.gain_db.set(db.clamp(MIN_GAIN_DB, MAX_GAIN_DB));
        }
    }

    pub fn set_eq_db(&self, low: f32, mid: f32, high: f32) {
        let clamp = |v: f32| if v.is_finite() { v.clamp(-MAX_EQ_DB, MAX_EQ_DB) } else { 0.0 };
        self.params.eq_low_db.set(clamp(low));
        self.params.eq_mid_db.set(clamp(mid));
        self.params.eq_high_db.set(clamp(high));
    }

    pub fn set_highpass_hz(&self, hz: f32) {
        self.params.highpass_hz.set(if hz.is_finite() && hz > 0.0 { hz.clamp(20.0, 1_000.0) } else { 0.0 });
    }

    pub fn set_ceiling_db(&self, db: f32) {
        if db.is_finite() {
            self.params.ceiling_db.set(db.clamp(-24.0, 0.0));
        }
    }

    pub fn set_bypass(&self, bypass: bool) {
        self.params.bypass.store(bypass, Ordering::Relaxed);
    }

    pub fn latency_frames(&self) -> usize {
        // SAFETY: `lookahead` is immutable after construction.
        unsafe { (*self.state.get()).limiter.latency() }
    }

    pub fn channels(&self) -> usize {
        // SAFETY: `channels` is immutable after construction.
        unsafe { (*self.state.get()).channels }
    }

    pub fn read_meters(&self) -> MaMeters {
        let input_peak = f32::from_bits(self.meters.input_peak.swap(0f32.to_bits(), Ordering::Relaxed));
        let output_peak = f32::from_bits(self.meters.output_peak.swap(0f32.to_bits(), Ordering::Relaxed));
        let min_gain = f32::from_bits(self.meters.min_gain.swap(1f32.to_bits(), Ordering::Relaxed));
        MaMeters {
            input_peak,
            output_peak,
            gain_reduction_db: if min_gain > 0.0 { (-20.0 * min_gain.log10()).max(0.0) } else { 120.0 },
        }
    }

    /// Clears filter and limiter memory.
    ///
    /// # Safety
    /// Must not run concurrently with a `process_*` call.
    pub unsafe fn reset(&self) {
        let st = &mut *self.state.get();
        st.filters = [ChannelFilters::default(); MAX_CHANNELS];
        st.gain = if self.params.bypass.load(Ordering::Relaxed) { 1.0 } else { db_to_linear(self.params.gain_db.get()) };
        st.limiter.reset();
    }

    /// Recomputes filter coefficients if a parameter changed since the last block.
    fn refresh(&self, st: &mut State, bypass: bool) {
        let eq = [self.params.eq_low_db.get(), self.params.eq_mid_db.get(), self.params.eq_high_db.get()];
        if eq != st.applied_eq {
            st.applied_eq = eq;
            st.low_c = Coeffs::low_shelf(st.sample_rate, EQ_LOW_HZ, eq[0] as f64);
            st.mid_c = Coeffs::peaking(st.sample_rate, EQ_MID_HZ, EQ_MID_Q, eq[1] as f64);
            st.high_c = Coeffs::high_shelf(st.sample_rate, EQ_HIGH_HZ, eq[2] as f64);
        }
        let hz = self.params.highpass_hz.get();
        if hz != st.applied_highpass_hz {
            st.applied_highpass_hz = hz;
            st.highpass_c = if hz > 0.0 { Coeffs::high_pass(st.sample_rate, hz as f64, HIGHPASS_Q) } else { Coeffs::IDENTITY };
        }
        st.eq_on = !bypass && eq.iter().any(|g| g.abs() > 0.01);
        st.highpass_on = !bypass && hz > 0.0;
    }

    /// # Safety
    /// `sample(channel, frame)` must return a valid, writable pointer for every
    /// `channel < channel_count` and `frame < frames`, and only one thread may
    /// call this at a time.
    #[inline(always)]
    unsafe fn process_with(&self, channel_count: usize, frames: usize, sample: impl Fn(usize, usize) -> *mut f32) {
        let st = &mut *self.state.get();
        let n = channel_count.min(st.channels);
        if n == 0 || frames == 0 {
            return;
        }
        // The limiter is built for `st.channels`; unused slots stay at zero.
        let width = st.channels;

        let bypass = self.params.bypass.load(Ordering::Relaxed);
        self.refresh(st, bypass);
        let target_gain = if bypass { 1.0 } else { db_to_linear(self.params.gain_db.get()) };
        st.limiter.set_ceiling(db_to_linear(self.params.ceiling_db.get()));

        let mut input_peak = 0f32;
        let mut output_peak = 0f32;
        let mut min_gain = 1f32;

        for i in 0..frames {
            st.gain += (target_gain - st.gain) * st.gain_coef;
            for c in 0..n {
                let mut x = *sample(c, i);
                if !x.is_finite() {
                    x = 0.0;
                }
                input_peak = input_peak.max(x.abs());
                let f = &mut st.filters[c];
                if st.highpass_on {
                    x = f.highpass.process(&st.highpass_c, x);
                }
                if st.eq_on {
                    x = f.low.process(&st.low_c, x);
                    x = f.mid.process(&st.mid_c, x);
                    x = f.high.process(&st.high_c, x);
                }
                st.frame[c] = x * st.gain;
            }
            let applied = st.limiter.process(&mut st.frame[..width]);
            min_gain = min_gain.min(applied);
            for c in 0..n {
                let y = st.frame[c];
                output_peak = output_peak.max(y.abs());
                *sample(c, i) = y;
            }
        }

        self.meters.input_peak.fetch_max(input_peak.to_bits(), Ordering::Relaxed);
        self.meters.output_peak.fetch_max(output_peak.to_bits(), Ordering::Relaxed);
        self.meters.min_gain.fetch_min(min_gain.max(0.0).to_bits(), Ordering::Relaxed);
    }

    /// Processes non-interleaved audio in place.
    ///
    /// # Safety
    /// Every slice-like pointer in `channels` must be valid for `frames` samples.
    pub unsafe fn process_planar(&self, channels: &[*mut f32], frames: usize) {
        self.process_with(channels.len(), frames, |c, i| channels[c].add(i));
    }

    /// Processes interleaved audio in place.
    pub fn process_interleaved(&self, data: &mut [f32], channel_count: usize) {
        if channel_count == 0 {
            return;
        }
        let frames = data.len() / channel_count;
        let ptr = data.as_mut_ptr();
        // SAFETY: indices stay inside `data` because frames * channel_count <= len.
        unsafe { self.process_with(channel_count, frames, |c, i| ptr.add(i * channel_count + c)) }
    }
}

// ---------------------------------------------------------------------------
// C ABI (see include/maxaudio_dsp.h)
// ---------------------------------------------------------------------------

#[no_mangle]
pub extern "C" fn ma_dsp_create(sample_rate: f64, channels: u32, lookahead_ms: f32) -> *mut MaDsp {
    Box::into_raw(Box::new(MaDsp::new(sample_rate, channels as usize, lookahead_ms)))
}

/// # Safety
/// `dsp` must come from `ma_dsp_create` and must not be used afterwards.
#[no_mangle]
pub unsafe extern "C" fn ma_dsp_destroy(dsp: *mut MaDsp) {
    if !dsp.is_null() {
        drop(Box::from_raw(dsp));
    }
}

/// # Safety
/// `dsp` must be a live handle and no `ma_dsp_process_*` call may be running.
#[no_mangle]
pub unsafe extern "C" fn ma_dsp_reset(dsp: *const MaDsp) {
    if let Some(dsp) = dsp.as_ref() {
        dsp.reset();
    }
}

/// # Safety
/// `dsp` must be a live handle or null.
#[no_mangle]
pub unsafe extern "C" fn ma_dsp_set_gain_db(dsp: *const MaDsp, gain_db: f32) {
    if let Some(dsp) = dsp.as_ref() {
        dsp.set_gain_db(gain_db);
    }
}

/// # Safety
/// `dsp` must be a live handle or null.
#[no_mangle]
pub unsafe extern "C" fn ma_dsp_set_eq_db(dsp: *const MaDsp, low_db: f32, mid_db: f32, high_db: f32) {
    if let Some(dsp) = dsp.as_ref() {
        dsp.set_eq_db(low_db, mid_db, high_db);
    }
}

/// # Safety
/// `dsp` must be a live handle or null.
#[no_mangle]
pub unsafe extern "C" fn ma_dsp_set_highpass_hz(dsp: *const MaDsp, hz: f32) {
    if let Some(dsp) = dsp.as_ref() {
        dsp.set_highpass_hz(hz);
    }
}

/// # Safety
/// `dsp` must be a live handle or null.
#[no_mangle]
pub unsafe extern "C" fn ma_dsp_set_ceiling_db(dsp: *const MaDsp, ceiling_db: f32) {
    if let Some(dsp) = dsp.as_ref() {
        dsp.set_ceiling_db(ceiling_db);
    }
}

/// # Safety
/// `dsp` must be a live handle or null.
#[no_mangle]
pub unsafe extern "C" fn ma_dsp_set_bypass(dsp: *const MaDsp, bypass: bool) {
    if let Some(dsp) = dsp.as_ref() {
        dsp.set_bypass(bypass);
    }
}

/// # Safety
/// `dsp` must be a live handle or null.
#[no_mangle]
pub unsafe extern "C" fn ma_dsp_latency_frames(dsp: *const MaDsp) -> u32 {
    dsp.as_ref().map_or(0, |d| d.latency_frames() as u32)
}

/// # Safety
/// `dsp` must be a live handle or null; `out` must be writable or null.
#[no_mangle]
pub unsafe extern "C" fn ma_dsp_read_meters(dsp: *const MaDsp, out: *mut MaMeters) {
    if let (Some(dsp), Some(out)) = (dsp.as_ref(), out.as_mut()) {
        *out = dsp.read_meters();
    }
}

/// # Safety
/// `channels` must point to `channel_count` pointers, each valid for `frames`
/// writable samples. Only one thread may process a given handle at a time.
#[no_mangle]
pub unsafe extern "C" fn ma_dsp_process_planar(dsp: *const MaDsp, channels: *const *mut f32, channel_count: u32, frames: u32) {
    let Some(dsp) = dsp.as_ref() else { return };
    if channels.is_null() {
        return;
    }
    let count = (channel_count as usize).min(MAX_CHANNELS);
    let slice = core::slice::from_raw_parts(channels, count);
    if slice.iter().any(|p| p.is_null()) {
        return;
    }
    dsp.process_planar(slice, frames as usize);
}

/// # Safety
/// `data` must be valid for `frames * channel_count` writable samples. Only
/// one thread may process a given handle at a time.
#[no_mangle]
pub unsafe extern "C" fn ma_dsp_process_interleaved(dsp: *const MaDsp, data: *mut f32, channel_count: u32, frames: u32) {
    let Some(dsp) = dsp.as_ref() else { return };
    if data.is_null() || channel_count == 0 {
        return;
    }
    let slice = core::slice::from_raw_parts_mut(data, frames as usize * channel_count as usize);
    dsp.process_interleaved(slice, channel_count as usize);
}

#[cfg(test)]
mod tests {
    use super::*;
    use core::f32::consts::PI;

    fn sine(freq: f32, amplitude: f32, sample_rate: f32, frames: usize) -> Vec<f32> {
        (0..frames).map(|i| (2.0 * PI * freq * i as f32 / sample_rate).sin() * amplitude).collect()
    }

    fn rms(x: &[f32]) -> f32 {
        (x.iter().map(|s| (*s as f64) * (*s as f64)).sum::<f64>() / x.len() as f64).sqrt() as f32
    }

    fn peak(x: &[f32]) -> f32 {
        x.iter().fold(0f32, |m, s| m.max(s.abs()))
    }

    #[test]
    fn boost_raises_a_quiet_signal_by_the_requested_amount() {
        let dsp = MaDsp::new(48_000.0, 1, 5.0);
        dsp.set_gain_db(30.0);
        let mut buf = sine(440.0, 0.001, 48_000.0, 48_000);
        dsp.process_interleaved(&mut buf, 1);
        let out_rms = rms(&buf[24_000..]);
        let expected = 0.001 * db_to_linear(30.0) / 2f32.sqrt();
        assert!((20.0 * (out_rms / expected).log10()).abs() < 0.1, "rms {out_rms} vs {expected}");
    }

    #[test]
    fn maximum_boost_on_a_loud_signal_stays_under_the_ceiling() {
        let dsp = MaDsp::new(44_100.0, 2, 5.0);
        dsp.set_gain_db(MAX_GAIN_DB);
        dsp.set_ceiling_db(-1.0);
        let mono = sine(220.0, 0.9, 44_100.0, 44_100);
        let mut buf: Vec<f32> = mono.iter().flat_map(|s| [*s, -*s * 0.5]).collect();
        dsp.process_interleaved(&mut buf, 2);
        assert!(peak(&buf) <= db_to_linear(-1.0) + 1e-6, "peak {}", peak(&buf));
        let meters = dsp.read_meters();
        assert!(meters.gain_reduction_db > 40.0, "gr {}", meters.gain_reduction_db);
        assert!(meters.output_peak <= db_to_linear(-1.0) + 1e-6);
        assert!((meters.input_peak - 0.9).abs() < 0.01);
    }

    #[test]
    fn meters_reset_after_being_read() {
        let dsp = MaDsp::new(48_000.0, 1, 5.0);
        let mut buf = sine(440.0, 0.5, 48_000.0, 4_800);
        dsp.process_interleaved(&mut buf, 1);
        assert!(dsp.read_meters().input_peak > 0.4);
        let second = dsp.read_meters();
        assert_eq!(second.input_peak, 0.0);
        assert_eq!(second.gain_reduction_db, 0.0);
    }

    #[test]
    fn bypass_only_delays_the_signal() {
        let dsp = MaDsp::new(48_000.0, 1, 5.0);
        dsp.set_gain_db(24.0);
        dsp.set_eq_db(6.0, -6.0, 6.0);
        dsp.set_highpass_hz(120.0);
        dsp.set_bypass(true);
        let input = sine(440.0, 0.25, 48_000.0, 9_600);
        let mut buf = input.clone();
        dsp.process_interleaved(&mut buf, 1);
        let latency = dsp.latency_frames();
        assert_eq!(latency, 240);
        for i in latency..input.len() {
            assert!((buf[i] - input[i - latency]).abs() < 1e-6);
        }
    }

    #[test]
    fn planar_and_interleaved_paths_agree() {
        let left = sine(300.0, 0.2, 48_000.0, 4_096);
        let right = sine(1_700.0, 0.05, 48_000.0, 4_096);

        let a = MaDsp::new(48_000.0, 2, 3.0);
        a.set_gain_db(18.0);
        a.set_eq_db(3.0, 4.0, -2.0);
        let mut interleaved: Vec<f32> = left.iter().zip(&right).flat_map(|(l, r)| [*l, *r]).collect();
        a.process_interleaved(&mut interleaved, 2);

        let b = MaDsp::new(48_000.0, 2, 3.0);
        b.set_gain_db(18.0);
        b.set_eq_db(3.0, 4.0, -2.0);
        let (mut l, mut r) = (left.clone(), right.clone());
        // Split into uneven blocks to prove block size does not matter.
        let mut offset = 0;
        for block in [1usize, 63, 512, 7, 3_513] {
            let ptrs = [unsafe { l.as_mut_ptr().add(offset) }, unsafe { r.as_mut_ptr().add(offset) }];
            unsafe { b.process_planar(&ptrs, block) };
            offset += block;
        }
        assert_eq!(offset, 4_096);
        for i in 0..4_096 {
            assert_eq!(interleaved[i * 2], l[i]);
            assert_eq!(interleaved[i * 2 + 1], r[i]);
        }
    }

    #[test]
    fn extra_channels_beyond_the_configured_count_are_left_untouched() {
        let dsp = MaDsp::new(48_000.0, 1, 5.0);
        dsp.set_gain_db(12.0);
        let mut buf = vec![0.1f32; 2 * 1_000];
        dsp.process_interleaved(&mut buf, 2);
        assert!(buf.iter().skip(1).step_by(2).all(|s| *s == 0.1));
    }

    #[test]
    fn non_finite_input_does_not_poison_the_output() {
        let dsp = MaDsp::new(48_000.0, 1, 5.0);
        dsp.set_gain_db(20.0);
        dsp.set_eq_db(6.0, 6.0, 6.0);
        let mut buf = sine(440.0, 0.01, 48_000.0, 4_800);
        buf[100] = f32::NAN;
        buf[200] = f32::INFINITY;
        dsp.process_interleaved(&mut buf, 1);
        assert!(buf.iter().all(|s| s.is_finite()));
    }

    #[test]
    fn c_api_round_trip() {
        unsafe {
            let dsp = ma_dsp_create(48_000.0, 2, 5.0);
            assert!(!dsp.is_null());
            ma_dsp_set_gain_db(dsp, 200.0); // clamped to MAX_GAIN_DB
            ma_dsp_set_ceiling_db(dsp, -3.0);
            assert_eq!(ma_dsp_latency_frames(dsp), 240);
            let mut data = vec![0.5f32; 2 * 4_800];
            ma_dsp_process_interleaved(dsp, data.as_mut_ptr(), 2, 4_800);
            assert!(peak(&data) <= db_to_linear(-3.0) + 1e-6);
            let mut meters = MaMeters::default();
            ma_dsp_read_meters(dsp, &mut meters);
            assert!(meters.gain_reduction_db > 30.0);
            ma_dsp_reset(dsp);
            // Null handles and buffers are ignored rather than crashing.
            ma_dsp_process_interleaved(core::ptr::null(), data.as_mut_ptr(), 2, 10);
            ma_dsp_process_planar(dsp, core::ptr::null(), 2, 10);
            ma_dsp_destroy(dsp);
        }
    }
}
