import AVFoundation
import Foundation
import Observation
import UIKit
import os

/// A call to Aster on Forge's voice line, through the Mac's Omni server (see VoiceLine.swift).
///
/// The microphone goes to the Mac as 16 kHz PCM and Aster's speech comes back as 24 kHz PCM.
/// Everything else (when you stopped talking, the answer, when to stop speaking because you talked
/// over it) is decided on the Mac. If the line drops mid-call it's opened again into the same call.
/// Ported from Forge's own iPhone app, without CallKit: the call ends if Omni goes to the background.
@MainActor @Observable
final class VoiceCall {
    enum Phase: Equatable {
        case idle
        case connecting
        case live(VoiceCallState)
        case ended(String?)

        var isActive: Bool {
            switch self {
            case .connecting, .live: true
            case .idle, .ended: false
            }
        }
    }

    struct Line: Identifiable, Equatable {
        /// A note is something that went wrong on the line; `job` is what a job she started on the call found.
        enum Speaker { case you, aster, note, tool, job }
        let id = UUID()
        let speaker: Speaker
        var text: String
        var tool: VoiceToolUse?
    }

    private(set) var phase: Phase = .idle
    private(set) var lines: [Line] = []
    private(set) var muted = false
    private(set) var onSpeaker = false
    /// The Mac has the call and is getting Aster ready.
    private(set) var reached = false
    /// What the Mac said it's busy with, until the call moves on.
    private(set) var progress: VoiceProgress?
    /// From the end of what you said to Aster's first audio, as the Mac measured it.
    private(set) var firstAudioMs: Int?
    /// The line dropped mid-call and a new one is being opened.
    private(set) var reconnecting = false
    /// When Aster picked up, for the call's clock.
    private(set) var connectedAt: Date?
    /// Why the Mac couldn't take or keep the call, with what to do about it.
    private(set) var problem: VoiceProblem?

    private let audio = CallAudio()
    private let log = Logger(subsystem: "app.clauderemote", category: "call")
    private var request: URLRequest?
    private var line: CallSocket?
    private var receiving: Task<Void, Never>?
    private var ticking: Task<Void, Never>?
    private var reconnection: Task<Void, Never>?
    private var watchers: [NSObjectProtocol] = []
    /// The call's name on the Mac, to come back into it if the line drops.
    private var callId: String?
    /// Aster has said something since you last spoke: new sentences join that line.
    private var asterTalking = false
    /// Aster's audio bytes this call has had, over all its connections (told to the Mac on a resume).
    private var audioReceived = 0
    private var started: Double = 0
    /// When anything last came from the Mac, and when the ping now out was sent.
    private var lastHeard: Double = 0
    private var pingSent: Double?
    private var lastPing: Double = 0

    private static var now: Double { ProcessInfo.processInfo.systemUptime }

    private static var device: String {
        #if targetEnvironment(macCatalyst)
        "Omni on Mac"
        #else
        "Omni on \(UIDevice.current.model)"
        #endif
    }

    // MARK: What the screen does

    func start(api: API?) {
        guard !phase.isActive else { return }
        guard let api, let url = Self.callURL(api.base) else {
            phase = .ended("Not connected to the Mac.")
            return
        }
        log.info("Calling Aster at \(url.absoluteString, privacy: .public)")
        var request = URLRequest(url: url)
        request.setValue(api.token, forHTTPHeaderField: "x-token")
        request.timeoutInterval = 15
        self.request = request
        lines = []
        muted = false
        reached = false
        progress = nil
        firstAudioMs = nil
        reconnecting = false
        connectedAt = nil
        problem = nil
        callId = nil
        asterTalking = false
        audioReceived = 0
        phase = .connecting
        Task {
            guard await AVAudioApplication.requestRecordPermission() else {
                log.error("Call not started: no microphone permission")
                phase = .ended("Omni needs the microphone. Turn it on in Settings › Omni.")
                return
            }
            // Hung up while the prompt was up.
            guard phase == .connecting else { return }
            begin()
        }
    }

    func hangUp() {
        finish(nil)
    }

    func setMuted(_ value: Bool) {
        muted = value
        audio.micOn = !value
        send(.muted(value))
    }

    /// Between the iPhone's earpiece and its speaker (headphones and the car take over by themselves).
    func toggleSpeaker() {
        #if !targetEnvironment(macCatalyst)
        let session = AVAudioSession.sharedInstance()
        try? session.overrideOutputAudioPort(onSpeaker ? .none : .speaker)
        updateRoute()
        #endif
    }

