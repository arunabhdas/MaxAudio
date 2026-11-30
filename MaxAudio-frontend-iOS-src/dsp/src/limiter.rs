//! Channel-linked look-ahead brickwall limiter.
//!
//! The signal is delayed by `lookahead` samples. For every incoming frame we
//! compute the gain that frame needs to stay under the ceiling, take the
//! sliding minimum of that gain over the look-ahead window, apply an
//! instant-attack / exponential-release follower, and finally smooth it with a
//! moving average of the same length. Every value entering the average already
//! accounts for the frame that is about to leave the delay line, so the
//! averaged gain can never exceed what that frame needs: the output cannot
//! overshoot the ceiling, yet gain changes are ramped instead of stepped.
//!
//! All buffers are allocated in `new`; `process` never allocates.

pub struct Limiter {
    channels: usize,
    lookahead: usize,
    ceiling: f32,
    release_coef: f32,

    /// Interleaved delay line: `lookahead` frames of `channels` samples.
    delay: Vec<f32>,
    delay_pos: usize,

    /// Monotonic deque for the sliding minimum (window = lookahead + 1).
    dq_val: Vec<f32>,
    dq_idx: Vec<u64>,
    dq_head: usize,
    dq_len: usize,
    counter: u64,

    /// Release follower state.
    follower: f32,

    /// Moving average over `lookahead` gains.
    avg_buf: Vec<f32>,
    avg_pos: usize,
    avg_sum: f64,
}

impl Limiter {
    pub fn new(sample_rate: f64, channels: usize, lookahead_ms: f32, release_ms: f32) -> Limiter {
        let channels = channels.max(1);
        let lookahead = ((sample_rate * lookahead_ms.max(0.0) as f64 / 1000.0).round() as usize).max(1);
        let release_samples = (sample_rate * release_ms.max(1.0) as f64 / 1000.0).max(1.0);
        Limiter {
            channels,
            lookahead,
            ceiling: 1.0,
            release_coef: (1.0 - (-1.0 / release_samples).exp()) as f32,
            delay: vec![0.0; lookahead * channels],
            delay_pos: 0,
            dq_val: vec![1.0; lookahead + 2],
            dq_idx: vec![0; lookahead + 2],
            dq_head: 0,
            dq_len: 0,
            counter: 0,
            follower: 1.0,
            avg_buf: vec![1.0; lookahead],
            avg_pos: 0,
            avg_sum: lookahead as f64,
        }
    }

    pub fn latency(&self) -> usize {
        self.lookahead
    }

    pub fn set_ceiling(&mut self, ceiling: f32) {
        self.ceiling = ceiling.clamp(0.05, 1.0);
    }

    pub fn reset(&mut self) {
        self.delay.iter_mut().for_each(|s| *s = 0.0);
        self.delay_pos = 0;
        self.dq_head = 0;
        self.dq_len = 0;
        self.counter = 0;
        self.follower = 1.0;
        self.avg_buf.iter_mut().for_each(|g| *g = 1.0);
        self.avg_pos = 0;
        self.avg_sum = self.lookahead as f64;
    }

    #[inline(always)]
    fn sliding_min(&mut self, value: f32) -> f32 {
        let cap = self.dq_val.len();
        let window = (self.lookahead + 1) as u64;

        // Drop larger-or-equal values from the back: they can never be the minimum again.
        while self.dq_len > 0 {
            let back = (self.dq_head + self.dq_len - 1) % cap;
            if self.dq_val[back] >= value {
                self.dq_len -= 1;
            } else {
                break;
            }
        }
        let slot = (self.dq_head + self.dq_len) % cap;
        self.dq_val[slot] = value;
        self.dq_idx[slot] = self.counter;
        self.dq_len += 1;

        // Drop values that have left the window from the front.
        while self.dq_idx[self.dq_head] + window <= self.counter {
            self.dq_head = (self.dq_head + 1) % cap;
            self.dq_len -= 1;
        }
        self.counter += 1;
        self.dq_val[self.dq_head]
    }

