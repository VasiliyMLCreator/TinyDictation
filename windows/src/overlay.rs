//! Crystal-clear Liquid Glass floating input bar for Windows 10 & 11.
//! Uses DWM Acrylic/Clear glass backdrop + Direct2D + DirectWrite with
//! smooth letter-by-letter animation, 4-letter neon purple gradient & glow,
//! and dynamic width + height expansion above the active text cursor.

#![cfg(windows)]

use crate::text_engine::{
    BOTTOM_PADDING, CORNER_RADIUS, EMPTY_MIN_WIDTH, GlassTextState, LEFT_INDICATOR_SPACE,
    LINE_HEIGHT, MAX_BAR_WIDTH, RIGHT_PADDING, Rgba, SINGLE_LINE_HEIGHT, TOP_PADDING,
    TRAIL_LENGTH, interpolate_neon_purple, smooth_decay,
};
use std::ffi::c_void;
use std::mem::{size_of, zeroed};
use std::time::Instant;
use windows::Win32::Foundation::{BOOL, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM};
use windows::Win32::Graphics::Direct2D::Common::{
    D2D_POINT_2F, D2D_RECT_F, D2D_SIZE_U, D2D1_ALPHA_MODE_PREMULTIPLIED, D2D1_COLOR_F,
    D2D1_GRADIENT_STOP, D2D1_PIXEL_FORMAT,
};
use windows::Win32::Graphics::Direct2D::{
    D2D1_ELLIPSE, D2D1_EXTEND_MODE_CLAMP, D2D1_FACTORY_TYPE_SINGLE_THREADED, D2D1_GAMMA_2_2,
    D2D1_HWND_RENDER_TARGET_PROPERTIES, D2D1_LINEAR_GRADIENT_BRUSH_PROPERTIES,
    D2D1_PRESENT_OPTIONS_NONE, D2D1_RENDER_TARGET_PROPERTIES, D2D1_RENDER_TARGET_TYPE_DEFAULT,
    D2D1_ROUNDED_RECT, D2D1CreateFactory, ID2D1Factory, ID2D1HwndRenderTarget,
};
use windows::Win32::Graphics::DirectWrite::{
    DWRITE_FACTORY_TYPE_SHARED, DWRITE_FONT_STRETCH_NORMAL, DWRITE_FONT_STYLE_NORMAL,
    DWRITE_FONT_WEIGHT_MEDIUM, DWRITE_HIT_TEST_METRICS, DWRITE_TEXT_METRICS,
    DWRITE_WORD_WRAPPING_WRAP, DWriteCreateFactory, IDWriteFactory, IDWriteTextFormat,
    IDWriteTextLayout,
};
use windows::Win32::Graphics::Dwm::{
    DWM_SYSTEMBACKDROP_TYPE, DWM_WINDOW_CORNER_PREFERENCE, DWMWA_SYSTEMBACKDROP_TYPE,
    DWMWA_WINDOW_CORNER_PREFERENCE, DWMWCP_ROUND, DWMSBT_TRANSIENTWINDOW,
    DwmExtendFrameIntoClientArea, DwmSetWindowAttribute,
};
use windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT_B8G8R8A8_UNORM;
use windows::Win32::Graphics::Gdi::{
    ClientToScreen, CreateRoundRectRgn, GetDC, GetMonitorInfoW, GetPixel,
    MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromPoint, ReleaseDC, SetWindowRgn,
};
use windows::Win32::System::LibraryLoader::{GetModuleHandleW, GetProcAddress};
use windows::Win32::UI::Controls::MARGINS;
use windows::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, GUITHREADINFO, GetCursorPos,
    GetForegroundWindow, GetGUIThreadInfo, GetWindowRect, GetWindowThreadProcessId, HWND_TOPMOST,
    KillTimer, RegisterClassExW, SW_HIDE, SW_SHOWNOACTIVATE, SWP_NOACTIVATE, SWP_NOZORDER,
    SetTimer, SetWindowPos, ShowWindow, WNDCLASSEXW, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW,
    WS_EX_TOPMOST, WS_EX_TRANSPARENT, WS_POPUP,
};
use windows::core::{s, w};

const OVERLAY_TIMER_ID: usize = 101;
const VERTICAL_GAP: f32 = 12.0;

#[repr(C)]
struct AccentPolicy {
    accent_state: u32,
    accent_flags: u32,
    gradient_color: u32, // ABGR
    animation_id: u32,
}

#[repr(C)]
struct WindowCompositionAttribData {
    attrib: u32,
    pv_data: *mut c_void,
    cb_data: usize,
}

type SetWindowCompositionAttributeFn =
    unsafe extern "system" fn(HWND, *mut WindowCompositionAttribData) -> BOOL;