    // MARK: The call's steps

    private func begin() {
        #if !targetEnvironment(macCatalyst)
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .allowBluetoothA2DP])
            try session.setActive(true)
        } catch {
            finish("Couldn't start the call's audio: \(error.localizedDescription)")
            return
        }
        // On the speaker unless headphones, a headset or the car are connected: you're looking at the screen.
        let outputs = session.currentRoute.outputs.map(\.portType)
        if outputs.allSatisfy({ $0 == .builtInReceiver || $0 == .builtInSpeaker }) {
            try? session.overrideOutputAudioPort(.speaker)
        }
        updateRoute()
        #endif
        watch()
        UIApplication.shared.isIdleTimerDisabled = true
        started = Self.now
        open(resume: nil)
        do {
            try audio.start()
            audio.micOn = !muted
            audio.onFailed = { [weak self] in
                Task { @MainActor in self?.finish("The call's audio stopped when the audio route changed. Call again.") }
            }
        } catch {
            finish("Couldn't start the microphone: \(error.localizedDescription)")
            return
        }
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                self?.tick()
            }
        }
    }

    /// Ends the call here: hangs up on the Mac, stops the audio and lets the audio session go.
    private func finish(_ reason: String?) {
        guard phase.isActive else { return }
        if let reason { log.error("Call ended: \(reason, privacy: .public)") } else { log.info("Call ended") }
        for task in [receiving, ticking, reconnection] { task?.cancel() }
        receiving = nil
        ticking = nil
        reconnection = nil
        reconnecting = false
        closeLine()
        audio.onMic = nil
        audio.onDrained = nil
        audio.onFailed = nil
        audio.stop()
        for w in watchers { NotificationCenter.default.removeObserver(w) }
        watchers = []
        #if !targetEnvironment(macCatalyst)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
        UIApplication.shared.isIdleTimerDisabled = false
        phase = .ended(reason)
    }

    /// Going to the background, another app or call taking the audio, and the speaker route.
    private func watch() {
        let center = NotificationCenter.default
        watchers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish("The call ended when Omni went to the background.") }
        })
        #if !targetEnvironment(macCatalyst)
        watchers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let type = raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            MainActor.assumeIsolated {
                switch type {
                case .began: self?.interrupted()
                case .ended: self?.resumeAudio()
                default: break
                }
            }
        })
        watchers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish("The iPhone's audio restarted, which ended the call. Call again.") }
        })
        watchers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateRoute() }
        })
        #endif
    }

    #if !targetEnvironment(macCatalyst)
    private func updateRoute() {
        onSpeaker = AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
    }

    /// An alarm or another app took the audio. What was queued to play is gone: say so, or the Mac waits for it.
    private func interrupted() {
        guard phase.isActive else { return }
        let wasPlaying = audio.isPlaying
        audio.stop()
        if wasPlaying { send(.playbackFinished) }
    }

    private func resumeAudio() {
        guard phase.isActive else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            try audio.start()
            audio.micOn = !muted
        } catch {
            finish("Couldn't get the call's audio back after the interruption. Call again.")
        }
    }
    #else
    private func updateRoute() {}
    #endif

    // MARK: The line

    /// Opens a connection to the voice line: the call's first, or one naming the call (`resume`) after
    /// the last one dropped.
    private func open(resume: String?) {
        guard let request else { return }
        let task = URLSession.shared.webSocketTask(with: request)
        task.maximumMessageSize = 16 << 20
        let line = CallSocket(task)
        self.line = line
        pingSent = nil
        lastPing = Self.now
        lastHeard = Self.now
        task.resume()
        send(.hello(device: Self.device, resume: resume, received: resume == nil ? nil : audioReceived,
                    playing: resume == nil ? nil : audio.isPlaying))
        // A new call on the Mac starts unmuted, and would take a muted phone's silence for a hang-up.
        if muted || resume != nil { send(.muted(muted)) }
        audio.onMic = { data in line.sendAudio(data) }
        audio.onDrained = { [weak self] in
            Task { @MainActor in self?.send(.playbackFinished) }
        }
        receiving?.cancel()
        receiving = Task { [weak self] in
            while !Task.isCancelled {
                let message: URLSessionWebSocketTask.Message
                do {
                    message = try await task.receive()
                } catch {
                    self?.dropped(line, error)
                    return
                }
                self?.handle(message, on: line)
            }
        }
    }

    /// Says goodbye to the Mac and closes the connection, if one is open.
    private func closeLine() {
        guard let line else { return }
        self.line = nil
        let goodbye = (try? JSONEncoder().encode(VoiceClientMessage.hangUp)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        line.task.send(.string(goodbye)) { [task = line.task] _ in
            task.cancel(with: .normalClosure, reason: nil)
        }
    }

    /// Twice a second: pings, a stalled line, and a call that's rung too long.
    private func tick() {
        let now = Self.now
        if phase == .connecting {
            // Loading the models takes a while the first time, longer from cold.
            let limit: Double = progress?.step == .loadingModels ? 120 : 30
            if now - started > limit {
                if reached {
                    finish("Aster didn't pick up in time.")
                } else if line?.task.response != nil {
                    finish("Your Mac took the call, but Aster's voice line never answered.")
                } else {
                    finish("Couldn't reach your Mac at \(Self.address(request)): no answer in \(Int(limit)) s.")
                }
            }
            return
        }
        guard case .live = phase, let line, !reconnecting else { return }
        if pingSent == nil, now - lastPing >= 2 {
            let sent = now
            pingSent = sent
            line.task.sendPing { [weak self] error in
                Task { @MainActor in self?.pong(line, sent: sent, failed: error != nil) }
            }
        }
        // Nothing from the Mac, not even a pong, for a while: the line is gone even if it looks open.
        if let sent = pingSent, now - sent > 6, now - lastHeard > 6 { lineLost() }
    }

    private func pong(_ line: CallSocket, sent: Double, failed: Bool) {
        guard line === self.line, pingSent == sent else { return }
        pingSent = nil
        lastPing = sent
        if !failed { lastHeard = Self.now }
    }

    /// The line stalled or dropped mid-call: open a new one into the same call, for up to 30 seconds.
    private func lineLost() {
        guard case .live = phase, !reconnecting, let old = line else { return }
        reconnecting = true
        old.task.cancel(with: .goingAway, reason: nil)
        line = nil
        audio.onMic = nil
        let since = Self.now
        reconnection = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.reconnecting else { return }
                guard Self.now - since < 30 else {
                    self.finish("Lost the line to your Mac.")
                    return
                }
                self.open(resume: self.callId)
                let attempt = self.line
                let opened = Self.now
                // A try that hasn't heard from the Mac in 5 s is cut (it may be half open through Tailscale).
                while self.reconnecting, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard let attempt, !attempt.failed else { break }
                    if Self.now - opened > (attempt.heard ? 30 : 5) { break }
                }
                guard self.reconnecting, !Task.isCancelled else { return }
                attempt?.task.cancel(with: .goingAway, reason: nil)
                if attempt?.failed == true { try? await Task.sleep(for: .seconds(1)) }
            }
        }
    }

    private func dropped(_ line: CallSocket, _ error: Error) {
        guard line === self.line else { return }
        line.failed = true
        log.error("Call line dropped: \(error.localizedDescription, privacy: .public), HTTP \((line.task.response as? HTTPURLResponse)?.statusCode ?? 0)")
        if reconnecting { return }
        if let problem {
            finish(problem.title)
        } else if phase == .connecting {
            finish(Self.refusal(line.task, error, address: Self.address(request)))
        } else if case .live = phase {
            // The Mac hung up, or the line broke.
            if line.task.closeCode == .normalClosure { finish(nil) } else { lineLost() }
        }
    }

    /// Why a call never got through: what the Mac's Omni answered (its reason comes in `x-omni-error`),
    /// or the network's own error when nothing answered.
    static func refusal(_ task: URLSessionWebSocketTask, _ error: Error, address: String) -> String {
        let response = task.response as? HTTPURLResponse
        let reason = response?.value(forHTTPHeaderField: "x-omni-error").flatMap { $0.isEmpty ? nil : $0 }
        switch response?.statusCode {
        case 401?: return "The Mac didn't accept Omni's key."
        case 404?: return "This Mac's Omni doesn't offer calls to Aster. Update Omni on the Mac."
        case 502?, 503?: return reason ?? "Forge's voice line isn't answering on your Mac."
        case let status?: return reason ?? "Your Mac answered \(status) instead of putting the call through."
        case nil: return "Couldn't reach your Mac at \(address): \(error.localizedDescription)"
        }
    }

    /// "mac-studio:8798", for messages.
    private static func address(_ request: URLRequest?) -> String {
        guard let url = request?.url, let host = url.host() else { return "its address" }
        return url.port.map { "\(host):\($0)" } ?? host
    }

    // MARK: From the Mac

    private func handle(_ message: URLSessionWebSocketTask.Message, on line: CallSocket) {
        guard line === self.line else { return }
        lastHeard = Self.now
        line.heard = true
        switch message {
        case .data(let data):
            audioReceived += data.count
            audio.play(data)
        case .string(let text):
            guard let message = try? JSONDecoder().decode(VoiceServerMessage.self, from: Data(text.utf8)) else { return }
            handle(message)
        @unknown default:
            break
        }
    }

    private func handle(_ message: VoiceServerMessage) {
        reached = true
        switch message {
        case .ready(let call):
            progress = nil
            if reconnecting {
                reconnecting = false
                if let call, let callId, call != callId {
                    // The Mac had already let the call go: this is a new one.
                    note("The line was down too long, so Aster started a new call.")
                    audioReceived = 0
                }
            }
            callId = call
            if phase == .connecting { phase = .live(.listening) }
            if connectedAt == nil { connectedAt = Date() }
        case .state(let state):
            if phase.isActive { phase = .live(state) }
            if state != .thinking { progress = nil }
        case .heard(let text):
            asterTalking = false
            lines.append(Line(speaker: .you, text: text))
        case .said(let text):
            progress = nil
            // A job's steps that came in while Aster talked don't split what it's saying.
            if asterTalking, let last = lines.lastIndex(where: { $0.speaker != .tool }), lines[last].speaker == .aster {
                lines[last].text += " " + text
            } else {
                lines.append(Line(speaker: .aster, text: text))
            }
            asterTalking = true
        case .stopAudio:
            audio.stopPlayback()
            asterTalking = false
        case .timing(let ms):
            firstAudioMs = ms
        case .problem(let text):
            note(text)
        case .progress(let progress):
            self.progress = progress
        case .unavailable(let problem):
            // The Mac hangs up next.
            self.problem = problem
            finish(problem.title)
        case .replay:
            // The line came back mid-answer: the answer comes again from its start.
            audio.stopPlayback()
            let you = lines.lastIndex(where: { $0.speaker == .you }) ?? -1
            lines = lines.enumerated().filter { $0.offset <= you || $0.element.speaker != .aster }.map(\.element)
            asterTalking = false
        case .tool(let use):
            if let row = lines.lastIndex(where: { $0.tool?.id == use.id }) {
                lines[row].tool = use
                lines[row].text = use.title
            } else {
                lines.append(Line(speaker: .tool, text: use.title, tool: use))
            }
        case .job(let job):
            if job.state != .running, let summary = job.summary, !summary.isEmpty { lines.append(Line(speaker: .job, text: summary)) }
        }
        // A job's steps can come thick and fast: the oldest rows go first.
        if lines.count > 80 { lines.removeFirst(lines.count - 80) }
    }

    private func send(_ message: VoiceClientMessage) {
        guard let line, let data = try? JSONEncoder().encode(message) else { return }
        line.task.send(.string(String(decoding: data, as: UTF8.self))) { _ in }
    }

    private func note(_ text: String) {
        lines.append(Line(speaker: .note, text: text))
    }

    /// ws(s)://<Mac>/api/voice/forge, from the server's own address.
    private static func callURL(_ base: URL) -> URL? {
        guard var parts = URLComponents(url: base, resolvingAgainstBaseURL: true) else { return nil }
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        parts.path = VoiceLine.path
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }
}

