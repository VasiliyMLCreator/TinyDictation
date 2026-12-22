import AppKit
import AVFoundation
import Carbon
import ApplicationServices

@_silgen_name("tinyasr_load_file") func asrLoad(_ a: UnsafePointer<CChar>, _ v: UnsafePointer<CChar>, _ e: UnsafeMutablePointer<CChar>, _ n: Int) -> OpaquePointer?
@_silgen_name("tinyasr_set_threads") func asrThreads(_ m: OpaquePointer, _ n: UInt32)
@_silgen_name("tinyasr_session_new") func asrNew(_ m: OpaquePointer, _ langs: UnsafePointer<CChar>, _ start: UnsafePointer<CChar>?, _ clock: UnsafeRawPointer?, _ beam: UInt32, _ low: Int32) -> OpaquePointer?
@_silgen_name("tinyasr_session_push") func asrPush(_ s: OpaquePointer, _ pcm: UnsafePointer<Float>, _ count: Int) -> UnsafePointer<CChar>?
@_silgen_name("tinyasr_session_finish") func asrFinish(_ s: OpaquePointer) -> UnsafePointer<CChar>?
@_silgen_name("tinyasr_session_set_context") func asrContext(_ s: OpaquePointer, _ title: UnsafePointer<CChar>?, _ description: UnsafePointer<CChar>?, _ caption: UnsafePointer<CChar>?, _ score: Float)
@_silgen_name("tinyasr_session_free") func asrFreeSession(_ s: OpaquePointer)