pub struct GlassOverlay {
    hwnd: HWND,
    _d2d_factory: ID2D1Factory,
    dwrite_factory: IDWriteFactory,
    text_format: IDWriteTextFormat,
    render_target: Option<ID2D1HwndRenderTarget>,
    text_layout: Option<IDWriteTextLayout>,
    state: GlassTextState,
    started_at: Instant,
    last_frame_secs: f64,
    visible: bool,
    anchor_x: f32,
    anchor_bottom_y: f32,
    below_caret_top_y: f32,
    current_x: f32,
    current_y: f32,
    current_w: f32,
    current_h: f32,
    max_bar_height: f32,
    measured_w: f32,
    measured_h: f32,
    measured_content_h: f32,
    measured_line_count: u32,
    is_light_backdrop: bool,
    last_rgn_size: (i32, i32),
}

impl GlassOverlay {
    pub fn new() -> Result<Self, String> {
        unsafe {
            let hinstance = GetModuleHandleW(None).map_err(|e| format!("GetModuleHandleW: {e}"))?;
            let class_name = w!("TinyDictationGlassOverlay");

            let wc = WNDCLASSEXW {
                cbSize: size_of::<WNDCLASSEXW>() as u32,
                lpfnWndProc: Some(overlay_wnd_proc),
                hInstance: hinstance.into(),
                lpszClassName: class_name,
                ..zeroed()
            };
            let _ = RegisterClassExW(&wc);

            let hwnd = CreateWindowExW(
                WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TRANSPARENT,
                class_name,
                w!(""),
                WS_POPUP,
                0,
                0,
                EMPTY_MIN_WIDTH as i32,
                SINGLE_LINE_HEIGHT as i32,
                None,
                None,
                hinstance,
                None,
            )
            .map_err(|e| format!("CreateWindowExW: {e}"))?;

            apply_liquid_glass_backdrop(hwnd);

            let d2d_factory: ID2D1Factory = D2D1CreateFactory(
                D2D1_FACTORY_TYPE_SINGLE_THREADED,
                None,
            )
            .map_err(|e| format!("D2D1CreateFactory: {e}"))?;

            let dwrite_factory: IDWriteFactory = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED)
                .map_err(|e| format!("DWriteCreateFactory: {e}"))?;

            let text_format = dwrite_factory
                .CreateTextFormat(
                    w!("Segoe UI"),
                    None,
                    DWRITE_FONT_WEIGHT_MEDIUM,
                    DWRITE_FONT_STYLE_NORMAL,
                    DWRITE_FONT_STRETCH_NORMAL,
                    15.0,
                    w!(""),
                )
                .map_err(|e| format!("CreateTextFormat: {e}"))?;
            let _ = text_format.SetWordWrapping(DWRITE_WORD_WRAPPING_WRAP);

            let mut overlay = Self {
                hwnd,
                _d2d_factory: d2d_factory,
                dwrite_factory,
                text_format,
                render_target: None,
                text_layout: None,
                state: GlassTextState::new(),
                started_at: Instant::now(),
                last_frame_secs: 0.0,
                visible: false,
                anchor_x: 100.0,
                anchor_bottom_y: 100.0,
                below_caret_top_y: 140.0,
                current_x: 100.0,
                current_y: 100.0,
                current_w: EMPTY_MIN_WIDTH,
                current_h: SINGLE_LINE_HEIGHT,
                max_bar_height: 340.0,
                measured_w: EMPTY_MIN_WIDTH,
                measured_h: SINGLE_LINE_HEIGHT,
                measured_content_h: SINGLE_LINE_HEIGHT,
                measured_line_count: 1,
                is_light_backdrop: false,
                last_rgn_size: (0, 0),
            };
            overlay.ensure_render_target()?;
            Ok(overlay)
        }
    }

    pub fn hwnd(&self) -> HWND {
        self.hwnd
    }

    fn now_secs(&self) -> f64 {
        self.started_at.elapsed().as_secs_f64()
    }

    pub fn show_near_cursor(&mut self) {
        self.state.reset();
        self.text_layout = None;
        self.current_w = EMPTY_MIN_WIDTH;
        self.current_h = SINGLE_LINE_HEIGHT;
        self.measured_w = EMPTY_MIN_WIDTH;
        self.measured_h = SINGLE_LINE_HEIGHT;
        self.measured_content_h = SINGLE_LINE_HEIGHT;
        self.measured_line_count = 1;

        let (ax, above_bottom_y, below_top_y, work) = resolve_caret_anchor();
        self.anchor_x = ax;
        self.anchor_bottom_y = above_bottom_y;
        self.below_caret_top_y = below_top_y;
        self.max_bar_height = ((work.bottom - work.top) as f32 * 0.45).max(SINGLE_LINE_HEIGHT * 2.0);

        let (x, y) = self.clamped_origin(self.current_w, self.current_h);
        self.current_x = x;
        self.current_y = y;
        // Sample the target app's actual screen luminance behind the glass bar BEFORE showing it.
        self.is_light_backdrop = sample_backdrop_is_light(
            x.round() as i32,
            y.round() as i32,
            self.current_w.round() as i32,
            self.current_h.round() as i32,
        );
        self.last_frame_secs = self.now_secs();
        self.visible = true;

        unsafe {
            let w_px = self.current_w.round() as i32;
            let h_px = self.current_h.round() as i32;
            let _ = SetWindowPos(
                self.hwnd,
                HWND_TOPMOST,
                x.round() as i32,
                y.round() as i32,
                w_px,
                h_px,
                SWP_NOACTIVATE,
            );
            self.apply_rounded_region(w_px, h_px);
            let _ = ShowWindow(self.hwnd, SW_SHOWNOACTIVATE);
            let _ = SetTimer(self.hwnd, OVERLAY_TIMER_ID, 16, None);
        }
        self.render();
    }

    pub fn hide(&mut self) {
        if !self.visible {
            return;
        }
        self.visible = false;
        self.state.reset();
        self.text_layout = None;
        unsafe {
            let _ = KillTimer(self.hwnd, OVERLAY_TIMER_ID);
            let _ = ShowWindow(self.hwnd, SW_HIDE);
        }
    }

    pub fn update_text(&mut self, text: &str) {
        if !self.visible {
            return;
        }
        let now = self.now_secs();
        self.state.update_target_text(text, now);
    }

    pub fn update_audio_level(&mut self, level: f32) {
        if !self.visible {
            return;
        }
        self.state.set_audio_level(level);
    }

    pub fn on_timer(&mut self) {
        if !self.visible {
            return;
        }
        let now = self.now_secs();
        let dt = (now - self.last_frame_secs).clamp(0.001, 0.05);
        self.last_frame_secs = now;

        self.state.tick(now, dt);
        if self.state.dirty_layout {
            self.rebuild_text_layout();
            self.state.dirty_layout = false;
        }

        // Smoothly stretch width and height.
        let size_factor = (dt * 15.0).min(1.0) as f32;
        self.current_w += (self.measured_w - self.current_w) * size_factor;
        self.current_h += (self.measured_h - self.current_h) * size_factor;
        if (self.measured_w - self.current_w).abs() < 0.25 {
            self.current_w = self.measured_w;
        }
        if (self.measured_h - self.current_h).abs() < 0.25 {
            self.current_h = self.measured_h;
        }

        // Smooth vertical scrolling if text ever exceeds max_bar_height.
        let target_scroll = (self.measured_content_h - self.measured_h).max(0.0);
        let scroll_factor = (dt * 16.0).min(1.0) as f32;
        self.state.current_scroll_y += (target_scroll - self.state.current_scroll_y) * scroll_factor;
        if (target_scroll - self.state.current_scroll_y).abs() < 0.25 {
            self.state.current_scroll_y = target_scroll;
        }

        // Smoothly adjust window origin so height expands upward away from the cursor.
        let (target_x, target_y) = self.clamped_origin(self.current_w, self.current_h);
        let pos_factor = (dt * 16.0).min(1.0) as f32;
        self.current_x += (target_x - self.current_x) * pos_factor;
        self.current_y += (target_y - self.current_y) * pos_factor;
        if (target_x - self.current_x).abs() < 0.25 {
            self.current_x = target_x;
        }
        if (target_y - self.current_y).abs() < 0.25 {
            self.current_y = target_y;
        }

        self.update_smooth_character_positions(dt);

        let w_px = self.current_w.round().max(1.0) as i32;
        let h_px = self.current_h.round().max(1.0) as i32;
        unsafe {
            let _ = SetWindowPos(
                self.hwnd,
                HWND_TOPMOST,
                self.current_x.round() as i32,
                self.current_y.round() as i32,
                w_px,
                h_px,
                SWP_NOACTIVATE | SWP_NOZORDER,
            );
        }
        self.apply_rounded_region(w_px, h_px);

        if let Some(rt) = &self.render_target {
            let _ = unsafe {
                rt.Resize(&D2D_SIZE_U {
                    width: self.current_w.round().max(1.0) as u32,
                    height: self.current_h.round().max(1.0) as u32,
                })
            };
        }

        self.render();
    }

    fn ensure_render_target(&mut self) -> Result<(), String> {
        if self.render_target.is_some() {
            return Ok(());
        }
        let rt_props = D2D1_RENDER_TARGET_PROPERTIES {
            r#type: D2D1_RENDER_TARGET_TYPE_DEFAULT,
            pixelFormat: D2D1_PIXEL_FORMAT {
                format: DXGI_FORMAT_B8G8R8A8_UNORM,
                alphaMode: D2D1_ALPHA_MODE_PREMULTIPLIED,
            },
            dpiX: 96.0,
            dpiY: 96.0,
            ..Default::default()
        };
        let hwnd_props = D2D1_HWND_RENDER_TARGET_PROPERTIES {
            hwnd: self.hwnd,
            pixelSize: D2D_SIZE_U {
                width: self.current_w.round().max(1.0) as u32,
                height: self.current_h.round().max(1.0) as u32,
            },
            presentOptions: D2D1_PRESENT_OPTIONS_NONE,
        };
        let rt = unsafe {
            self._d2d_factory
                .CreateHwndRenderTarget(&rt_props, &hwnd_props)
                .map_err(|e| format!("CreateHwndRenderTarget: {e}"))?
        };
        self.render_target = Some(rt);
        Ok(())
    }

    fn rebuild_text_layout(&mut self) {
        let text = self.state.displayed_string();
        if text.is_empty() {
            self.text_layout = None;
            self.measured_w = EMPTY_MIN_WIDTH;
            self.measured_h = SINGLE_LINE_HEIGHT;
            self.measured_content_h = SINGLE_LINE_HEIGHT;
            self.measured_line_count = 1;
            return;
        }

        let wide: Vec<u16> = text.encode_utf16().collect();
        let max_text_w = (MAX_BAR_WIDTH - LEFT_INDICATOR_SPACE - RIGHT_PADDING).max(40.0);

        unsafe {
            if let Ok(layout) = self.dwrite_factory.CreateTextLayout(
                &wide,
                &self.text_format,
                max_text_w,
                10_000.0,
            ) {
                let mut metrics: DWRITE_TEXT_METRICS = zeroed();
                if layout.GetMetrics(&mut metrics).is_ok() {
                    let w = (LEFT_INDICATOR_SPACE + metrics.width.ceil() + RIGHT_PADDING)
                        .clamp(EMPTY_MIN_WIDTH, MAX_BAR_WIDTH);
                    let content_h = if metrics.lineCount <= 1 {
                        SINGLE_LINE_HEIGHT
                    } else {
                        TOP_PADDING + (metrics.lineCount as f32) * LINE_HEIGHT + BOTTOM_PADDING
                    };
                    self.measured_w = w;
                    self.measured_content_h = content_h;
                    self.measured_h = content_h.clamp(SINGLE_LINE_HEIGHT, self.max_bar_height);
                    self.measured_line_count = metrics.lineCount.max(1);
                }
                self.text_layout = Some(layout);
            }
        }
    }

    fn update_smooth_character_positions(&mut self, dt: f64) {
        let Some(layout) = &self.text_layout else {
            return;
        };
        let pos_factor = (dt * 24.0).min(1.0) as f32;
        let top_offset = if self.measured_line_count <= 1 {
            (self.current_h - 20.0) * 0.5
        } else {
            TOP_PADDING - self.state.current_scroll_y
        };

        let mut utf16_pos: u32 = 0;
        for item in &mut self.state.displayed {
            let mut x = 0.0f32;
            let mut y = 0.0f32;
            let mut hit: DWRITE_HIT_TEST_METRICS = unsafe { zeroed() };
            unsafe {
                let _ = layout.HitTestTextPosition(utf16_pos, false, &mut x, &mut y, &mut hit);
            }
            let target_x = LEFT_INDICATOR_SPACE + x;
            let target_y = top_offset + y;
            if let (Some(sx), Some(sy)) = (item.smooth_x, item.smooth_y) {
                let nx = sx + (target_x - sx) * pos_factor;
                let ny = sy + (target_y - sy) * pos_factor;
                item.smooth_x = Some(if (target_x - nx).abs() < 0.2 { target_x } else { nx });
                item.smooth_y = Some(if (target_y - ny).abs() < 0.2 { target_y } else { ny });
            } else {
                item.smooth_x = Some(target_x);
                item.smooth_y = Some(target_y);
            }
            utf16_pos += item.ch.len_utf16() as u32;
        }
    }

    fn render(&mut self) {
        if self.ensure_render_target().is_err() {
            return;
        }
        let Some(rt) = &self.render_target else {
            return;
        };

        let now = self.now_secs();
        let w = self.current_w;
        let h = self.current_h;

        unsafe {
            rt.BeginDraw();
            // Pure transparent clear so DWM crystal glass backdrop shines through completely.
            rt.Clear(Some(&D2D1_COLOR_F {
                r: 0.0,
                g: 0.0,
                b: 0.0,
                a: 0.0,
            }));

            self.draw_liquid_rim(rt, w, h);
            self.draw_listening_indicator(rt, now);

            if self.state.displayed.is_empty() && self.state.fading.is_empty() {
                self.draw_waiting_dots(rt, now);
            } else {
                self.draw_fading_ghosts(rt, now);
                self.draw_animated_text(rt, now, w, h);
            }

            if rt.EndDraw(None, None).is_err() {
                self.render_target = None;
            }
        }
    }

    unsafe fn draw_liquid_rim(&self, rt: &ID2D1HwndRenderTarget, w: f32, h: f32) {
        let radius = CORNER_RADIUS.min((h - 1.5) * 0.5);
        let rounded = D2D1_ROUNDED_RECT {
            rect: D2D_RECT_F {
                left: 0.75,
                top: 0.75,
                right: (w - 0.75).max(1.0),
                bottom: (h - 0.75).max(1.0),
            },
            radiusX: radius,
            radiusY: radius,
        };

        // Ultra-delicate crystal-clear specular top refraction highlight.
        let stops = [
            D2D1_GRADIENT_STOP {
                position: 0.0,
                color: D2D1_COLOR_F {
                    r: 1.0,
                    g: 1.0,
                    b: 1.0,
                    a: 0.08,
                },
            },
            D2D1_GRADIENT_STOP {
                position: 1.0,
                color: D2D1_COLOR_F {
                    r: 1.0,
                    g: 1.0,
                    b: 1.0,
                    a: 0.0,
                },
            },
        ];
        if let Ok(stop_col) = rt.CreateGradientStopCollection(&stops, D2D1_GAMMA_2_2, D2D1_EXTEND_MODE_CLAMP) {
            let grad_props = D2D1_LINEAR_GRADIENT_BRUSH_PROPERTIES {
                startPoint: D2D_POINT_2F { x: w * 0.5, y: 0.0 },
                endPoint: D2D_POINT_2F { x: w * 0.5, y: h.min(22.0) },
            };
            if let Ok(grad_brush) = rt.CreateLinearGradientBrush(&grad_props, None, &stop_col) {
                rt.FillRoundedRectangle(&rounded, &grad_brush);
            }
        }

        // Crisp 0.75px specular glass rim adapted to light or dark app behind the bar.
        let glow_boost = (self.state.smooth_audio_level * 1.4).min(1.0);
        let rim_color = if self.is_light_backdrop {
            D2D1_COLOR_F {
                r: 0.36 + 0.14 * glow_boost,
                g: 0.26 + 0.08 * glow_boost,
                b: 0.58 + 0.14 * glow_boost,
                a: 0.20 + 0.14 * glow_boost,
            }
        } else {
            D2D1_COLOR_F {
                r: 0.92 + 0.06 * glow_boost,
                g: 0.88 + 0.04 * glow_boost,
                b: 1.0,
                a: 0.14 + 0.12 * glow_boost,
            }
        };
        unsafe {
            if let Ok(brush) = rt.CreateSolidColorBrush(&rim_color, None) {
                rt.DrawRoundedRectangle(&rounded, &brush, 0.85, None);
            }
        }
    }

    unsafe fn draw_listening_indicator(&self, rt: &ID2D1HwndRenderTarget, now: f64) {
        let center_y = SINGLE_LINE_HEIGHT * 0.5;
        let base_x = 16.0f32;
        let bar_w = 3.0f32;
        let spacing = 3.2f32;
        let white = Rgba { r: 1.0, g: 1.0, b: 1.0, a: 1.0 };

        for i in 0..3 {
            let wave = (0.5 + 0.5 * (now * 4.2 + (i as f64) * 1.15).sin()) as f32;
            let energy = (wave * 0.38).max((self.state.smooth_audio_level * (1.2 + (i % 2) as f32 * 0.45)).min(1.0));
            let bh = 5.5 + (17.0 - 5.5) * energy;
            let x = base_x + (i as f32) * (bar_w + spacing);
            let rect = D2D1_ROUNDED_RECT {
                rect: D2D_RECT_F {
                    left: x,
                    top: center_y - bh * 0.5,
                    right: x + bar_w,
                    bottom: center_y + bh * 0.5,
                },
                radiusX: bar_w * 0.5,
                radiusY: bar_w * 0.5,
            };

            let glow_rect = D2D1_ROUNDED_RECT {
                rect: D2D_RECT_F {
                    left: x - 1.5,
                    top: center_y - bh * 0.5 - 1.5,
                    right: x + bar_w + 1.5,
                    bottom: center_y + bh * 0.5 + 1.5,
                },
                radiusX: (bar_w + 3.0) * 0.5,
                radiusY: (bar_w + 3.0) * 0.5,
            };
            if let Ok(glow_brush) = rt.CreateSolidColorBrush(
                &D2D1_COLOR_F { r: 0.76, g: 0.34, b: 1.0, a: 0.30 },
                None,
            ) {
                rt.FillRoundedRectangle(&glow_rect, &glow_brush);
            }

            let t = 0.45 + 0.55 * (i as f32 / 2.0);
            let c = interpolate_neon_purple(t, white);
            if let Ok(brush) = rt.CreateSolidColorBrush(
                &D2D1_COLOR_F { r: c.r, g: c.g, b: c.b, a: 0.96 },
                None,
            ) {
                rt.FillRoundedRectangle(&rect, &brush);
            }
        }
    }

    fn base_text_rgba(&self) -> Rgba {
        if self.is_light_backdrop {
            Rgba { r: 0.09, g: 0.08, b: 0.15, a: 0.95 }
        } else {
            Rgba { r: 0.97, g: 0.97, b: 1.0, a: 0.97 }
        }
    }

    fn apply_rounded_region(&mut self, w_px: i32, h_px: i32) {
        if self.last_rgn_size == (w_px, h_px) {
            return;
        }
        self.last_rgn_size = (w_px, h_px);
        let diameter = ((CORNER_RADIUS * 2.0) as i32).min(h_px).max(4);
        unsafe {
            let hrgn = CreateRoundRectRgn(0, 0, w_px + 1, h_px + 1, diameter, diameter);
            let _ = SetWindowRgn(self.hwnd, hrgn, true);
        }
    }

    unsafe fn draw_waiting_dots(&self, rt: &ID2D1HwndRenderTarget, now: f64) {
        let center_y = SINGLE_LINE_HEIGHT * 0.5;
        let start_x = LEFT_INDICATOR_SPACE + 4.0;
        let base = self.base_text_rgba();

        for i in 0..3 {
            let wave = (0.5 + 0.5 * (now * 3.8 - (i as f64) * 0.75).sin()) as f32;
            let alpha = 0.28 + 0.55 * wave;
            let r = 2.25 * (0.85 + 0.25 * wave);
            let c = interpolate_neon_purple(0.35 + 0.45 * wave, base);
            if let Ok(brush) = rt.CreateSolidColorBrush(
                &D2D1_COLOR_F { r: c.r, g: c.g, b: c.b, a: alpha },
                None,
            ) {
                rt.FillEllipse(
                    &D2D1_ELLIPSE {
                        point: D2D_POINT_2F {
                            x: start_x + (i as f32) * 9.0,
                            y: center_y,
                        },
                        radiusX: r,
                        radiusY: r,
                    },
                    &brush,
                );
            }
        }
    }

    unsafe fn draw_fading_ghosts(&self, rt: &ID2D1HwndRenderTarget, now: f64) {
        let base = self.base_text_rgba();
        for ghost in &self.state.fading {
            let age = (now - ghost.faded_at).max(0.0);
            let progress = (age / 0.12).min(1.0) as f32;
            let alpha = (1.0 - progress) * 0.55;
            if alpha <= 0.01 {
                continue;
            }
            let c = interpolate_neon_purple(0.55 * (1.0 - progress), base);
            let wide: Vec<u16> = ghost.ch.to_string().encode_utf16().collect();
            if let Ok(brush) = rt.CreateSolidColorBrush(
                &D2D1_COLOR_F { r: c.r, g: c.g, b: c.b, a: alpha },
                None,
            ) {
                let rect = D2D_RECT_F {
                    left: ghost.x,
                    top: ghost.y - progress * 2.0,
                    right: ghost.x + 28.0,
                    bottom: ghost.y + LINE_HEIGHT,
                };
                rt.DrawText(&wide, &self.text_format, &rect, &brush, Default::default(), Default::default());
            }
        }
    }

    unsafe fn draw_animated_text(&self, rt: &ID2D1HwndRenderTarget, now: f64, w: f32, h: f32) {
        if self.state.displayed.is_empty() {
            return;
        }
        let base = self.base_text_rgba();
        let last_activity_age = now - self.state.last_change_time;
        let trail_decay = smooth_decay(last_activity_age, 0.25, 0.65);
        let total = self.state.displayed.len();

        let clip = D2D_RECT_F {
            left: LEFT_INDICATOR_SPACE - 4.0,
            top: 4.0,
            right: (w - RIGHT_PADDING + 6.0).max(LEFT_INDICATOR_SPACE),
            bottom: (h - 4.0).max(8.0),
        };
        rt.PushAxisAlignedClip(&clip, Default::default());

        for (index, item) in self.state.displayed.iter().enumerate() {
            let (Some(draw_x), Some(draw_y)) = (item.smooth_x, item.smooth_y) else {
                continue;
            };
            if draw_y < -LINE_HEIGHT || draw_y > h + LINE_HEIGHT {
                continue;
            }
            let elapsed = now - item.born_at;
            if elapsed < -0.005 {
                continue;
            }
            let age = elapsed.max(0.0);
            let appear_linear = (age / 0.16).min(1.0) as f32;
            let appear_ease = 1.0 - (1.0 - appear_linear).powi(3);
            let y_offset = (1.0 - appear_ease) * 2.5; // glides gently upward into place

            let dist_from_end = (total - 1) - index;
            let neon_intensity = if dist_from_end < TRAIL_LENGTH {
                let pos_factor = 1.0 - (dist_from_end as f32) / (TRAIL_LENGTH as f32);
                (pos_factor * trail_decay).min(1.0)
            } else {
                0.0
            };

            let alpha = appear_ease;
            if alpha <= 0.01 {
                continue;
            }
            let wide: Vec<u16> = item.ch.to_string().encode_utf16().collect();
            let rect = D2D_RECT_F {
                left: draw_x,
                top: draw_y + y_offset,
                right: draw_x + 32.0,
                bottom: draw_y + y_offset + LINE_HEIGHT + 4.0,
            };

            if neon_intensity > 0.04 {
                // Soft neon purple bloom around the newest 4 letters.
                let glow_alpha = neon_intensity * 0.28 * alpha;
                if let Ok(glow_brush) = rt.CreateSolidColorBrush(
                    &D2D1_COLOR_F { r: 0.75, g: 0.24, b: 1.0, a: glow_alpha },
                    None,
                ) {
                    for &(ox, oy) in &[(-1.2f32, 0.0f32), (1.2, 0.0), (0.0, -1.2), (0.0, 1.2)] {
                        let g_rect = D2D_RECT_F {
                            left: rect.left + ox,
                            top: rect.top + oy,
                            right: rect.right + ox,
                            bottom: rect.bottom + oy,
                        };
                        rt.DrawText(&wide, &self.text_format, &g_rect, &glow_brush, Default::default(), Default::default());
                    }
                }
            } else {
                let shadow_color = if self.is_light_backdrop {
                    D2D1_COLOR_F { r: 1.0, g: 1.0, b: 1.0, a: 0.38 * alpha }
                } else {
                    D2D1_COLOR_F { r: 0.0, g: 0.0, b: 0.0, a: 0.30 * alpha }
                };
                if let Ok(shadow_brush) = rt.CreateSolidColorBrush(&shadow_color, None) {
                    let s_rect = D2D_RECT_F {
                        left: rect.left,
                        top: rect.top + 0.8,
                        right: rect.right,
                        bottom: rect.bottom + 0.8,
                    };
                    rt.DrawText(&wide, &self.text_format, &s_rect, &shadow_brush, Default::default(), Default::default());
                }
            }

            let c = interpolate_neon_purple(neon_intensity, base);
            if let Ok(brush) = rt.CreateSolidColorBrush(
                &D2D1_COLOR_F { r: c.r, g: c.g, b: c.b, a: alpha },
                None,
            ) {
                rt.DrawText(&wide, &self.text_format, &rect, &brush, Default::default(), Default::default());
            }
        }

        rt.PopAxisAlignedClip();
    }

    fn clamped_origin(&self, w: f32, h: f32) -> (f32, f32) {
        let probe = POINT {
            x: (self.anchor_x + 20.0) as i32,
            y: self.anchor_bottom_y as i32,
        };
        let work = monitor_work_area(probe);
        let margin = 12.0f32;
        let min_x = work.left as f32 + margin;
        let max_x = (work.right as f32 - w - margin).max(min_x);
        let x = self.anchor_x.clamp(min_x, max_x);

        // Anchor above cursor so increasing height expands UPWARD without covering the input field.
        let mut y = self.anchor_bottom_y - h;
        if y < work.top as f32 + margin {
            let below = self.below_caret_top_y;
            if below + h <= work.bottom as f32 - margin {
                y = below;
            } else {
                y = work.top as f32 + margin;
            }
        }
        let max_y = (work.bottom as f32 - h - margin).max(work.top as f32 + margin);
        y = y.clamp(work.top as f32 + margin, max_y);
        (x, y)
    }
}