extension VoiceCall {
    /// The big line on the call screen.
    var statusLine: String {
        switch phase {
        case .idle: "Calling…"
        case .connecting: reached ? "Ringing…" : "Calling…"
        case .live where reconnecting: "Reconnecting…"
        case .live(.listening): muted ? "Muted" : "Listening"
        case .live(.hearing): "Hearing you"
        case .live(.thinking): "Thinking"
        case .live(.speaking): "Speaking"
        // The Mac said why it can't take the call; or the call never got through; or it just ended.
        // The reason, if any, is the line below.
        case .ended(let reason): problem != nil ? "Can't connect" : reason != nil && connectedAt == nil ? "Call failed" : "Call ended"
        }
    }

    /// The line under it: what the Mac is busy with, why the call ended, or how quickly Aster answered.
    var detailLine: String? {
        switch phase {
        case .ended(let reason): return reason
        case .connecting:
            if progress?.step == .loadingModels { return "Loading \(progress?.detail ?? "Aster's models") on your Mac" }
            return reached ? "Aster is getting ready on your Mac" : "Reaching your Mac"
        case .live where reconnecting:
            return "Lost the line to your Mac. Picking the call back up."
        case .live(.thinking):
            switch progress?.step {
            case .loadingModels: return "Loading \(progress?.detail ?? "a model") on your Mac"
            case .transcribing: return "Working out what you said"
            case .answering: return "Working on the answer"
            default: break
            }
            fallthrough
        default:
            return firstAudioMs.map { "Answered \(String(format: "%.1f", Double($0) / 1000)) s after you stopped" }
        }
    }
}

/// One WebSocket to the voice line, and how much microphone audio sent on it hasn't gone out yet.
/// The microphone sends from an audio thread.
final class CallSocket: @unchecked Sendable {
    let task: URLSessionWebSocketTask
    private let lock = NSLock()
    private var unsent = 0
    private var _failed = false
    private var _heard = false

