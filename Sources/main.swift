import AppKit
import AVFoundation
import Carbon
import ApplicationServices
import os

@_silgen_name("tinyasr_load_file") func asrLoad(_ a: UnsafePointer<CChar>, _ v: UnsafePointer<CChar>, _ e: UnsafeMutablePointer<CChar>, _ n: Int) -> OpaquePointer?
@_silgen_name("tinyasr_set_threads") func asrThreads(_ m: OpaquePointer, _ n: UInt32)
@_silgen_name("tinyasr_session_new") func asrNew(_ m: OpaquePointer, _ langs: UnsafePointer<CChar>, _ start: UnsafePointer<CChar>?, _ clock: UnsafeRawPointer?, _ beam: UInt32, _ low: Int32) -> OpaquePointer?
@_silgen_name("tinyasr_session_push") func asrPush(_ s: OpaquePointer, _ pcm: UnsafePointer<Float>, _ count: Int) -> UnsafePointer<CChar>?
@_silgen_name("tinyasr_session_finish") func asrFinish(_ s: OpaquePointer) -> UnsafePointer<CChar>?
@_silgen_name("tinyasr_session_set_context") func asrContext(_ s: OpaquePointer, _ title: UnsafePointer<CChar>?, _ description: UnsafePointer<CChar>?, _ caption: UnsafePointer<CChar>?, _ score: Float)
@_silgen_name("tinyasr_session_free") func asrFreeSession(_ s: OpaquePointer)

private let logger = Logger(subsystem: "local.vasiliy.dictation", category: "app")

final class Dictation: NSObject, NSApplicationDelegate {
    var status: NSStatusItem!
    var overlay: GlassInputOverlay!
    var cleaner: TextCleanerClient!
    var smartCleanupMenuItem: NSMenuItem?
    var smartCleanupEnabled = true
    let queue = DispatchQueue(label: "local.dictation.inference", qos: .userInitiated)
    var models: OpaquePointer?
    var session: OpaquePointer?
    var engine: AVAudioEngine?

