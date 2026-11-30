//! Second-order IIR filters (RBJ Audio EQ Cookbook), transposed direct form II.

use core::f64::consts::PI;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Coeffs {
    pub b0: f32,
    pub b1: f32,
    pub b2: f32,
    pub a1: f32,
    pub a2: f32,
}

impl Coeffs {
    pub const IDENTITY: Coeffs = Coeffs { b0: 1.0, b1: 0.0, b2: 0.0, a1: 0.0, a2: 0.0 };

    fn normalized(b0: f64, b1: f64, b2: f64, a0: f64, a1: f64, a2: f64) -> Coeffs {
        Coeffs {
            b0: (b0 / a0) as f32,
            b1: (b1 / a0) as f32,
            b2: (b2 / a0) as f32,
            a1: (a1 / a0) as f32,
            a2: (a2 / a0) as f32,
        }
    }

    /// Keeps the centre frequency inside the range where the filter is stable.
    fn omega(sample_rate: f64, freq: f64) -> (f64, f64) {
        let freq = freq.clamp(10.0, sample_rate * 0.45);
        (2.0 * PI * freq / sample_rate).sin_cos()
    }

    pub fn high_pass(sample_rate: f64, freq: f64, q: f64) -> Coeffs {
        let (sin, cos) = Self::omega(sample_rate, freq);
        let alpha = sin / (2.0 * q);
        Self::normalized(
            (1.0 + cos) / 2.0,
            -(1.0 + cos),
            (1.0 + cos) / 2.0,
            1.0 + alpha,
            -2.0 * cos,
            1.0 - alpha,
        )
    }

    pub fn peaking(sample_rate: f64, freq: f64, q: f64, gain_db: f64) -> Coeffs {
        let (sin, cos) = Self::omega(sample_rate, freq);
        let a = 10f64.powf(gain_db / 40.0);
        let alpha = sin / (2.0 * q);
        Self::normalized(
            1.0 + alpha * a,
            -2.0 * cos,
            1.0 - alpha * a,
            1.0 + alpha / a,
            -2.0 * cos,
            1.0 - alpha / a,
        )
    }

    /// Low shelf with shelf slope S = 1.
    pub fn low_shelf(sample_rate: f64, freq: f64, gain_db: f64) -> Coeffs {
        let (sin, cos) = Self::omega(sample_rate, freq);
        let a = 10f64.powf(gain_db / 40.0);
        let alpha = sin / 2.0 * 2f64.sqrt();
        let t = 2.0 * a.sqrt() * alpha;
        Self::normalized(
            a * ((a + 1.0) - (a - 1.0) * cos + t),
            2.0 * a * ((a - 1.0) - (a + 1.0) * cos),
            a * ((a + 1.0) - (a - 1.0) * cos - t),
            (a + 1.0) + (a - 1.0) * cos + t,
            -2.0 * ((a - 1.0) + (a + 1.0) * cos),
            (a + 1.0) + (a - 1.0) * cos - t,
        )
    }

    /// High shelf with shelf slope S = 1.
    pub fn high_shelf(sample_rate: f64, freq: f64, gain_db: f64) -> Coeffs {
        let (sin, cos) = Self::omega(sample_rate, freq);
        let a = 10f64.powf(gain_db / 40.0);
        let alpha = sin / 2.0 * 2f64.sqrt();
        let t = 2.0 * a.sqrt() * alpha;
        Self::normalized(
            a * ((a + 1.0) + (a - 1.0) * cos + t),
            -2.0 * a * ((a - 1.0) + (a + 1.0) * cos),
            a * ((a + 1.0) + (a - 1.0) * cos - t),
            (a + 1.0) - (a - 1.0) * cos + t,
            2.0 * ((a - 1.0) - (a + 1.0) * cos),
            (a + 1.0) - (a - 1.0) * cos - t,
        )
    }
}

#[derive(Clone, Copy, Default)]
pub struct State {
    z1: f32,
    z2: f32,
}

impl State {
    #[inline(always)]
    pub fn process(&mut self, c: &Coeffs, x: f32) -> f32 {
        let y = c.b0 * x + self.z1;
        self.z1 = c.b1 * x - c.a1 * y + self.z2;
        self.z2 = c.b2 * x - c.a2 * y;
        y
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rms_through(c: Coeffs, sample_rate: f64, freq: f64) -> f32 {
        let mut s = State::default();
        let n = sample_rate as usize;
        let mut sum = 0f64;
        for i in 0..n {
            let x = (2.0 * PI * freq * i as f64 / sample_rate).sin() as f32;
            let y = s.process(&c, x);
            if i >= n / 2 {
                sum += (y as f64) * (y as f64);
            }
        }
        (sum / (n / 2) as f64).sqrt() as f32
    }

    const SINE_RMS: f32 = core::f32::consts::FRAC_1_SQRT_2;

    #[test]
    fn identity_passes_signal_unchanged() {
        let rms = rms_through(Coeffs::IDENTITY, 48_000.0, 1_000.0);
        assert!((rms - SINE_RMS).abs() < 1e-3);
    }

    #[test]
    fn high_pass_removes_rumble_and_keeps_speech() {
        let c = Coeffs::high_pass(48_000.0, 120.0, 0.707);
        assert!(rms_through(c, 48_000.0, 20.0) < SINE_RMS * 0.05);
        assert!((rms_through(c, 48_000.0, 1_000.0) - SINE_RMS).abs() < 0.01);
    }

    #[test]
    fn peaking_boosts_centre_by_requested_gain() {
        let c = Coeffs::peaking(48_000.0, 2_500.0, 0.9, 6.0);
        let gain_db = 20.0 * (rms_through(c, 48_000.0, 2_500.0) / SINE_RMS).log10();
        assert!((gain_db - 6.0).abs() < 0.2, "got {gain_db}");
    }

    #[test]
    fn shelves_reach_requested_gain_in_their_band() {
        let low = Coeffs::low_shelf(48_000.0, 150.0, 9.0);
        let low_db = 20.0 * (rms_through(low, 48_000.0, 30.0) / SINE_RMS).log10();
        assert!((low_db - 9.0).abs() < 0.5, "got {low_db}");

        let high = Coeffs::high_shelf(48_000.0, 6_000.0, -9.0);
        let high_db = 20.0 * (rms_through(high, 48_000.0, 18_000.0) / SINE_RMS).log10();
        assert!((high_db + 9.0).abs() < 0.5, "got {high_db}");
    }
}