    init(_ task: URLSessionWebSocketTask) { self.task = task }

    var failed: Bool {
        get { lock.withLock { _failed } }
        set { lock.withLock { _failed = newValue } }
    }

    /// Something has come from the Mac on this connection.
    var heard: Bool {
        get { lock.withLock { _heard } }
        set { lock.withLock { _heard = newValue } }
    }

    func sendAudio(_ data: Data) {
        // Past a few seconds behind, what you say is stale: drop it rather than queue it.
        let count = data.count
        guard lock.withLock({ () -> Bool in
            guard unsent < VoiceLine.micSampleRate * 2 * 4 else { return false }
            unsent += count
            return true
        }) else { return }
        task.send(.data(data)) { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.unsent -= count }
        }
    }
}

// MARK: - Audio

/// The microphone, converted to 16 kHz mono PCM for the Mac, and a player for Aster's 24 kHz speech.
/// Voice processing cancels Aster's own voice out of the microphone, so you can talk over it.
///
/// Its callbacks come on audio threads; the lock guards what they share.
final class CallAudio: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let speechFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: Double(VoiceLine.speechSampleRate), channels: 1, interleaved: false)!
    private let micFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: Double(VoiceLine.micSampleRate), channels: 1, interleaved: true)!
    private let lock = NSLock()
    private let log = Logger(subsystem: "app.clauderemote", category: "call")
    private var converter: AVAudioConverter?
    private var running = false
    private var attached = false
    /// A second tap on the input node throws an exception that ends the app, so it's tracked.
    private var tapped = false
    private var configurationObserver: NSObjectProtocol?
    /// Aster's speech queued to play: bumped when playback is cut off, so the cut pieces' callbacks are ignored.
    private var generation = 0
    private var pending = 0
    private var lastPiece = 0
    /// When what's queued should have finished playing (0: nothing queued).
    private var playEnd: TimeInterval = 0
    private var _micOn = true
    private var _onMic: ((Data) -> Void)?
    private var _onDrained: (() -> Void)?
    private var _onFailed: (() -> Void)?

    var isPlaying: Bool { lock.withLock { pending > 0 } }

    var micOn: Bool {
        get { lock.withLock { _micOn } }
        set { lock.withLock { _micOn = newValue } }
    }

    var onMic: ((Data) -> Void)? {
        get { lock.withLock { _onMic } }
        set { lock.withLock { _onMic = newValue } }
    }

    /// All of Aster's speech that was queued has played.
    var onDrained: (() -> Void)? {
        get { lock.withLock { _onDrained } }
        set { lock.withLock { _onDrained = newValue } }
    }

    /// The audio stopped for good (a route change it couldn't come back from).
    var onFailed: (() -> Void)? {
        get { lock.withLock { _onFailed } }
        set { lock.withLock { _onFailed = newValue } }
    }

    func start() throws {
        guard !lock.withLock({ running }) else { return }
        // Echo cancellation. The simulator may not have it; the call still works there.
        do {
            try engine.inputNode.setVoiceProcessingEnabled(true)
        } catch {
            log.error("No echo cancellation: \(error.localizedDescription, privacy: .public)")
        }
        if !attached {
            engine.attach(player)
            attached = true
        }
        engine.connect(player, to: engine.mainMixerNode, format: speechFormat)
        var started = false
        defer {
            if !started {
                removeMicTap()
                engine.stop()
            }
        }
        try listen()
        engine.prepare()
        try engine.start()
        player.play()
        lock.withLock { running = true }
        started = true
        // A headset or the car connecting changes the hardware format and stops the engine.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.restart(try: 0)
        }
    }

    func stop() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        removeMicTap()
        lock.withLock {
            running = false
            generation += 1
            pending = 0
            playEnd = 0
        }
        player.stop()
        engine.stop()
    }

    /// The engine stopped for a new route. Brings it back, a couple of times if it must, then gives up
    /// out loud: a call that looks live but hears nothing is worse than one that ends.
    private func restart(try number: Int) {
        guard lock.withLock({ running }) else { return }
        do {
            removeMicTap()
            engine.connect(player, to: engine.mainMixerNode, format: speechFormat)
            try listen()
            try engine.start()
            // What was queued was thrown away with the old route: count it as played.
            let drained = lock.withLock { () -> Bool in
                let had = pending > 0
                generation += 1
                pending = 0
                playEnd = 0
                return had
            }
            player.stop()
            player.play()
            if drained { onDrained?() }
        } catch {
            log.error("Call audio didn't restart: \(error.localizedDescription, privacy: .public)")
            if number < 2 {
                DispatchQueue.main.asyncAfter(deadline: .now() + (number == 0 ? 0.3 : 1)) { [weak self] in
                    self?.restart(try: number + 1)
                }
            } else {
                lock.withLock { running = false }
                onFailed?()
            }
        }
    }

    private func listen() throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0, let converter = AVAudioConverter(from: format, to: micFormat) else {
            throw NSError(domain: "Omni", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone"])
        }
        converter.downmix = true
        lock.withLock { self.converter = converter }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.capture(buffer)
        }
        lock.withLock { tapped = true }
    }

    private func removeMicTap() {
        guard lock.withLock({ tapped }) else { return }
        engine.inputNode.removeTap(onBus: 0)
        lock.withLock { tapped = false }
    }

    private func capture(_ buffer: AVAudioPCMBuffer) {
        let (on, converter, onMic) = lock.withLock { (_micOn, self.converter, _onMic) }
        guard on, let converter, let onMic else { return }
        let ratio = micFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: micFormat, frameCapacity: capacity) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, output.frameLength > 0, let samples = output.int16ChannelData else { return }
        onMic(Data(bytes: samples[0], count: Int(output.frameLength) * 2))
    }

    /// Plays a piece of Aster's speech (24 kHz Int16) after what's already queued.
    func play(_ pcm: Data) {
        let frames = pcm.count / 2
        guard frames > 0, lock.withLock({ running }),
              let buffer = AVAudioPCMBuffer(pcmFormat: speechFormat, frameCapacity: AVAudioFrameCount(frames)),
              let channel = buffer.floatChannelData?[0]
        else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        pcm.withUnsafeBytes { raw in
            for index in 0 ..< frames {
                channel[index] = Float(raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)) / 32_768
            }
        }
        let now = ProcessInfo.processInfo.systemUptime
        let (generation, piece, end) = lock.withLock { () -> (Int, Int, TimeInterval) in
            pending += 1
            lastPiece += 1
            playEnd = max(now, playEnd) + Double(frames) / speechFormat.sampleRate
            return (self.generation, lastPiece, playEnd)
        }
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.played(generation)
        }
        if engine.isRunning, !player.isPlaying { player.play() }
        // The played-back callback sometimes never comes: by a moment after the end, count it as played.
        DispatchQueue.global().asyncAfter(deadline: .now() + (end - now) + 0.6) { [weak self] in
            self?.overdue(generation, piece)
        }
    }

    /// You talked over Aster: drop what hasn't played yet.
    func stopPlayback() {
        lock.withLock {
            generation += 1
            pending = 0
            playEnd = 0
        }
        player.stop()
        if lock.withLock({ running }), engine.isRunning { player.play() }
    }

    private func played(_ generation: Int) {
        let drained = lock.withLock { () -> Bool in
            guard generation == self.generation, pending > 0 else { return false }
            pending -= 1
            if pending == 0 { playEnd = 0 }
            return pending == 0
        }
        if drained { onDrained?() }
    }

    private func overdue(_ generation: Int, _ piece: Int) {
        let drained = lock.withLock { () -> Bool in
            guard generation == self.generation, piece == lastPiece, pending > 0 else { return false }
            pending = 0
            playEnd = 0
            return true
        }
        if drained { onDrained?() }
    }
}