    private let stateLock = NSLock()
    private var _recording = false
    var recording: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _recording }
        set { stateLock.lock(); _recording = newValue; stateLock.unlock() }
    }

    var busy = false
    var targetPID: pid_t = 0
    var targetElement: AXUIElement?
    var targetContext = ""
    var targetNeedsSpace = false
    var hasWords = false

    var eventTap: CFMachPort?
    var eventTapSource: CFRunLoopSource?
    var tapRetryTimer: Timer?

    var eventHandler: EventHandlerRef?
    var toggleKey: EventHotKeyRef?
    var returnKey: EventHotKeyRef?
    var keypadEnterKey: EventHotKeyRef?
    var lastToggleTime: TimeInterval = 0

    let generationLock = NSLock()
    var generation: UInt64 = 0
    var processingGeneration: UInt64 = 0

    var overlayCommitted = ""
    var overlayPartial = ""
    var committedWords: [[String: Any]] = []
    var partialWords: [[String: Any]] = []
    var pauseCleanTimer: Timer?
    var lastCleanedWordCount = 0

    private let hotkeySignature: OSType = 0x54415352 // 'TASR'

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        overlay = GlassInputOverlay()
        cleaner = TextCleanerClient()
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setTitle("🎙")

        let menu = NSMenu()
        menu.addItem(withTitle: "Вкл/выкл диктовку  F8", action: #selector(toggleDictation), keyEquivalent: "")
        menu.addItem(withTitle: "Вставить текст  ↩", action: #selector(confirmAndInsert), keyEquivalent: "")
        menu.addItem(.separator())
        let cleanItem = NSMenuItem(title: "Умная очистка (mDeBERTa)", action: #selector(toggleSmartCleanup), keyEquivalent: "")
        cleanItem.state = .on
        menu.addItem(cleanItem)
        smartCleanupMenuItem = cleanItem
        menu.addItem(.separator())
        menu.addItem(withTitle: "Выйти", action: #selector(quit), keyEquivalent: "")
        status.menu = menu

        installCarbonHotkeys()
        if !installEventTap() {
            tapRetryTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                if self.installEventTap() {
                    timer.invalidate()
                    self.tapRetryTimer = nil
                }
            }
        }

        queue.async { self.loadModel() }
    }

    private func installCarbonHotkeys() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, user in
            guard let event, let user else { return noErr }
            var hotkey = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hotkey)
            let app = Unmanaged<Dictation>.fromOpaque(user).takeUnretainedValue()
            logger.info("Carbon hotkey pressed: \(hotkey.id, privacy: .public)")
            DispatchQueue.main.async {
                if hotkey.id == 1 {
                    app.toggleDictation()
                } else if hotkey.id == 2 || hotkey.id == 3 {
                    app.confirmAndInsert()
                }
            }
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
        let f8Status = RegisterEventHotKey(
            UInt32(kVK_F8),
            0,
            EventHotKeyID(signature: hotkeySignature, id: 1),
            GetApplicationEventTarget(),
            0,
            &toggleKey
        )
        logger.info("Carbon F8 registration status: \(f8Status, privacy: .public)")
    }

    private func installEventTap() -> Bool {
        if eventTap != nil { return true }
        let keyDownMask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let sysDefinedMask = CGEventMask(1 << 14) // NX_SYSDEFINED (media keys including F8 Play/Pause)
        let mask = keyDownMask | sysDefinedMask

        let tapCallback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let app = Unmanaged<Dictation>.fromOpaque(userInfo).takeUnretainedValue()

            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let tap = app.eventTap {
                    CGEvent.tapEnable(tap: tap, enable: true)
                }
                return Unmanaged.passUnretained(event)
            }

            if type == .keyDown {
                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                let hasModifiers = !event.flags.intersection([.maskCommand, .maskShift, .maskControl, .maskAlternate]).isEmpty

                if keyCode == Int64(kVK_F8) && !hasModifiers {
                    if !isRepeat {
                        logger.info("EventTap caught F8 keyDown")
                        DispatchQueue.main.async { app.toggleDictation() }
                    }
                    return nil
                }

                if (keyCode == Int64(kVK_Return) || keyCode == Int64(kVK_ANSI_KeypadEnter)) && !hasModifiers && app.recording {
                    if !isRepeat {
                        logger.info("EventTap caught Enter while recording")
                        DispatchQueue.main.async { app.confirmAndInsert() }
                    }
                    return nil
                }
            } else if type.rawValue == 14 { // NX_SYSDEFINED
                if let nsEvent = NSEvent(cgEvent: event), nsEvent.subtype.rawValue == 8 {
                    let data1 = nsEvent.data1
                    let mediaKeyCode = (data1 & 0xFFFF0000) >> 16
                    let keyFlags = data1 & 0x0000FFFF
                    let keyState = (keyFlags & 0xFF00) >> 8
                    let isRepeat = (keyFlags & 0x01) != 0

                    // NX_KEYTYPE_PLAY (16) is the physical F8 key on Mac keyboards in default media-key mode.
                    if mediaKeyCode == 16 {
                        if keyState == 0x0A && !isRepeat {
                            logger.info("EventTap caught F8 media Play/Pause keyDown")
                            DispatchQueue.main.async { app.toggleDictation() }
                        }
                        return nil
                    }
                }
            }

            return Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: tapCallback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            logger.warning("CGEvent.tapCreate failed (ax=\(AXIsProcessTrusted(), privacy: .public))")
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        eventTapSource = source
        logger.info("CGEventTap installed successfully")
        return true
    }

    private func registerEnterHotkeys() {
        // Only register Carbon Enter fallback if CGEventTap is unavailable.
        guard eventTap == nil else { return }
        unregisterEnterHotkeys()
        _ = RegisterEventHotKey(UInt32(kVK_Return), 0, EventHotKeyID(signature: hotkeySignature, id: 2), GetApplicationEventTarget(), 0, &returnKey)
        _ = RegisterEventHotKey(UInt32(kVK_ANSI_KeypadEnter), 0, EventHotKeyID(signature: hotkeySignature, id: 3), GetApplicationEventTarget(), 0, &keypadEnterKey)
    }

    private func unregisterEnterHotkeys() {
        if let k = returnKey { UnregisterEventHotKey(k); returnKey = nil }
        if let k = keypadEnterKey { UnregisterEventHotKey(k); keypadEnterKey = nil }
    }

    func setTitle(_ text: String) {
        DispatchQueue.main.async { self.status.button?.title = text }
    }

    func alert(_ text: String) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "TinyDictation"
            a.informativeText = text
            a.runModal()
        }
    }

    @objc func toggleSmartCleanup() {
        smartCleanupEnabled.toggle()
        smartCleanupMenuItem?.state = smartCleanupEnabled ? .on : .off
    }

    func schedulePauseCleanup() {
        pauseCleanTimer?.invalidate()
        pauseCleanTimer = nil
        guard smartCleanupEnabled, recording, !committedWords.isEmpty, partialWords.isEmpty else { return }
        guard committedWords.count != lastCleanedWordCount else { return }

        let activeGen = currentGeneration()
        pauseCleanTimer = Timer.scheduledTimer(withTimeInterval: 1.8, repeats: false) { [weak self] _ in
            guard let self, self.recording, activeGen == self.currentGeneration(), self.partialWords.isEmpty else { return }
            let wordsSnapshot = self.committedWords
            let fallback = self.overlayCommitted
            guard !wordsSnapshot.isEmpty else { return }
            self.cleaner.clean(words: wordsSnapshot, fallbackText: fallback) { cleaned in
                guard self.recording, activeGen == self.currentGeneration(), self.partialWords.isEmpty else { return }
                self.lastCleanedWordCount = wordsSnapshot.count
                self.overlayCommitted = cleaned
                self.refreshOverlayText()
            }
        }
    }

    func refreshOverlayText() {
        let combined = overlayCommitted + overlayPartial
        let display = String(combined.drop(while: { $0 == " " }))
        overlay.updateText(display)
    }

    func loadModel() {
        guard let dir = Bundle.main.resourceURL else { return }
        var error = [CChar](repeating: 0, count: 1024)
        let model = dir.appendingPathComponent("speech.model").path
        let vad = dir.appendingPathComponent("vad.model").path
        models = model.withCString { m in vad.withCString { v in asrLoad(m, v, &error, error.count) } }
        if let models {
            asrThreads(models, 4)
            setTitle("🎙")
            logger.info("ASR models loaded")
        } else {
            setTitle("⚠️")
            alert("Не удалось загрузить модель: \(String(cString: error))")
        }
    }

    func focused(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    func selectedRange(_ element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    func isSensitiveElement(_ element: AXUIElement) -> Bool {
        let role = (attribute(element, kAXRoleAttribute as String) as? String ?? "").lowercased()
        let subrole = (attribute(element, kAXSubroleAttribute as String) as? String ?? "").lowercased()
        let description = (attribute(element, kAXRoleDescriptionAttribute as String) as? String ?? "").lowercased()
        return [role, subrole, description].contains {
            $0.contains("secure") || $0.contains("password") || $0.contains("парол")
        }
    }

    func targetAtFocus() -> (pid_t, AXUIElement?, String, Bool)? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let element = focused(app.processIdentifier)
        if let element, isSensitiveElement(element) {
            return nil
        }

        var context = ""
        var needsSpace = false
        if let element, let text = attribute(element, kAXValueAttribute as String) as? String {
            let utf16 = text as NSString
            if let selection = selectedRange(element) {
                let cursor = max(0, min(selection.location, utf16.length))
                let before = utf16.substring(to: cursor)
                context = String(before.suffix(1000))
                if selection.length == 0, let last = before.last {
                    needsSpace = !last.isWhitespace && !"([{«“\"".contains(last)
                }
            } else {
                context = String(text.suffix(1000))
            }
        }
        return (app.processIdentifier, element, context, needsSpace)
    }

    func currentGeneration() -> UInt64 {
        generationLock.lock(); defer { generationLock.unlock() }
        return generation
    }

    func applyContext(_ session: OpaquePointer, _ context: String) {
        if !context.isEmpty {
            context.withCString { asrContext(session, nil, nil, $0, 0) }
        }
    }

    @objc func toggleDictation() {
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastToggleTime < 0.22 { return }
        lastToggleTime = now

        if recording {
            cancelDictation()
        } else if !busy {
            start()
        }
    }

    @objc func start() {
        let axTrusted = AXIsProcessTrusted()
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio).rawValue
        logger.info("Start requested: ax=\(axTrusted, privacy: .public), mic=\(micStatus, privacy: .public)")
        if recording || busy { return }
        guard axTrusted else {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            alert("Разрешите приложению «TinyDictation» управление компьютером в разделе «Универсальный доступ», затем вернитесь в нужное поле и нажмите F8.")
            return
        }
        _ = installEventTap()

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    if !granted {
                        self.alert("Разрешите доступ к микрофону в настройках macOS.")
                    } else {
                        self.alert("Микрофон разрешён. Выберите текстовое поле и нажмите F8.")
                    }
                }
            }
            return
        case .authorized:
            break
        default:
            alert("Разрешите приложению доступ к микрофону в настройках macOS.")
            return
        }

        let target = targetAtFocus()
        targetPID = target?.0 ?? 0
        targetElement = target?.1
        targetContext = target?.2 ?? ""
        targetNeedsSpace = target?.3 ?? false
        overlayCommitted = ""
        overlayPartial = ""
        committedWords.removeAll()
        partialWords.removeAll()
        lastCleanedWordCount = 0
        pauseCleanTimer?.invalidate()
        pauseCleanTimer = nil

        generationLock.lock()
        generation &+= 1
        let startGeneration = generation
        generationLock.unlock()

        busy = true
        overlay.show(near: targetElement, waitingForField: false)

        queue.async {
            guard let models = self.models else {
                DispatchQueue.main.async {
                    self.busy = false
                    self.overlay.hide(after: 0)
                    self.alert("Модель ещё загружается.")
                }
                return
            }
            guard let session = "en,ru".withCString({ asrNew(models, $0, nil, nil, 4, 0) }) else {
                DispatchQueue.main.async {
                    self.busy = false
                    self.overlay.hide(after: 0)
                    self.alert("Не удалось начать распознавание.")
                }
                return
            }
            self.session = session
            self.processingGeneration = startGeneration
            self.hasWords = false
            self.applyContext(session, self.targetContext)
            DispatchQueue.main.async { self.beginAudio() }
        }
    }

    func beginAudio() {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let source = input.outputFormat(forBus: 0)
        guard source.sampleRate > 0,
              let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: outFormat) else {
            busy = false
            overlay.hide(after: 0)
            queue.async {
                if let s = self.session { asrFreeSession(s); self.session = nil }
            }
            alert("Не удалось подготовить микрофон.")
            return
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: source) { [weak self] buffer, _ in
            guard let self else { return }
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * 16000 / source.sampleRate)) + 32
            guard let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
            var provided = false
            var err: NSError?
            converter.convert(to: output, error: &err) { _, flag in
                if provided { flag.pointee = .noDataNow; return nil }
                provided = true; flag.pointee = .haveData; return buffer
            }
            guard err == nil, output.frameLength > 0, let data = output.floatChannelData?[0] else { return }
            let count = Int(output.frameLength)
            let samples = Array(UnsafeBufferPointer(start: data, count: count))

            var sumSq: Float = 0
            for s in samples { sumSq += s * s }
            let rms = sqrt(sumSq / Float(max(1, count)))
            let level = min(1.0, rms * 8.5)
            DispatchQueue.main.async { self.overlay.updateAudioLevel(level) }

            self.generationLock.lock()
            let audioGeneration = self.generation
            self.queue.async {
                guard self.processingGeneration == audioGeneration, let session = self.session else { return }
                samples.withUnsafeBufferPointer { p in
                    if let base = p.baseAddress {
                        self.handle(asrPush(session, base, p.count), generation: audioGeneration)
                    }
                }
            }
            self.generationLock.unlock()
        }
        do {
            try engine.start()
            self.engine = engine
            recording = true
            busy = false
            registerEnterHotkeys()
            logger.info("Dictation audio started (targetPID=\(self.targetPID, privacy: .public))")
            setTitle("🔴")
        } catch {
            input.removeTap(onBus: 0)
            busy = false
            overlay.hide(after: 0)
            queue.async {
                if let s = self.session { asrFreeSession(s); self.session = nil }
            }
            alert("Не удалось начать запись: \(error.localizedDescription)")
        }
    }

    func wordsText(_ words: [[String: Any]]) -> String {
        var result = ""
        var after = hasWords
        for word in words {
            guard let part = word["text"] as? String, !part.isEmpty else { continue }
            if after && !(word["join"] as? Bool ?? false) { result += " " }
            result += part
            after = true
        }
        return result
    }

    func handle(_ json: UnsafePointer<CChar>?, generation eventGeneration: UInt64) {
        guard let json,
              let data = String(cString: json).data(using: .utf8),
              let events = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        for event in events {
            let type = event["type"] as? String ?? ""
            if type == "partial" {
                let words = (event["open"] as? [[String: Any]] ?? []) + (event["tail"] as? [[String: Any]] ?? [])
                let text = wordsText(words)
                DispatchQueue.main.sync {
                    if eventGeneration == self.currentGeneration() {
                        self.partialWords = words
                        self.overlayPartial = text
                        self.pauseCleanTimer?.invalidate()
                        self.pauseCleanTimer = nil
                        self.refreshOverlayText()
                    }
                }
            } else if type == "commit", let words = event["words"] as? [[String: Any]] {
                let text = wordsText(words)
                guard !text.isEmpty else { continue }
                DispatchQueue.main.sync {
                    if eventGeneration == self.currentGeneration() {
                        self.committedWords.append(contentsOf: words)
                        self.partialWords.removeAll()
                        self.overlayCommitted += text
                        self.overlayPartial = ""
                        self.refreshOverlayText()
                        self.schedulePauseCleanup()
                    }
                }
                hasWords = true
            }
        }
    }

    /// Cancels dictation on F8 without inserting text into the target app.
    func cancelDictation() {
        logger.info("Cancel requested (F8); recording=\(self.recording, privacy: .public)")
        guard recording else { return }
        recording = false
        unregisterEnterHotkeys()
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil

        generationLock.lock()
        generation &+= 1
        generationLock.unlock()

        overlayCommitted = ""
        overlayPartial = ""
        committedWords.removeAll()
        partialWords.removeAll()
        lastCleanedWordCount = 0
        pauseCleanTimer?.invalidate()
        pauseCleanTimer = nil
        overlay.hide(after: 0)
        setTitle("🎙")

        queue.async {
            if let s = self.session {
                asrFreeSession(s)
                self.session = nil
            }
        }
    }

    /// Confirms dictation on Enter: finalizes pending audio, inserts text into the active text field, and hides the glass bar.
    @objc func confirmAndInsert() {
        logger.info("Confirm requested (Enter); recording=\(self.recording, privacy: .public)")
        guard recording else { return }
        recording = false
        busy = true
        unregisterEnterHotkeys()
        setTitle("⏳")

        pauseCleanTimer?.invalidate()
        pauseCleanTimer = nil

        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil

        let activeGen = currentGeneration()
        queue.async {
            if let s = self.session {
                self.handle(asrFinish(s), generation: activeGen)
                asrFreeSession(s)
                self.session = nil
            }
            DispatchQueue.main.async {
                let raw = (self.overlayCommitted + self.overlayPartial).trimmingCharacters(in: .whitespacesAndNewlines)
                let allWords = self.committedWords + self.partialWords
                self.overlayCommitted = ""
                self.overlayPartial = ""
                self.committedWords.removeAll()
                self.partialWords.removeAll()
                self.lastCleanedWordCount = 0

                guard !raw.isEmpty else {
                    self.overlay.hide(after: 0.10)
                    self.busy = false
                    self.setTitle("🎙")
                    return
                }

                let finishInsert: (String) -> Void = { cleaned in
                    self.overlay.hide(after: 0.10)
                    logger.info("Inserting text of length \(cleaned.count, privacy: .public)")
                    let finalText = self.prepareFinalTextForInsertion(cleaned)
                    self.insertIntoActiveField(finalText)
                }

                if self.smartCleanupEnabled && !allWords.isEmpty {
                    self.cleaner.clean(words: allWords, fallbackText: raw, completion: finishInsert)
                } else {
                    finishInsert(raw)
                }
            }
        }
    }

    private func prepareFinalTextForInsertion(_ text: String) -> String {
        guard let first = text.first else { return text }
        let startsWithPunctuation = ".,!?;:)]}»”\"".contains(first)
        if let currentTarget = targetAtFocus() {
            if currentTarget.3 && !startsWithPunctuation {
                return " " + text
            }
            return text
        }
        if targetNeedsSpace && !startsWithPunctuation {
            return " " + text
        }
        return text
    }

    private func insertIntoActiveField(_ text: String) {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0

        // If user triggered via menu bar or our app briefly became active, restore focus to the target app first.
        if (frontPID == myPID || frontPID == 0) && targetPID != 0 && targetPID != myPID {
            if let app = NSRunningApplication(processIdentifier: targetPID) {
                app.activate(options: [])
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80)) {
                self.postUnicodeText(text)
            }
            return
        }

        // Small 20ms settle after intercepting Enter before posting Unicode keystrokes.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20)) {
            self.postUnicodeText(text)
        }
    }

    private func postUnicodeText(_ text: String) {
        defer {
            busy = false
            setTitle("🎙")
        }

        guard AXIsProcessTrusted() else {
            logger.error("Cannot insert text: AXIsProcessTrusted() is false")
            return
        }
        if let front = NSWorkspace.shared.frontmostApplication,
           let element = focused(front.processIdentifier),
           isSensitiveElement(element) {
            logger.warning("Skipping insertion into sensitive field")
            return
        }

        guard let source = CGEventSource(stateID: .hidSystemState) else {
            logger.error("Failed to create CGEventSource")
            return
        }

        DispatchQueue.global(qos: .userInteractive).async {
            for character in text {
                let units = Array(String(character).utf16)
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { continue }
                units.withUnsafeBufferPointer { p in
                    down.keyboardSetUnicodeString(stringLength: p.count, unicodeString: p.baseAddress!)
                    up.keyboardSetUnicodeString(stringLength: p.count, unicodeString: p.baseAddress!)
                }
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                usleep(1200)
            }
            logger.info("Finished posting Unicode events for \(text.count, privacy: .public) chars")
        }
    }

    @objc func quit() {
        if recording { cancelDictation() }
        unregisterEnterHotkeys()
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        cleaner?.stop()
        overlay.hide(after: 0)
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = Dictation()
app.delegate = delegate
app.run()
