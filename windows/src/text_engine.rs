//! Platform-independent text reveal, smooth position interpolation,
//! ghost crossfade, and 4-letter neon purple gradient state.

pub const LEFT_INDICATOR_SPACE: f32 = 40.0;
pub const RIGHT_PADDING: f32 = 16.0;
pub const TOP_PADDING: f32 = 10.0;
pub const BOTTOM_PADDING: f32 = 10.0;
pub const SINGLE_LINE_HEIGHT: f32 = 40.0;
pub const LINE_HEIGHT: f32 = 22.0;
pub const EMPTY_MIN_WIDTH: f32 = 86.0;
pub const MAX_BAR_WIDTH: f32 = 520.0;
pub const CORNER_RADIUS: f32 = 20.0;
pub const TRAIL_LENGTH: usize = 4;

#[derive(Clone, Debug)]
pub struct StyledChar {
    pub ch: char,
    pub born_at: f64,
    pub smooth_x: Option<f32>,
    pub smooth_y: Option<f32>,
}

#[derive(Clone, Debug)]
pub struct FadingChar {
    pub ch: char,
    pub x: f32,
    pub y: f32,
    pub faded_at: f64,
}

#[derive(Clone, Copy, Debug)]
pub struct Rgba {
    pub r: f32,
    pub g: f32,
    pub b: f32,
    pub a: f32,
}

pub struct GlassTextState {
    pub displayed: Vec<StyledChar>,
    pub target: Vec<char>,
    pub fading: Vec<FadingChar>,
    pub reveal_accumulator: f64,
    pub last_change_time: f64,
    pub audio_level: f32,
    pub smooth_audio_level: f32,
    pub current_scroll_y: f32,
    pub dirty_layout: bool,
}

impl GlassTextState {
    pub fn new() -> Self {
        Self {
            displayed: Vec::new(),
            target: Vec::new(),
            fading: Vec::new(),
            reveal_accumulator: 0.0,
            last_change_time: 0.0,
            audio_level: 0.0,
            smooth_audio_level: 0.0,
            current_scroll_y: 0.0,
            dirty_layout: true,
        }
    }

    pub fn reset(&mut self) {
        self.displayed.clear();
        self.target.clear();
        self.fading.clear();
        self.reveal_accumulator = 0.0;
        self.last_change_time = 0.0;
        self.current_scroll_y = 0.0;
        self.dirty_layout = true;
    }

    pub fn set_audio_level(&mut self, level: f32) {
        self.audio_level = level.clamp(0.0, 1.0);
    }

    pub fn update_target_text(&mut self, text: &str, now: f64) {
        let next: Vec<char> = text.chars().collect();
        if next == self.target {
            return;
        }
        self.target = next;

        let limit = self.displayed.len().min(self.target.len());
        let mut common = 0;
        while common < limit && self.displayed[common].ch == self.target[common] {
            common += 1;
        }

        if common < self.displayed.len() {
            for old in &self.displayed[common..] {
                if let (Some(x), Some(y)) = (old.smooth_x, old.smooth_y) {
                    self.fading.push(FadingChar {
                        ch: old.ch,
                        x,
                        y,
                        faded_at: now,
                    });
                }
            }
            if self.fading.len() > 48 {
                let excess = self.fading.len() - 48;
                self.fading.drain(0..excess);
            }
            self.displayed.truncate(common);
            self.last_change_time = now;
            self.dirty_layout = true;
        }
    }

    /// Advances smooth letter-by-letter reveal, audio smoothing, and ghost cleanup.
    pub fn tick(&mut self, now: f64, dt: f64) {
        let audio_factor = (dt * 14.0).min(1.0) as f32;
        self.smooth_audio_level += (self.audio_level - self.smooth_audio_level) * audio_factor;
        self.audio_level *= (1.0 - dt * 5.0).max(0.0) as f32;

        self.fading.retain(|g| now - g.faded_at <= 0.13);

        if self.displayed.len() < self.target.len() {
            let backlog = self.target.len() - self.displayed.len();
            let char_interval = if backlog > 24 {
                0.008
            } else if backlog > 10 {
                0.013
            } else {
                0.020
            };
            let max_per_frame = if backlog > 28 {
                3
            } else if backlog > 14 {
                2
            } else {
                1
            };

            self.reveal_accumulator += dt;
            let mut added_this_frame = 0;
            while self.reveal_accumulator >= char_interval
                && self.displayed.len() < self.target.len()
                && added_this_frame < max_per_frame
            {
                self.reveal_accumulator -= char_interval;
                let ch = self.target[self.displayed.len()];
                let stagger = (added_this_frame as f64) * 0.006;
                self.displayed.push(StyledChar {
                    ch,
                    born_at: now + stagger,
                    smooth_x: None,
                    smooth_y: None,
                });
                self.last_change_time = now;
                self.dirty_layout = true;
                added_this_frame += 1;
            }
            if self.displayed.len() >= self.target.len() {
                self.reveal_accumulator = 0.0;
            }
        } else {
            self.reveal_accumulator = 0.0;
        }
    }

    pub fn displayed_string(&self) -> String {
        self.displayed.iter().map(|c| c.ch).collect()
    }
}

pub fn smooth_decay(age: f64, hold: f64, fade: f64) -> f32 {
    if age <= hold {
        return 1.0;
    }
    let t = ((age - hold) / fade.max(0.001)).clamp(0.0, 1.0);
    let eased = 1.0 - (1.0 - t).powi(3);
    (1.0 - eased) as f32
}

/// Multi-stop neon purple gradient matching the macOS Liquid Glass bar:
/// base text -> deep violet (#7C3AED) -> electric purple (#A855F7)
/// -> neon purple-magenta (#DB47F5) -> bright neon lavender (#F2ADFF).
pub fn interpolate_neon_purple(raw_t: f32, base: Rgba) -> Rgba {
    let t = raw_t.clamp(0.0, 1.0);
    let stops: [(f32, (f32, f32, f32)); 5] = [
        (0.00, (base.r, base.g, base.b)),
        (0.24, (0.49, 0.23, 0.93)),
        (0.56, (0.68, 0.33, 0.99)),
        (0.82, (0.86, 0.28, 0.96)),
        (1.00, (0.95, 0.68, 1.00)),
    ];

    for i in 0..(stops.len() - 1) {
        let (t0, c0) = stops[i];
        let (t1, c1) = stops[i + 1];
        if t <= t1 {
            let local = (t - t0) / (t1 - t0).max(0.0001);
            return Rgba {
                r: c0.0 + (c1.0 - c0.0) * local,
                g: c0.1 + (c1.1 - c0.1) * local,
                b: c0.2 + (c1.2 - c0.2) * local,
                a: 1.0,
            };
        }
    }
    Rgba {
        r: 0.95,
        g: 0.68,
        b: 1.00,
        a: 1.0,
    }
}