impl Drop for GlassOverlay {
    fn drop(&mut self) {
        unsafe {
            let _ = KillTimer(self.hwnd, OVERLAY_TIMER_ID);
            let _ = DestroyWindow(self.hwnd);
        }
    }
}

unsafe fn apply_liquid_glass_backdrop(hwnd: HWND) {
    unsafe {
        // Enable full-window alpha compositing with DWM.
        let margins = MARGINS {
            cxLeftWidth: -1,
            cxRightWidth: -1,
            cyTopHeight: -1,
            cyBottomHeight: -1,
        };
        let _ = DwmExtendFrameIntoClientArea(hwnd, &margins);

        // Windows 11 rounded corners + transient acrylic glass backdrop.
        let corner = DWMWCP_ROUND;
        let _ = DwmSetWindowAttribute(
            hwnd,
            DWMWA_WINDOW_CORNER_PREFERENCE,
            (&corner as *const DWM_WINDOW_CORNER_PREFERENCE).cast(),
            size_of::<DWM_WINDOW_CORNER_PREFERENCE>() as u32,
        );

        let backdrop = DWMSBT_TRANSIENTWINDOW;
        let _ = DwmSetWindowAttribute(
            hwnd,
            DWMWA_SYSTEMBACKDROP_TYPE,
            (&backdrop as *const DWM_SYSTEMBACKDROP_TYPE).cast(),
            size_of::<DWM_SYSTEMBACKDROP_TYPE>() as u32,
        );

        // Windows 10 & 11 crystal-clear acrylic blur behind with near-zero tint alpha (0x02).
        if let Ok(user32) = GetModuleHandleW(w!("user32.dll")) {
            if let Some(proc) = GetProcAddress(user32, s!("SetWindowCompositionAttribute")) {
                let set_comp: SetWindowCompositionAttributeFn = std::mem::transmute(proc);
                let mut policy = AccentPolicy {
                    accent_state: 4, // ACCENT_ENABLE_ACRYLICBLURBEHIND
                    accent_flags: 2,
                    gradient_color: 0x02_000000, // ~1% alpha for pure crystal-clear glass
                    animation_id: 0,
                };
                let mut data = WindowCompositionAttribData {
                    attrib: 19, // WCA_ACCENT_POLICY
                    pv_data: (&mut policy as *mut AccentPolicy).cast(),
                    cb_data: size_of::<AccentPolicy>(),
                };
                let _ = set_comp(hwnd, &mut data);
            }
        }
    }
}