    /// Processes one frame in place (`frame.len()` must equal the channel
    /// count). Returns the gain that was applied to the delayed frame.
    #[inline(always)]
    pub fn process(&mut self, frame: &mut [f32]) -> f32 {
        debug_assert_eq!(frame.len(), self.channels);

        let mut peak = 0f32;
        for s in frame.iter() {
            peak = peak.max(s.abs());
        }
        let needed = if peak > self.ceiling { self.ceiling / peak } else { 1.0 };

        let min_gain = self.sliding_min(needed);
        let released = self.follower + (1.0 - self.follower) * self.release_coef;
        self.follower = min_gain.min(released);

        // Moving average, re-summed once per lap so rounding error cannot build up.
        self.avg_sum += (self.follower - self.avg_buf[self.avg_pos]) as f64;
        self.avg_buf[self.avg_pos] = self.follower;
        self.avg_pos += 1;
        if self.avg_pos == self.lookahead {
            self.avg_pos = 0;
            self.avg_sum = self.avg_buf.iter().map(|g| *g as f64).sum();
        }
        let gain = ((self.avg_sum / self.lookahead as f64) as f32).clamp(0.0, 1.0);

        let base = self.delay_pos * self.channels;
        let ceiling = self.ceiling;
        for (c, s) in frame.iter_mut().enumerate() {
            let delayed = self.delay[base + c];
            self.delay[base + c] = *s;
            // The clamp only guards against floating-point rounding.
            *s = (delayed * gain).clamp(-ceiling, ceiling);
        }
        self.delay_pos += 1;
        if self.delay_pos == self.lookahead {
            self.delay_pos = 0;
        }
        gain
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Small deterministic generator so tests need no dependencies.
    struct Lcg(u64);
    impl Lcg {
        fn next(&mut self) -> f32 {
            self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            ((self.0 >> 40) as f32 / (1u64 << 24) as f32) * 2.0 - 1.0
        }
    }

    #[test]
    fn quiet_signal_is_only_delayed() {
        let mut lim = Limiter::new(48_000.0, 1, 5.0, 150.0);
        let latency = lim.latency();
        let input: Vec<f32> = (0..2_000).map(|i| ((i as f32) * 0.05).sin() * 0.5).collect();
        let mut out = Vec::new();
        for x in &input {
            let mut f = [*x];
            lim.process(&mut f);
            out.push(f[0]);
        }
        for i in latency..input.len() {
            assert!((out[i] - input[i - latency]).abs() < 1e-6);
        }
    }

    #[test]
    fn never_exceeds_ceiling_on_hot_noise_bursts() {
        let mut lim = Limiter::new(44_100.0, 2, 5.0, 150.0);
        lim.set_ceiling(0.89);
        let mut rng = Lcg(7);
        let mut max_out = 0f32;
        for i in 0..200_000 {
            // Alternate near-silence with bursts hundreds of times over full scale.
            let scale = if (i / 3_000) % 2 == 0 { 0.01 } else { 250.0 };
            let mut f = [rng.next() * scale, rng.next() * scale];
            lim.process(&mut f);
            max_out = max_out.max(f[0].abs()).max(f[1].abs());
        }
        assert!(max_out <= 0.89 + 1e-6, "peak {max_out}");
    }

    #[test]
    fn isolated_spike_is_caught_without_hard_clipping_neighbours() {
        let mut lim = Limiter::new(48_000.0, 1, 5.0, 150.0);
        let latency = lim.latency();
        let mut out = Vec::new();
        for i in 0..48_000 {
            let mut f = [if i == 1_000 { 8.0 } else { 0.25 }];
            lim.process(&mut f);
            out.push(f[0]);
        }
        let spike = out[1_000 + latency];
        assert!(spike <= 1.0 + 1e-6 && spike > 0.99, "spike {spike}");
        // Gain is already ramping down before the spike arrives...
        assert!(out[1_000 + latency - 10] < 0.25 - 1e-4);
        // ...is still recovering shortly afterwards (150 ms release)...
        assert!(out[3_999] < 0.2);
        // ...and is back to unity gain once the release has run its course.
        assert!((out[47_999] - 0.25).abs() < 1e-3);
    }

    #[test]
    fn channels_are_linked() {
        let mut lim = Limiter::new(48_000.0, 2, 2.0, 150.0);
        let latency = lim.latency();
        let mut last = [0f32; 2];
        for _ in 0..(latency * 4) {
            let mut f = [4.0, 0.5];
            lim.process(&mut f);
            last = f;
        }
        // Left needs 12 dB of reduction; right must receive the same gain.
        assert!((last[0] - 1.0).abs() < 1e-3);
        assert!((last[1] - 0.125).abs() < 1e-3);
    }
}
