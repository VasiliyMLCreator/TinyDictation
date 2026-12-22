//! Local voice dictation for Windows with crystal-clear Liquid Glass overlay.
//! - F8: toggle dictation ON / OFF (cancels without inserting when toggled OFF)
//! - Enter: confirm & insert recognized text into the active text field
//! - TinyASR full-context second pass with beam = 4, low_cpu = false ("en,ru")

#![cfg_attr(windows, windows_subsystem = "windows")]

mod audio;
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
        KEYEVENTF_UNICODE, MOD_NOREPEAT, RegisterHotKey, SendInput, UnregisterHotKey, VK_CONTROL,
        VK_F8, VK_LWIN, VK_MENU, VK_RETURN, VK_RWIN, VK_SHIFT,
    };
    use windows::Win32::UI::Shell::{
        NIF_ICON, NIF_MESSAGE, NIF_TIP, NIM_ADD, NIM_DELETE, NIM_MODIFY, NOTIFYICONDATAW,
        Shell_NotifyIconW,
    };
    use windows::Win32::UI::WindowsAndMessaging::{
        AppendMenuW, CallNextHookEx, CreatePopupMenu, DestroyMenu, DispatchMessageW, GetCursorPos,
        GetForegroundWindow, GetMessageW, HHOOK, IDI_APPLICATION, KBDLLHOOKSTRUCT, LoadIconW,
        MB_ICONERROR, MB_OK, MF_SEPARATOR, MF_STRING, MessageBoxW, PostMessageW, PostQuitMessage,
        SetForegroundWindow, SetWindowsHookExW, TPM_BOTTOMALIGN, TPM_LEFTALIGN, TrackPopupMenu,
        TranslateMessage, UnhookWindowsHookEx, WH_KEYBOARD_LL, WM_APP, WM_COMMAND, WM_KEYDOWN,
        WM_LBUTTONUP, WM_QUIT, WM_RBUTTONUP, WM_SYSKEYDOWN, WM_TIMER,
    };
    use windows::Win32::Foundation::POINT;
    use windows::core::{PCWSTR, w};

    const WM_APP_TOGGLE: u32 = WM_APP + 1;
    const WM_APP_CONFIRM: u32 = WM_APP + 2;
    const WM_APP_TEXT_UPDATE: u32 = WM_APP + 3;
    const WM_APP_AUDIO_LEVEL: u32 = WM_APP + 4;
    const WM_APP_INSERT_READY: u32 = WM_APP + 5;
    const WM_APP_TRAY: u32 = WM_APP + 6;
    const WM_APP_TRAY_QUEUED: u32 = WM_APP + 10;
    const WM_APP_CMD_QUEUED: u32 = WM_APP + 11;
    const WM_HOTKEY: u32 = 0x0312;

    const HOTKEY_F8_ID: i32 = 1;
    const HOTKEY_ENTER_ID: i32 = 2;
    const TRAY_UID: u32 = 1;
    const MENU_TOGGLE: usize = 1001;
    const MENU_INSERT: usize = 1002;
    const MENU_LANG_RU_EN: usize = 1004;
    const MENU_LANG_RU: usize = 1005;
    const MENU_LANG_EN: usize = 1006;
    const MENU_QUIT: usize = 1003;

    static LANG_MODE: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(0); // 0=ru+en(start ru), 1=ru only, 2=en only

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

    fn log_diag(msg: &str) {
        if let Some(dir) = std::env::current_exe().ok().and_then(|p| p.parent().map(|d| d.to_path_buf())) {
            let log_path = dir.join("tinydictation.log");
            if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(log_path) {
                use std::io::Write;
                let _ = writeln!(f, "{msg}");
            }
        }
    }

    fn set_tray_icon(hwnd: HWND, action: windows::Win32::UI::Shell::NOTIFY_ICON_MESSAGE, tip: &str) {
        unsafe {
            let hmod = GetModuleHandleW(None).unwrap_or_default();
            // Resource ID 1 is embedded by winresource::set_icon; fallback to default app icon.
            let icon = LoadIconW(hmod, PCWSTR(1 as *const u16))
                .or_else(|_| LoadIconW(None, IDI_APPLICATION))
                .unwrap_or_default();
            let mut nid: NOTIFYICONDATAW = zeroed();
            nid.cbSize = size_of::<NOTIFYICONDATAW>() as u32;
            nid.hWnd = hwnd;
            nid.uID = TRAY_UID;
            nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
            nid.uCallbackMessage = WM_APP_TRAY;
            nid.hIcon = icon;
            for (dst, src) in nid.szTip.iter_mut().zip(tip.encode_utf16()) {
                *dst = src;
            }
            let _ = Shell_NotifyIconW(action, &nid);
        }
    }

    pub fn run() {
        log_diag("=== TinyDictation Windows starting ===");
        unsafe {
            let _ = CoInitializeEx(None, COINIT_APARTMENTTHREADED);
        }

        let models = match load_models() {
            Ok(m) => {
                log_diag(&format!("TinyASR + Silero VAD loaded successfully; langs={:?}", m.langs()));
                Arc::new(m)
            }
            Err(msg) => {
                log_diag(&format!("Model load error: {msg}"));
                show_error(&msg);
                return;
            }
        };

        let mut overlay = match GlassOverlay::new() {
            Ok(o) => {
                log_diag("GlassOverlay created");
                o
            }
            Err(e) => {
                log_diag(&format!("GlassOverlay error: {e}"));
                show_error(&format!("Не удалось создать стеклянное окно: {e}"));
                return;
            }
        };

        let hwnd = overlay.hwnd();
        HOOK_TARGET_HWND.store(hwnd.0 as isize, Ordering::SeqCst);
        set_tray_icon(hwnd, NIM_ADD, "TinyDictation — F8: диктовка, Enter: вставить");

        // Register standard Win32 F8 hotkey (works even if antivirus blocks WH_KEYBOARD_LL).
        let f8_reg = unsafe { RegisterHotKey(hwnd, HOTKEY_F8_ID, MOD_NOREPEAT, VK_F8.0 as u32) };
        log_diag(&format!("RegisterHotKey(F8) ok={}", f8_reg.is_ok()));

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
        log_diag(&format!("WH_KEYBOARD_LL installed={}", !hook.0.is_null()));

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
                    WM_HOTKEY => {
                        let id = msg.wParam.0 as i32;
                        if id == HOTKEY_F8_ID {
                            let _ = PostMessageW(hwnd, WM_APP_TOGGLE, WPARAM(0), LPARAM(0));
                        } else if id == HOTKEY_ENTER_ID && IS_RECORDING.load(Ordering::SeqCst) {
                            let _ = PostMessageW(hwnd, WM_APP_CONFIRM, WPARAM(0), LPARAM(0));
                        }
                    }
                    WM_APP_TRAY | WM_APP_TRAY_QUEUED => {
                        let ev = (msg.lParam.0 & 0xFFFF) as u32;
                        if ev == WM_LBUTTONUP {
                            let _ = PostMessageW(hwnd, WM_APP_TOGGLE, WPARAM(0), LPARAM(0));
                        } else if ev == WM_RBUTTONUP {
                            if let Ok(menu) = CreatePopupMenu() {
                                let mode = LANG_MODE.load(Ordering::SeqCst);
                                let _ = AppendMenuW(menu, MF_STRING, MENU_TOGGLE, w!("Вкл/выкл диктовку (F8)"));
                                let _ = AppendMenuW(menu, MF_STRING, MENU_INSERT, w!("Вставить текст (Enter)"));
                                let _ = AppendMenuW(menu, MF_SEPARATOR, 0, PCWSTR::null());
                                let _ = AppendMenuW(menu, MF_STRING, MENU_LANG_RU_EN, if mode == 0 { w!("✓ Язык: Русский + English") } else { w!("  Язык: Русский + English") });
                                let _ = AppendMenuW(menu, MF_STRING, MENU_LANG_RU, if mode == 1 { w!("✓ Только Русский (RU)") } else { w!("  Только Русский (RU)") });
                                let _ = AppendMenuW(menu, MF_STRING, MENU_LANG_EN, if mode == 2 { w!("✓ Только English (EN)") } else { w!("  Только English (EN)") });
                                let _ = AppendMenuW(menu, MF_SEPARATOR, 0, PCWSTR::null());
                                let _ = AppendMenuW(menu, MF_STRING, MENU_QUIT, w!("Выйти"));
                                let mut pt = POINT::default();
                                let _ = GetCursorPos(&mut pt);
                                let _ = SetForegroundWindow(hwnd);
                                let _ = TrackPopupMenu(menu, TPM_LEFTALIGN | TPM_BOTTOMALIGN, pt.x, pt.y, 0, hwnd, None);
                                let _ = DestroyMenu(menu);
                            }
                        }
                    }
                    WM_COMMAND | WM_APP_CMD_QUEUED => {
                        let cmd_id = msg.wParam.0 & 0xFFFF;
                        if cmd_id == MENU_TOGGLE {
                            let _ = PostMessageW(hwnd, WM_APP_TOGGLE, WPARAM(0), LPARAM(0));
                        } else if cmd_id == MENU_INSERT {
                            let _ = PostMessageW(hwnd, WM_APP_CONFIRM, WPARAM(0), LPARAM(0));
                        } else if cmd_id == MENU_LANG_RU_EN {
                            LANG_MODE.store(0, Ordering::SeqCst);
                        } else if cmd_id == MENU_LANG_RU {
                            LANG_MODE.store(1, Ordering::SeqCst);
                        } else if cmd_id == MENU_LANG_EN {
                            LANG_MODE.store(2, Ordering::SeqCst);
                        } else if cmd_id == MENU_QUIT {
                            PostQuitMessage(0);
                        }
                    }
                    WM_APP_TOGGLE => {
                        if last_toggle.elapsed() < Duration::from_millis(220) {
                            continue;
                        }
                        last_toggle = Instant::now();
                        if IS_RECORDING.load(Ordering::SeqCst) {
                            log_diag("Dictation cancelled (F8)");
                            IS_RECORDING.store(false, Ordering::SeqCst);
                            let _ = UnregisterHotKey(hwnd, HOTKEY_ENTER_ID);
                            _mic = None;
                            let _ = cmd_tx.send(WorkerCmd::Cancel);
                            overlay.hide();
                            set_tray_icon(hwnd, NIM_MODIFY, "TinyDictation — F8: диктовка, Enter: вставить");
                        } else {
                            log_diag("Dictation started (F8)");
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
                                    let _ = RegisterHotKey(hwnd, HOTKEY_ENTER_ID, MOD_NOREPEAT, VK_RETURN.0 as u32);
                                    set_tray_icon(hwnd, NIM_MODIFY, "TinyDictation — Запись... (Enter — вставить)");
                                }
                                Err(err) => {
                                    log_diag(&format!("Mic error: {err}"));
                                    overlay.hide();
                                    let _ = cmd_tx.send(WorkerCmd::Cancel);
                                    show_error(&err);
                                }
                            }
                        }
                    }
                    WM_APP_CONFIRM => {
                        if IS_RECORDING.swap(false, Ordering::SeqCst) {
                            log_diag("Dictation confirmed (Enter)");
                            let _ = UnregisterHotKey(hwnd, HOTKEY_ENTER_ID);
                            _mic = None;
                            let _ = cmd_tx.send(WorkerCmd::Finish);
                            set_tray_icon(hwnd, NIM_MODIFY, "TinyDictation — F8: диктовка, Enter: вставить");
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
                        log_diag(&format!("Inserting text len={}", text.chars().count()));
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

            let _ = UnregisterHotKey(hwnd, HOTKEY_F8_ID);
            let _ = UnregisterHotKey(hwnd, HOTKEY_ENTER_ID);
            set_tray_icon(hwnd, NIM_DELETE, "");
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
            let mut session: Option<Session<'_>> = None;
            let mut committed = String::new();
            let mut partial = String::new();
            let mut has_words = false;

            loop {
                while let Ok(cmd) = cmd_rx.try_recv() {
                    match cmd {
                        WorkerCmd::Start => {
                            while audio_rx.try_recv().is_ok() {}
                            committed.clear();
                            partial.clear();
                            has_words = false;
                            let mut opts = Options::default();
                            opts.beam = 4;
                            opts.low_cpu = false;
                            let mode = LANG_MODE.load(Ordering::SeqCst);
                            session = Some(match mode {
                                1 => {
                                    opts.start_lang = "ru".to_string();
                                    Session::new(&models, &["ru"], opts)
                                }
                                2 => {
                                    opts.start_lang = "en".to_string();
                                    Session::new(&models, &["en"], opts)
                                }
                                _ => {
                                    opts.start_lang = "ru".to_string();
                                    Session::new(&models, &["ru", "en"], opts)
                                }
                            });
                        }
                        WorkerCmd::Cancel => {
                            session = None;
                            committed.clear();
                            partial.clear();
                            has_words = false;
                            while audio_rx.try_recv().is_ok() {}
                        }
                        WorkerCmd::Finish => {
                            if let Some(mut s) = session.take() {
                                for ev in s.finish() {
                                    apply_event(
                                        ev,
                                        &mut committed,
                                        &mut partial,
                                        &mut has_words,
                                    );
                                }
                            }
                            let final_text = format!("{committed}{partial}").trim().to_string();
                            committed.clear();
                            partial.clear();
                            has_words = false;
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
                                if apply_event(ev, &mut committed, &mut partial, &mut has_words) {
                                    changed = true;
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
                    Err(mpsc::RecvTimeoutError::Timeout) => {}
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                }
            }
        });
    }

    fn apply_event(
        ev: Event,
        committed: &mut String,
        partial: &mut String,
        has_words: &mut bool,
    ) -> bool {
        match ev {
            Event::Partial { open, tail } => {
                let mut all = open;
                all.extend(tail);
                *partial = words_to_string(&all, *has_words);
                true
            }
            Event::Commit(words) => {
                let text = words_to_string(&words, *has_words);
                if !text.is_empty() {
                    committed.push_str(&text);
                    partial.clear();
                    *has_words = true;
                    true
                } else {
                    false
                }
            }
            Event::Replace(words) => {
                *committed = words_to_string(&words, false);
                partial.clear();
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