fn resolve_caret_anchor() -> (f32, f32, f32, RECT) {
    unsafe {
        let fg = GetForegroundWindow();
        if !fg.0.is_null() {
            let thread_id = GetWindowThreadProcessId(fg, None);
            let mut info: GUITHREADINFO = zeroed();
            info.cbSize = size_of::<GUITHREADINFO>() as u32;
            if GetGUIThreadInfo(thread_id, &mut info).is_ok() && !info.hwndCaret.0.is_null() {
                let mut tl = POINT {
                    x: info.rcCaret.left,
                    y: info.rcCaret.top,
                };
                let mut br = POINT {
                    x: info.rcCaret.right,
                    y: info.rcCaret.bottom,
                };
                if ClientToScreen(info.hwndCaret, &mut tl).as_bool()
                    && ClientToScreen(info.hwndCaret, &mut br).as_bool()
                {
                    let work = monitor_work_area(tl);
                    return (
                        tl.x as f32 - 14.0,
                        tl.y as f32 - VERTICAL_GAP,
                        br.y as f32 + VERTICAL_GAP,
                        work,
                    );
                }
            }

            // Fallback: mouse cursor if inside foreground window, else top-left of focused window.
            let mut win_rect: RECT = zeroed();
            if GetWindowRect(fg, &mut win_rect).is_ok() {
                let mut cursor = POINT::default();
                let _ = GetCursorPos(&mut cursor);
                let work = monitor_work_area(cursor);
                return (
                    cursor.x as f32 - 20.0,
                    cursor.y as f32 - 18.0,
                    cursor.y as f32 + 18.0,
                    work,
                );
            }
        }

        let mut cursor = POINT::default();
        let _ = GetCursorPos(&mut cursor);
        let work = monitor_work_area(cursor);
        (
            cursor.x as f32 - 20.0,
            cursor.y as f32 - 18.0,
            cursor.y as f32 + 18.0,
            work,
        )
    }
}