final class Dictation: NSObject, NSApplicationDelegate {
    var status: NSStatusItem!
    let queue = DispatchQueue(label: "local.dictation.inference", qos: .userInitiated)
    var models: OpaquePointer?
    var session: OpaquePointer?
    var engine: AVAudioEngine?
    var recording = false
    var busy = false
    var targetPID: pid_t = 0
    var targetElement: AXUIElement?
    var hasWords = false
    var focusLost = false
    var eventHandler: EventHandlerRef?
    var startKey: EventHotKeyRef?
    var stopKey: EventHotKeyRef?
    var globalMonitor: Any?
    var localMonitor: Any?
    var modifierMonitor: Any?
    var optionHeld = false
    var optionUsed = false
    var optionStarted: TimeInterval = 0
    var liveText = ""
    var liveStart: CFIndex?
    var liveEnabled = true
    struct RenderJob { var text: String; var final: Bool }
    var renderJobs: [RenderJob] = []
    var rendering = false
    var recognitionFinished = false
    var focusTimer: Timer?
    let generationLock = NSLock()
    var generation: UInt64 = 0
    var processingGeneration: UInt64 = 0
    var targetContext = ""
    var targetNeedsSpace = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        setTitle("🎙")
        let menu = NSMenu()
        menu.addItem(withTitle: "Начать диктовку  правый ⌥", action: #selector(start), keyEquivalent: "")
        menu.addItem(withTitle: "Остановить диктовку  правый ⌥", action: #selector(stop), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Выйти", action: #selector(quit), keyEquivalent: "")
        status.menu = menu
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, user in
            guard let event, let user else { return noErr }
            var hotkey = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hotkey)
            let app = Unmanaged<Dictation>.fromOpaque(user).takeUnretainedValue()
            NSLog("dictation hotkey %u", hotkey.id)
            if hotkey.id == 1 { app.start() } else if hotkey.id == 2 { app.stop() }
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
        let sig: OSType = 0x54415352
        let a = RegisterEventHotKey(UInt32(kVK_ANSI_9), UInt32(cmdKey | shiftKey), EventHotKeyID(signature: sig, id: 1), GetApplicationEventTarget(), 0, &startKey)
        let b = RegisterEventHotKey(UInt32(kVK_ANSI_0), UInt32(cmdKey | shiftKey), EventHotKeyID(signature: sig, id: 2), GetApplicationEventTarget(), 0, &stopKey)
        NSLog("dictation hotkey registrations %d %d", a, b)
        if a != noErr || b != noErr { alert("Не удалось зарегистрировать сочетания клавиш. Возможно, они уже заняты.") }
        if !CGPreflightListenEventAccess() {
            DispatchQueue.main.async {
                self.alert("Чтобы включать диктовку отдельным нажатием правого Option, разрешите приложению мониторинг ввода. Приложение использует события для обнаружения клавиши и не сохраняет нажатия.")
                _ = CGRequestListenEventAccess()
            }
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return }
            if self.optionHeld { self.optionUsed = true }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            guard flags.contains([.command, .shift]), !flags.contains(.control), !flags.contains(.option), !event.isARepeat else { return }
            if event.keyCode == UInt16(kVK_ANSI_9) { DispatchQueue.main.async { self.start() } }
            if event.keyCode == UInt16(kVK_ANSI_0) { DispatchQueue.main.async { self.stop() } }
        }
        modifierMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            guard let self, CGPreflightListenEventAccess() else { return }
            if event.keyCode != 61 {
                if self.optionHeld { self.optionUsed = true }
                return
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let held = flags.contains(.option)
            if held && !self.optionHeld {
                self.optionHeld = true
                self.optionUsed = flags.contains(.command) || flags.contains(.control) || flags.contains(.shift)
                self.optionStarted = event.timestamp
            } else if !held && self.optionHeld {
                self.optionHeld = false
                let alone = !self.optionUsed && event.timestamp - self.optionStarted < 0.6
                self.optionUsed = false
                if alone { DispatchQueue.main.async { if self.recording { self.stop() } else if !self.busy { self.start() } } }
            }
        }
        queue.async { self.loadModel() }
    }
    func setTitle(_ text: String) { DispatchQueue.main.async { self.status.button?.title = text } }
    func alert(_ text: String) { DispatchQueue.main.async { NSApp.activate(ignoringOtherApps: true); let a = NSAlert(); a.messageText = "Локальная диктовка"; a.informativeText = text; a.runModal() } }
    func loadModel() {
        guard let dir = Bundle.main.resourceURL else { return }
        var error = [CChar](repeating: 0, count: 1024)
        let model = dir.appendingPathComponent("speech.model").path
        let vad = dir.appendingPathComponent("vad.model").path
        models = model.withCString { m in vad.withCString { v in asrLoad(m, v, &error, error.count) } }
        if let models { asrThreads(models, 4); setTitle("🎙") }
        else { setTitle("⚠️"); alert("Не удалось загрузить модель: \(String(cString: error))") }
    }
    func focused(_ pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
    func targetAtFocus() -> (pid_t, AXUIElement, String, Bool)? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let element = focused(app.processIdentifier),
              let role = attribute(element, kAXRoleAttribute as String) as? String else { return nil }
        let subrole = (attribute(element, kAXSubroleAttribute as String) as? String ?? "").lowercased()
        let description = (attribute(element, kAXRoleDescriptionAttribute as String) as? String ?? "").lowercased()
        let loweredRole = role.lowercased()
        let sensitive = [loweredRole, subrole, description].contains { $0.contains("secure") || $0.contains("password") || $0.contains("парол") }
        guard !sensitive else { return nil }
        var valueWritable = DarwinBoolean(false)
        var selectionWritable = DarwinBoolean(false)
        let v = AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &valueWritable)
        let t = AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &selectionWritable)
        let knownTextRoles = [kAXTextFieldRole as String, kAXTextAreaRole as String, "AXSearchField", "AXComboBox"]
        let writable = (v == .success && valueWritable.boolValue) || (t == .success && selectionWritable.boolValue)
        guard knownTextRoles.contains(role) || writable else { return nil }
        let selection = selectedRange(element)
        var context = ""
        var needsSpace = false
        if let text = attribute(element, kAXValueAttribute as String) as? String {
            let utf16 = text as NSString
            if let selection {
                let cursor = max(0, min(selection.location, utf16.length))
                let before = utf16.substring(to: cursor)
                context = String(before.suffix(1000))
                if selection.length == 0, let last = before.last { needsSpace = !last.isWhitespace && !"([{«“\"".contains(last) }
            } else {
                context = String(text.suffix(1000))
            }
        }
        return (app.processIdentifier, element, context, needsSpace)
    }
    func currentGeneration() -> UInt64 {
        generationLock.lock(); defer { generationLock.unlock() }; return generation
    }
    func applyContext(_ session: OpaquePointer, _ context: String) {
        if !context.isEmpty { context.withCString { asrContext(session, nil, nil, $0, 0) } }
    }
    func followFocus(force: Bool = false) {
        guard recording else { return }
        let next = targetAtFocus()
        if !force, let next, next.0 == targetPID, let previous = targetElement, CFEqual(next.1, previous) { return }
        if !force && next == nil && targetElement == nil { return }
        targetPID = next?.0 ?? 0; targetElement = next?.1
        targetContext = next?.2 ?? ""; targetNeedsSpace = next?.3 ?? false
        NSLog("dictation target changed: valid=%d", targetElement == nil ? 0 : 1)
        focusLost = false; liveText = ""; liveStart = nil; liveEnabled = true
        renderJobs.removeAll(); rendering = false
        let context = targetContext, spacing = targetNeedsSpace, active = targetElement != nil
        generationLock.lock()
        generation &+= 1
        let newGeneration = generation
        queue.async {
            if let old = self.session { asrFreeSession(old); self.session = nil }
            self.processingGeneration = newGeneration; self.hasWords = spacing
            if active, let models = self.models, let fresh = "en,ru".withCString({ asrNew(models, $0, nil, nil, 2, 1) }) {
                self.applyContext(fresh, context); self.session = fresh
            }
        }
        generationLock.unlock()
        setTitle(active ? "🔴" : "🟠")
    }
    @objc func start() {
        NSLog("dictation start requested; ax=%d mic=%ld", AXIsProcessTrusted() ? 1 : 0, AVCaptureDevice.authorizationStatus(for: .audio).rawValue)
        if recording || busy { return }
        guard AXIsProcessTrusted() else {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            alert("Разрешите приложению «Локальная диктовка» управление компьютером в разделе «Универсальный доступ», затем вернитесь в нужное поле и нажмите правый ⌥.")
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in DispatchQueue.main.async { if !granted { self.alert("Разрешите доступ к микрофону в настройках macOS.") } else { self.alert("Микрофон разрешён. Выберите текстовое поле и нажмите правый ⌥.") } } }
            return
        case .authorized: break
        default: alert("Разрешите приложению доступ к микрофону в настройках macOS."); return
        }
        let target = targetAtFocus()
        targetPID = target?.0 ?? 0; targetElement = target?.1; targetContext = target?.2 ?? ""; targetNeedsSpace = target?.3 ?? false
        focusLost = false; liveText = ""; liveStart = nil; liveEnabled = true; renderJobs = []; rendering = false; recognitionFinished = false
        generationLock.lock(); generation &+= 1; let startGeneration = generation; generationLock.unlock()
        busy = true
        queue.async {
            guard let models = self.models else { DispatchQueue.main.async { self.busy = false; self.alert("Модель ещё загружается.") }; return }
            self.processingGeneration = startGeneration; self.hasWords = self.targetNeedsSpace
            if target != nil {
                guard let session = "en,ru".withCString({ asrNew(models, $0, nil, nil, 2, 1) }) else { DispatchQueue.main.async { self.busy = false; self.alert("Не удалось начать распознавание.") }; return }
                self.session = session
                self.applyContext(session, self.targetContext)
            } else { self.session = nil }
            DispatchQueue.main.async { self.beginAudio() }
        }
    }
    func beginAudio() {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let source = input.outputFormat(forBus: 0)
        guard source.sampleRate > 0, let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false), let converter = AVAudioConverter(from: source, to: outFormat) else { busy = false; queue.async { if let s = self.session { asrFreeSession(s); self.session = nil } }; alert("Не удалось подготовить микрофон."); return }
        input.installTap(onBus: 0, bufferSize: 4096, format: source) { [weak self] buffer, _ in
            guard let self else { return }
            let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * 16000 / source.sampleRate)) + 32
            guard let output = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
            var provided = false; var err: NSError?
            converter.convert(to: output, error: &err) { _, flag in
                if provided { flag.pointee = .noDataNow; return nil }
                provided = true; flag.pointee = .haveData; return buffer
            }
            guard err == nil, output.frameLength > 0, let data = output.floatChannelData?[0] else { return }
            let samples = Array(UnsafeBufferPointer(start: data, count: Int(output.frameLength)))
            self.generationLock.lock()
            let audioGeneration = self.generation
            self.queue.async {
                guard self.processingGeneration == audioGeneration, let session = self.session else { return }
                samples.withUnsafeBufferPointer { p in if let base = p.baseAddress { self.handle(asrPush(session, base, p.count), generation: audioGeneration) } }
            }
            self.generationLock.unlock()
        }
        do { try engine.start(); self.engine = engine; recording = true; busy = false; NSLog("dictation audio started"); setTitle(targetElement == nil ? "🟠" : "🔴"); focusTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.followFocus() }; followFocus() }
        catch { input.removeTap(onBus: 0); busy = false; queue.async { if let s = self.session { asrFreeSession(s); self.session = nil } }; alert("Не удалось начать запись: \(error.localizedDescription)") }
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
    func selectedRange(_ element: AXUIElement) -> CFRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return range
    }
    func updateLive(_ replacement: String) -> Bool {
        guard liveEnabled, !focusLost, NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID,
              let expected = targetElement, let current = focused(targetPID), CFEqual(expected, current),
              let range = selectedRange(current), range.length == 0 else { return false }
        if liveStart == nil { liveStart = range.location }
        guard let start = liveStart, range.location == start + liveText.utf16.count else { return false }
        if replacement == liveText { return true }
        let previous = Array(liveText)
        let next = Array(replacement)
        var common = 0
        while common < min(previous.count, next.count) && previous[common] == next[common] { common += 1 }
        let prefix = String(previous.prefix(common))
        let suffix = String(next.dropFirst(common))
        var replaceRange = CFRange(location: start + prefix.utf16.count, length: liveText.utf16.count - prefix.utf16.count)
        guard let axRange = AXValueCreate(.cfRange, &replaceRange),
              AXUIElementSetAttributeValue(current, kAXSelectedTextRangeAttribute as CFString, axRange) == .success else { return false }
        let result = AXUIElementSetAttributeValue(current, kAXSelectedTextAttribute as CFString, suffix as CFString)
        if result != .success {
            var restore = CFRange(location: range.location, length: 0)
            if let value = AXValueCreate(.cfRange, &restore) { _ = AXUIElementSetAttributeValue(current, kAXSelectedTextRangeAttribute as CFString, value) }
            return false
        }
        liveText = replacement
        return true
    }
    func enqueue(_ text: String, final: Bool) {
        if !final, let last = renderJobs.indices.last, !renderJobs[last].final { renderJobs[last].text = text }
        else { renderJobs.append(RenderJob(text: text, final: final)) }
        if !rendering { rendering = true; renderStep(epoch: currentGeneration()) }
    }
    func renderStep(epoch: UInt64) {
        guard epoch == currentGeneration() else { return }
        guard !renderJobs.isEmpty else {
            rendering = false
            if recognitionFinished { busy = false; setTitle("🎙") }
            return
        }
        let job = renderJobs[0]
        if !liveEnabled {
            if job.final && !job.text.isEmpty { insert(job.text) }
            renderJobs.removeFirst()
            DispatchQueue.main.async { self.renderStep(epoch: epoch) }
            return
        }
        let old = Array(liveText), goal = Array(job.text)
        var common = 0
        while common < min(old.count, goal.count) && old[common] == goal[common] { common += 1 }
        let backlog = goal.count - common
        let step = backlog > 30 ? 3 : (backlog > 12 ? 2 : 1)
        let next = String(goal.prefix(min(goal.count, common + step)))
        if !updateLive(next) {
            if liveText.isEmpty {
                liveEnabled = false; liveStart = nil
                DispatchQueue.main.async { self.renderStep(epoch: epoch) }
            } else {
                renderJobs.removeAll(); rendering = false
                if recording { followFocus(force: true) }
                else if recognitionFinished { busy = false; setTitle("🎙") }
            }
            return
        }
        if next == job.text {
            renderJobs.removeFirst()
            if job.final { liveText = ""; liveStart = nil }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { self.renderStep(epoch: epoch) }
    }
    func handle(_ json: UnsafePointer<CChar>?, generation eventGeneration: UInt64) {
        guard let json, let data = String(cString: json).data(using: .utf8), let events = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        for event in events {
            let type = event["type"] as? String ?? ""
            if type == "partial" {
                let words = (event["open"] as? [[String: Any]] ?? []) + (event["tail"] as? [[String: Any]] ?? [])
                let text = wordsText(words)
                DispatchQueue.main.sync { if eventGeneration == self.currentGeneration() && !self.focusLost && self.liveEnabled { self.enqueue(text, final: false) } }
            } else if type == "commit", let words = event["words"] as? [[String: Any]] {
                let text = wordsText(words)
                guard !text.isEmpty else { continue }
                DispatchQueue.main.sync { if eventGeneration == self.currentGeneration() && !self.focusLost { self.enqueue(text, final: true) } }
                hasWords = true
            }
        }
    }
    func insert(_ text: String) {
        guard !focusLost, NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPID, let expected = targetElement, let current = focused(targetPID), CFEqual(expected, current), AXIsProcessTrusted() else {
            if recording { followFocus(force: true) }
            return
        }
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        for character in text {
            let units = Array(String(character).utf16)
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true), let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else { continue }
            units.withUnsafeBufferPointer { p in down.keyboardSetUnicodeString(stringLength: p.count, unicodeString: p.baseAddress!); up.keyboardSetUnicodeString(stringLength: p.count, unicodeString: p.baseAddress!) }
            down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
        }
    }
    @objc func stop() {
        NSLog("dictation stop requested; recording=%d", recording ? 1 : 0)
        guard recording else { return }
        recording = false; busy = true; focusTimer?.invalidate(); focusTimer = nil; setTitle("⏳")
        engine?.inputNode.removeTap(onBus: 0); engine?.stop(); engine = nil
        queue.async {
            if let s = self.session { self.handle(asrFinish(s), generation: self.processingGeneration); asrFreeSession(s); self.session = nil }
            DispatchQueue.main.async { self.recognitionFinished = true; if !self.rendering { self.busy = false; self.setTitle("🎙") } }
        }
    }
    @objc func quit() { if recording { stop() }; NSApp.terminate(nil) }
}
let app = NSApplication.shared
let delegate = Dictation()
app.delegate = delegate
app.run()
