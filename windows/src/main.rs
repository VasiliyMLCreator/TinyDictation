//! Local voice dictation for Windows with crystal-clear Liquid Glass overlay.
//! - F8: toggle dictation ON / OFF (cancels without inserting when toggled OFF)
//! - Enter: confirm & insert recognized text into the active text field
//! - TinyASR full-context second pass with beam = 4, low_cpu = false ("en,ru")

#![cfg_attr(windows, windows_subsystem = "windows")]

mod audio;
#[cfg(windows)]
mod cleaner;
#[cfg(windows)]
mod overlay;
mod text_engine;

#[cfg(not(windows))]
fn main() {
    eprintln!("tiny_dictation_win предназначен для сборки и запуска на Windows.");
}

#[cfg(windows)]
fn main() {
    win_app::run();
}

#[cfg(windows)]
mod win_app {
    use crate::audio::MicStream;
    use crate::cleaner::ChunkedCleaner;
    use crate::overlay::GlassOverlay;
    use std::mem::{size_of, zeroed};
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::mpsc::{self, Receiver};
    use std::sync::{Arc, Mutex};
    use std::thread;
    use std::time::{Duration, Instant};
    use tinyasr::{Event, Models, Options, Session, Word};
    use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
    use windows::Win32::System::Com::{COINIT_APARTMENTTHREADED, CoInitializeEx};
    use windows::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        GetAsyncKeyState, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYEVENTF_KEYUP,
        KEYEVENTF_UNICODE, SendInput, VK_CONTROL, VK_F8, VK_LWIN, VK_MENU, VK_RETURN, VK_RWIN,
        VK_SHIFT,
    };
    use windows::Win32::UI::WindowsAndMessaging::{
        CallNextHookEx, DispatchMessageW, GetForegroundWindow, GetMessageW, HHOOK, KBDLLHOOKSTRUCT,
        MB_ICONERROR, MB_OK, MessageBoxW, PostMessageW, SetForegroundWindow, SetWindowsHookExW,
        TranslateMessage, UnhookWindowsHookEx, WH_KEYBOARD_LL, WM_APP, WM_KEYDOWN, WM_QUIT,
        WM_SYSKEYDOWN, WM_TIMER,
    };
    use windows::core::PCWSTR;

    const WM_APP_TOGGLE: u32 = WM_APP + 1;
    const WM_APP_CONFIRM: u32 = WM_APP + 2;
    const WM_APP_TEXT_UPDATE: u32 = WM_APP + 3;
    const WM_APP_AUDIO_LEVEL: u32 = WM_APP + 4;
    const WM_APP_INSERT_READY: u32 = WM_APP + 5;

    static IS_RECORDING: AtomicBool = AtomicBool::new(false);
    static HOOK_TARGET_HWND: std::sync::atomic::AtomicIsize = std::sync::atomic::AtomicIsize::new(0);

    enum WorkerCmd {
        Start,
        Cancel,
        Finish,
    }

    struct SharedUi {
        latest_text: Mutex<String>,
        latest_level: Mutex<f32>,
        final_insert_text: Mutex<String>,
    }

    pub fn run() {
        unsafe {
            let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
        }

        let models = match load_models() {
            Ok(m) => Arc::new(m),
            Err(msg) => {
                show_error(&msg);
                return;
            }
        };

        let mut overlay = match GlassOverlay::new() {
            Ok(o) => o,
            Err(e) => {
                show_error(&format!("Не удалось создать стеклянное окно: {e}"));
                return;
            }
        };

        let hwnd = overlay.hwnd();
        HOOK_TARGET_HWND.store(hwnd.0 as isize, Ordering::SeqCst);

        let shared = Arc::new(SharedUi {
            latest_text: Mutex::new(String::new()),
            latest_level: Mutex::new(0.0),
            final_insert_text: Mutex::new(String::new()),
        });

        let (cmd_tx, cmd_rx) = mpsc::channel::<WorkerCmd>();
        let (audio_tx, audio_rx) = mpsc::channel::<Vec<f32>>();

        spawn_asr_worker(models, cmd_rx, audio_rx, shared.clone(), hwnd.0 as isize);

        let hook: HHOOK = unsafe {
            let hmod = GetModuleHandleW(None).unwrap_or_default();
            SetWindowsHookExW(WH_KEYBOARD_LL, Some(low_level_keyboard_proc), hmod, 0)
                .unwrap_or_default()
        };

        let mut _mic: Option<MicStream> = None;
        let mut target_fg: Option<HWND> = None;
        let mut last_toggle = Instant::now() - Duration::from_secs(1);

        unsafe {
            let mut msg = zeroed();
            while GetMessageW(&mut msg, None, 0, 0).as_bool() {
                if msg.message == WM_QUIT {
                    break;
                }
                match msg.message {
                    WM_TIMER => {
                        overlay.on_timer();
                    }
                    WM_APP_TOGGLE => {
                        if last_toggle.elapsed() < Duration::from_millis(220) {
                            continue;
                        }
                        last_toggle = Instant::now();
                        if IS_RECORDING.load(Ordering::SeqCst) {
                            IS_RECORDING.store(false, Ordering::SeqCst);
                            _mic = None;
                            let _ = cmd_tx.send(WorkerCmd::Cancel);
                            overlay.hide();
                        } else {
                            target_fg = Some(GetForegroundWindow());
                            overlay.show_near_cursor();
                            let _ = cmd_tx.send(WorkerCmd::Start);
                            let shared_lvl = shared.clone();
                            let hwnd_raw = hwnd.0 as isize;
                            match MicStream::start(audio_tx.clone(), move |level| {
                                if let Ok(mut g) = shared_lvl.latest_level.lock() {
                                    *g = level;
                                }
                                let _ = PostMessageW(
                                    HWND(hwnd_raw as *mut _),
                                    WM_APP_AUDIO_LEVEL,
                                    WPARAM(0),
                                    LPARAM(0),
                                );
                            }) {
                                Ok(stream) => {
                                    _mic = Some(stream);
                                    IS_RECORDING.store(true, Ordering::SeqCst);
                                }
                                Err(err) => {
                                    overlay.hide();
                                    let _ = cmd_tx.send(WorkerCmd::Cancel);
                                    show_error(&err);
                                }
                            }
                        }
                    }
                    WM_APP_CONFIRM => {
                        if IS_RECORDING.swap(false, Ordering::SeqCst) {
                            _mic = None;
                            let _ = cmd_tx.send(WorkerCmd::Finish);
                        }
                    }
                    WM_APP_TEXT_UPDATE => {
                        if let Ok(text) = shared.latest_text.lock() {
                            overlay.update_text(&text);
                        }
                    }
                    WM_APP_AUDIO_LEVEL => {
                        if let Ok(lvl) = shared.latest_level.lock() {
                            overlay.update_audio_level(*lvl);
                        }
                    }
                    WM_APP_INSERT_READY => {
                        overlay.hide();
                        let text = shared
                            .final_insert_text
                            .lock()
                            .map(|mut g| std::mem::take(&mut *g))
                            .unwrap_or_default();
                        if !text.is_empty() {
                            if let Some(fg) = target_fg {
                                if !fg.0.is_null() {
                                    let _ = SetForegroundWindow(fg);
                                }
                            }
                            thread::spawn(move || {
                                thread::sleep(Duration::from_millis(25));
                                send_unicode_text(&text);
                            });
                        }
                    }
                    _ => {
                        let _ = TranslateMessage(&msg);
                        DispatchMessageW(&msg);
                    }
                }
            }

            if !hook.0.is_null() {
                let _ = UnhookWindowsHookEx(hook);
            }
        }
    }

    fn load_models() -> Result<Models, String> {
        let exe_dir = std::env::current_exe()
            .ok()
            .and_then(|p| p.parent().map(|d| d.to_path_buf()))
            .unwrap_or_else(|| PathBuf::from("."));

        let candidates = [
            (exe_dir.join("speech.model"), exe_dir.join("vad.model")),
            (
                exe_dir.join("models").join("speech.model"),
                exe_dir.join("models").join("vad.model"),
            ),
        ];

        for (asr_path, vad_path) in candidates {
            if asr_path.exists() && vad_path.exists() {
                let mut models = Models::load_file(&asr_path, &vad_path)
                    .map_err(|e| format!("Ошибка загрузки модели TinyASR: {e}"))?;
                models.set_threads(4);
                return Ok(models);
            }
        }

        Err("Не найдены файлы моделей speech.model и vad.model рядом с программой (или в папке models/).".to_string())
    }

    fn words_to_string(words: &[Word], has_words: bool) -> String {
        let mut out = String::new();
        let mut after = has_words;
        for w in words {
            if w.text.is_empty() {
                continue;
            }
            if after && !w.join {
                out.push(' ');
            }
            out.push_str(&w.text);
            after = true;
        }
        out
    }

    fn spawn_asr_worker(
        models: Arc<Models>,
        cmd_rx: Receiver<WorkerCmd>,
        audio_rx: Receiver<Vec<f32>>,
        shared: Arc<SharedUi>,
        hwnd_raw: isize,
    ) {
        thread::spawn(move || {
            let mut cleaner = ChunkedCleaner::try_load();
            let mut session: Option<Session<'_>> = None;
            let mut committed = String::new();
            let mut partial = String::new();
            let mut committed_words: Vec<Word> = Vec::new();
            let mut partial_words: Vec<Word> = Vec::new();
            let mut has_words = false;
            let mut last_commit_at: Option<Instant> = None;
            let mut last_cleaned_count: usize = 0;

            loop {
                while let Ok(cmd) = cmd_rx.try_recv() {
                    match cmd {
                        WorkerCmd::Start => {
                            // Drain any stale audio chunks.
                            while audio_rx.try_recv().is_ok() {}
                            committed.clear();
                            partial.clear();
                            committed_words.clear();
                            partial_words.clear();
                            has_words = false;
                            last_commit_at = None;
                            last_cleaned_count = 0;
                            let mut opts = Options::default();
                            opts.beam = 4;
                            opts.low_cpu = false;
                            session = Some(Session::new(&models, &["en", "ru"], opts));
                        }
                        WorkerCmd::Cancel => {
                            session = None;
                            committed.clear();
                            partial.clear();
                            committed_words.clear();
                            partial_words.clear();
                            has_words = false;
                            last_commit_at = None;
                            last_cleaned_count = 0;
                            while audio_rx.try_recv().is_ok() {}
                        }
                        WorkerCmd::Finish => {
                            if let Some(mut s) = session.take() {
                                for ev in s.finish() {
                                    apply_event(
                                        ev,
                                        &mut committed,
                                        &mut partial,
                                        &mut committed_words,
                                        &mut partial_words,
                                        &mut has_words,
                                    );
                                }
                            }
                            let raw_text = format!("{committed}{partial}").trim().to_string();
                            let mut all_words = std::mem::take(&mut committed_words);
                            all_words.extend(std::mem::take(&mut partial_words));

                            let final_text = if !all_words.is_empty() {
                                if let Some(c) = cleaner.as_mut() {
                                    c.clean_asr_words(&all_words)
                                        .filter(|t| !t.is_empty())
                                        .unwrap_or(raw_text)
                                } else {
                                    raw_text
                                }
                            } else {
                                raw_text
                            };

                            committed.clear();
                            partial.clear();
                            has_words = false;
                            last_commit_at = None;
                            last_cleaned_count = 0;
                            if let Ok(mut g) = shared.final_insert_text.lock() {
                                *g = final_text;
                            }
                            unsafe {
                                let _ = PostMessageW(
                                    HWND(hwnd_raw as *mut _),
                                    WM_APP_INSERT_READY,
                                    WPARAM(0),
                                    LPARAM(0),
                                );
                            }
                        }
                    }
                }

                match audio_rx.recv_timeout(Duration::from_millis(15)) {
                    Ok(pcm) => {
                        if let Some(s) = session.as_mut() {
                            let events = s.push(&pcm);
                            let mut changed = false;
                            for ev in events {
                                let is_commit = matches!(ev, Event::Commit(_));
                                if apply_event(
                                    ev,
                                    &mut committed,
                                    &mut partial,
                                    &mut committed_words,
                                    &mut partial_words,
                                    &mut has_words,
                                ) {
                                    changed = true;
                                    if is_commit {
                                        last_commit_at = Some(Instant::now());
                                    } else {
                                        last_commit_at = None;
                                    }
                                }
                            }
                            if changed {
                                let display = format!("{committed}{partial}")
                                    .trim_start_matches(' ')
                                    .to_string();
                                if let Ok(mut g) = shared.latest_text.lock() {
                                    *g = display;
                                }
                                unsafe {
                                    let _ = PostMessageW(
                                        HWND(hwnd_raw as *mut _),
                                        WM_APP_TEXT_UPDATE,
                                        WPARAM(0),
                                        LPARAM(0),
                                    );
                                }
                            }
                        }
                    }
                    Err(mpsc::RecvTimeoutError::Timeout) => {
                        // On a long pause (>= 1.8s) with no active partial words, clean in-place in the glass bar.
                        if session.is_some()
                            && partial_words.is_empty()
                            && !committed_words.is_empty()
                            && committed_words.len() != last_cleaned_count
                        {
                            if let Some(ts) = last_commit_at {
                                if ts.elapsed() >= Duration::from_millis(1800) {
                                    if let Some(c) = cleaner.as_mut() {
                                        if let Some(cleaned) = c.clean_asr_words(&committed_words) {
                                            if !cleaned.is_empty() {
                                                committed = cleaned;
                                                last_cleaned_count = committed_words.len();
                                                if let Ok(mut g) = shared.latest_text.lock() {
                                                    *g = committed.clone();
                                                }
                                                unsafe {
                                                    let _ = PostMessageW(
                                                        HWND(hwnd_raw as *mut _),
                                                        WM_APP_TEXT_UPDATE,
                                                        WPARAM(0),
                                                        LPARAM(0),
                                                    );
                                                }
                                            }
                                        }
                                    }
                                    last_commit_at = None;
                                }
                            }
                        }
                    }
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                }
            }
        });
    }

    fn apply_event(
        ev: Event,
        committed: &mut String,
        partial: &mut String,
        committed_words: &mut Vec<Word>,
        partial_words: &mut Vec<Word>,
        has_words: &mut bool,
    ) -> bool {
        match ev {
            Event::Partial { open, tail } => {
                let mut all = open;
                all.extend(tail);
                *partial = words_to_string(&all, *has_words);
                *partial_words = all;
                true
            }
            Event::Commit(words) => {
                let text = words_to_string(&words, *has_words);
                if !text.is_empty() {
                    committed.push_str(&text);
                    committed_words.extend(words);
                    partial.clear();
                    partial_words.clear();
                    *has_words = true;
                    true
                } else {
                    false
                }
            }
            Event::Replace(words) => {
                *committed = words_to_string(&words, false);
                *committed_words = words;
                partial.clear();
                partial_words.clear();
                *has_words = !committed.is_empty();
                true
            }
            _ => false,
        }
    }

    unsafe fn any_modifier_down() -> bool {
        let keys = [VK_CONTROL, VK_MENU, VK_SHIFT, VK_LWIN, VK_RWIN];
        unsafe {
            keys.iter()
                .any(|k| (GetAsyncKeyState(k.0 as i32) as u16 & 0x8000) != 0)
        }
    }

    unsafe extern "system" fn low_level_keyboard_proc(
        code: i32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        unsafe {
            if code >= 0 && (wparam.0 as u32 == WM_KEYDOWN || wparam.0 as u32 == WM_SYSKEYDOWN) {
                let kb = &*(lparam.0 as *const KBDLLHOOKSTRUCT);
                let target = HWND(HOOK_TARGET_HWND.load(Ordering::SeqCst) as *mut _);
                if !target.0.is_null() && !any_modifier_down() {
                    if kb.vkCode == VK_F8.0 as u32 {
                        let _ = PostMessageW(target, WM_APP_TOGGLE, WPARAM(0), LPARAM(0));
                        return LRESULT(1);
                    }
                    if kb.vkCode == VK_RETURN.0 as u32 && IS_RECORDING.load(Ordering::SeqCst) {
                        let _ = PostMessageW(target, WM_APP_CONFIRM, WPARAM(0), LPARAM(0));
                        return LRESULT(1);
                    }
                }
            }
            CallNextHookEx(None, code, wparam, lparam)
        }
    }

    fn send_unicode_text(text: &str) {
        let mut inputs: Vec<INPUT> = Vec::with_capacity(text.len() * 2);
        for unit in text.encode_utf16() {
            inputs.push(INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: Default::default(),
                        wScan: unit,
                        dwFlags: KEYEVENTF_UNICODE,
                        time: 0,
                        dwExtraInfo: 0,
                    },
                },
            });
            inputs.push(INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: Default::default(),
                        wScan: unit,
                        dwFlags: KEYEVENTF_UNICODE | KEYEVENTF_KEYUP,
                        time: 0,
                        dwExtraInfo: 0,
                    },
                },
            });
        }
        if !inputs.is_empty() {
            unsafe {
                let _ = SendInput(&inputs, size_of::<INPUT>() as i32);
            }
        }
    }

    fn show_error(msg: &str) {
        let wide_msg: Vec<u16> = msg.encode_utf16().chain(std::iter::once(0)).collect();
        let wide_title: Vec<u16> = "TinyDictation"
            .encode_utf16()
            .chain(std::iter::once(0))
            .collect();
        unsafe {
            MessageBoxW(
                None,
                PCWSTR(wide_msg.as_ptr()),
                PCWSTR(wide_title.as_ptr()),
                MB_OK | MB_ICONERROR,
            );
        }
    }
}