fn sample_backdrop_is_light(x: i32, y: i32, w: i32, h: i32) -> bool {
    unsafe {
        let hdc = GetDC(HWND::default());
        if hdc.0.is_null() {
            return false;
        }
        let mut lum_sum = 0.0f64;
        let mut count = 0u32;
        let py = y + h / 2;
        for px in [x + w / 5, x + w / 2, x + (w * 4) / 5] {
            let color = GetPixel(hdc, px, py);
            if color.0 != 0xFFFF_FFFF {
                let r = (color.0 & 0xFF) as f64;
                let g = ((color.0 >> 8) & 0xFF) as f64;
                let b = ((color.0 >> 16) & 0xFF) as f64;
                lum_sum += (0.299 * r + 0.587 * g + 0.114 * b) / 255.0;
                count += 1;
            }
        }
        let _ = ReleaseDC(HWND::default(), hdc);
        if count == 0 {
            return false;
        }
        (lum_sum / count as f64) > 0.54
    }
}

fn monitor_work_area(pt: POINT) -> RECT {
    unsafe {
        let monitor = MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST);
        let mut info: MONITORINFO = zeroed();
        info.cbSize = size_of::<MONITORINFO>() as u32;
        if GetMonitorInfoW(monitor, &mut info).as_bool() {
            info.rcWork
        } else {
            RECT {
                left: 0,
                top: 0,
                right: 1920,
                bottom: 1080,
            }
        }
    }
}

unsafe extern "system" fn overlay_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    use windows::Win32::UI::WindowsAndMessaging::{PostMessageW, WM_APP, WM_COMMAND};
    unsafe {
        if msg == WM_APP + 6 {
            let _ = PostMessageW(hwnd, WM_APP + 10, wparam, lparam);
            return LRESULT(0);
        }
        if msg == WM_COMMAND {
            let _ = PostMessageW(hwnd, WM_APP + 11, wparam, lparam);
            return LRESULT(0);
        }
        DefWindowProcW(hwnd, msg, wparam, lparam)
    }
}
