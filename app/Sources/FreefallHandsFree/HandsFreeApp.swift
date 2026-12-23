import AppKit
import AVFoundation
import CoreAudio
import FreefallClient
import FreefallCore
import SwiftUI

enum HandsFreeMode: Hashable {
    case practice, guide, actions, goals

    var startTitle: String {
        switch self {
        case .practice: return "Start listening"
        case .guide: return "Start Guide"
        case .actions: return "Start Actions"
        case .goals: return "Start Goals"
        }
    }
}

/// Resolve the device again at Start. Core Audio can assign a new numeric
/// ID after reconnection. Never silently substitute an unplugged selection.
struct MicrophoneInputs {
    var devices: [AudioInputDevice] = []
    var systemID: AudioDeviceID?

    static func current() -> Self {
        let devices = CoreAudioInputs().inputDevices()
        var property = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let result = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, &id)
        return Self(devices: devices, systemID: result == noErr && id != 0 ? id : nil)
    }

    var systemLabel: String {
        guard let device = devices.first(where: { $0.id == systemID }) else { return "System default" }
        return "Default · \(device.name)"
    }

    func id(for uid: String?) -> AudioDeviceID? {
        guard let uid else { return systemID }
        return MicrophoneChoice.resolve(uid: uid, in: devices)?.id
    }
}

/// Keep meter refreshes separate from the settings window and voice pipeline.
/// A slow UI can lose level samples, never audio packets.
@MainActor final class InputMeter: ObservableObject {
    static let count = 12
    @Published private(set) var bars = 0
    private(set) var hasSignal = false
    private var task: Task<Void, Never>?

    func start(_ mic: any MicrophoneStreaming) {
        stop()
        let (levels, output) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
        mic.onLevel = { @Sendable level in output.yield(level) }
        task = Task { [weak self] in
            for await level in levels {
                guard !Task.isCancelled, let self else { return }
                let value = level.isFinite ? min(1, max(0, level)) : 0
                let bars = Int(ceil(value * Double(Self.count)))
                if bars > 0 { self.hasSignal = true }
                if self.bars != bars { self.bars = bars }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        bars = 0
        hasSignal = false
    }
}

@MainActor final class VoiceSession: ObservableObject {
    let runner: TurnRunner
    let controller: HandsFreeController
    let guide: DesktopGuide
    let actions: DesktopActions
    @Published var mode: HandsFreeMode = .practice
    var desktop: Bool { mode != .practice }
    var isActing: Bool { mode == .actions || mode == .goals }
    var entered: Bool { isActing ? actions.entered : guide.entered }
    @Published var selected: GuideTarget? {
        didSet { if selected != oldValue { automaticSteps = false } }
    }
    @Published var automaticSteps = false
    var canAutomate: Bool {
        guard isActing, let selected else { return false }
        return HandsFreeActionBackend.supportsAutomaticTarget(selected)
    }
    var startTitle: String { mode == .actions && automaticSteps ? "Start Hands-free" : mode.startTitle }
    @Published private(set) var targets: [GuideTarget] = []
    @Published private(set) var screenAllowed = false
    @Published private(set) var accessibilityAllowed = false
    var canGuide: Bool {
        guard selected != nil, screenAllowed, accessibilityAllowed else { return false }
        return mode == .goals || automaticSteps ? canAutomate : true
    }

    let meter = InputMeter()
    @Published private(set) var inputs = MicrophoneInputs()
    @Published var microphoneUID: String?
    @Published private(set) var speechDetected = false
    @Published private var missedQuestion = false
    @Published private var quietInput = false

    var microphoneStatus: String {
        if preparing { return "Starting…" }
        if !armed { return "Mic off" }
        if desktop && !entered { return "Waiting for app" }
        if transcribing { return "Transcribing" }
        return speechDetected ? "Speech detected" : "Listening"
    }

    var statusText: String {
        guard armed else { return runner.message }
        if transcribing { return "Transcribing on this Mac…" }
        if quietInput && !speechDetected && !runner.busy && !desktop {
            return "No input level yet. Check mute and input gain, or stop and choose a different microphone."
        }
        if isActing { return actions.status }
        if mode == .guide {
            return missedQuestion ? "I heard speech. Start a question with “Freefall”." : guide.status
        }
        return runner.message
    }

    func refreshInputs() {
        if !armed && !preparing { inputs = .current() }
    }

    private let mic: any MicrophoneStreaming
    private var watch = MicrophoneAudioWatch()
    private var audioStream: AsyncStream<Data>.Continuation?
    private var generation = UUID()
    private var watchdog: Task<Void, Never>?
    private var lastAddressed = Date()
    @Published private(set) var armed = false
    @Published private(set) var preparing = false
    @Published private(set) var transcribing = false

    init(runner: TurnRunner, mic: any MicrophoneStreaming = MicStreamer(), checkout: URL? = nil,
         guide: DesktopGuide? = nil, actions: DesktopActions? = nil) {
        self.actions = actions ?? DesktopActions(checkout: checkout)
        self.guide = guide ?? DesktopGuide()
        controller = HandsFreeController(checkout: checkout)
        self.runner = runner
        self.mic = mic
        self.actions.onStop = { [weak self] reason in self?.disarm(reason) }
        self.guide.onStop = { [weak self] in self?.disarm() }
        controller.onSpeechStart = { [weak self] in
            guard let self else { return }
            self.speechDetected = true
            self.missedQuestion = false
            switch self.mode {
            case .actions, .goals: self.actions.speechBegan()
            case .guide: self.guide.speechBegan()
            case .practice: self.runner.speechBegan()
            }
        }
        controller.onCommand = { [weak self] in self?.receive($0, correction: false) }
        controller.onCorrection = { [weak self] in self?.receive($0, correction: true) }
        controller.onStop = { [weak self] in
            guard let self else { return }
            if self.isActing { self.actions.cancel() }
            else if self.desktop { self.guide.stopQuestion() }
            else { self.runner.stop("Stopped · Microphone still on") }
        }
        controller.onPracticeColor = { [weak self] color in
            guard let self, self.mode == .practice, let target = Target(rawValue: color) else { return false }
            self.lastAddressed = Date()
            self.runner.request(target)
            return true
        }
        controller.onUnaddressed = { [weak self] in
            guard let self else { return }
            switch self.mode {
            case .practice: self.runner.unaddressed()
            case .guide: self.missedQuestion = true
            case .actions, .goals: self.actions.unaddressed()
            }
        }
        controller.onBusy = { [weak self] busy in
            guard let self else { return }
            self.speechDetected = false
            self.transcribing = busy
            if self.isActing { self.actions.transcribing(busy) }
            else if self.desktop {
                if busy { self.guide.transcribing() } else { self.guide.finishedTranscribing() }
            }
        }
        controller.onError = { [weak self] error in self?.disarm(error) }
    }

    private func receive(_ text: String, correction: Bool) {
        lastAddressed = Date()
        if isActing { actions.receive(text, correction: correction) }
        else if desktop { guide.ask(text, correction: correction) }
        else { runner.recognize(text, correction: correction) }
    }

    func refreshTargets() {
        guard desktop, !armed, !preparing else { return }
        screenAllowed = CGPreflightScreenCaptureAccess()
        accessibilityAllowed = AXIsProcessTrusted()
        targets = HandsFreeGuideCapture.availableTargets().filter { target in
            if mode == .goals { return HandsFreeActionBackend.supportsAutomaticTarget(target) }
            return !isActing || HandsFreeActionBackend.supports(target)
        }
        if let selected, !targets.contains(selected) { self.selected = nil }
    }

    func checkTarget() {
        guard desktop, armed else { return }
        let focused = isActing ? actions.checkFocus() : guide.checkFocus()
        if !focused && armed {
            disarm("Stopped because the selected window changed or lost focus.")
        }
    }

    func activationChanged(_ pid: pid_t?) {
        guard desktop, armed, let pid, let selected else { return }
        if pid == selected.id { checkTarget() }
        else if entered || pid != getpid() {
            disarm("Microphone off because another app came forward.")
        }
    }

    func modeChanged() {
        switch mode {
        case .practice: disarm("Click a color to try Glimmer, or start listening.")
        case .guide: disarm("Choose an app to use Desktop Guide.")
        case .actions: disarm("Choose a visible app and how you want to approve actions.")
        case .goals: disarm("Choose an app whose window you’re comfortable sharing with Olares.")
        }
        selected = nil
        refreshTargets()
    }

    func toggle() {
        guard !armed && !preparing else { disarm(); return }
        if desktop {
            refreshTargets()
            guard canGuide else {
                runner.stop("Choose a running app and allow both permissions.")
                return
            }
        }
        // Hold the selected scope through asynchronous permission prompts.
        let requestedMode = mode
        let requestedMic = microphoneUID
        let requestedTarget = selected
        let requestedAutomatic = automaticSteps
        let token = UUID()
        generation = token
        preparing = true
        runner.stop("Checking Silero and Phonon on this Mac…")
        Task { [self] in
            do {
                try await controller.checkHealth()
                guard token == generation else { return }
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                guard token == generation else { return }
                guard granted else { disarm("Allow microphone access for HandsFree in System Settings."); return }
                guard mode == requestedMode, selected == requestedTarget, requestedMic == microphoneUID,
                      automaticSteps == requestedAutomatic, !desktop || canGuide else {
                    disarm("The selected mode, app or microphone changed. Start again.")
                    return
                }
                inputs = .current()
                let inputID = inputs.id(for: requestedMic)
                guard let inputID else {
                    disarm("That microphone disconnected. Choose another input and start again.")
                    return
                }
                mic.deviceID = inputID
                (mic as? MicStreamer)?.requireSelectedDevice = true
                meter.start(mic)
                // Bounded stream: never build an unbounded queue on the audio thread.
                let (stream, output) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(25))
                audioStream = output
                mic.onChunk = { data in
                    if case .dropped = output.yield(data) { output.finish() }
                }
                try mic.start()
                armed = true
                preparing = false
                lastAddressed = Date()
                watch.start(now: ProcessInfo.processInfo.systemUptime)
                if desktop, let selected {
                    if mode == .goals {
                        actions.begin(selected, automatic: true, goals: true)
                    } else if mode == .actions {
                        actions.begin(selected, automatic: automaticSteps)
                    } else {
                        guide.begin(selected)
                    }
                    checkTarget()
                    guard token == generation else { return }
                } else {
                    runner.stop("Try “Click on the blue button” or “Freefall, point to green.”")
                }
                let started = ContinuousClock.now
                watchdog = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        guard let self, token == self.generation else { return }
                        let quiet = !self.meter.hasSignal && ContinuousClock.now - started > .seconds(4)
                        if quiet != self.quietInput { self.quietInput = quiet }
                        self.checkTarget()
                        guard token == self.generation else { return }
                        if self.desktop && !self.entered && Date().timeIntervalSince(self.lastAddressed) > 30 {
                            self.disarm("Microphone off. Bring the selected app forward within 30 seconds of starting.")
                        } else if self.watch.check(now: ProcessInfo.processInfo.systemUptime) {
                            self.disarm("No microphone audio. Check your input and try again.")
                        } else if Date().timeIntervalSince(self.lastAddressed) > 300 {
                            self.disarm("Microphone off after five minutes of inactivity.")
                        }
                    }
                }
                await withTaskCancellationHandler {
                    for await data in stream {
                        guard token == generation, armed else { break }
                        watch.pcm(now: ProcessInfo.processInfo.systemUptime)
                        if !desktop || entered { controller.push(data) }
                    }
                    if token == generation { disarm("Audio buffer filled. Please try again.") }
                } onCancel: { output.finish() }
            } catch {
                if token == generation {
                    disarm((error as? LocalizedError)?.errorDescription ?? "Unable to start. Check Phonon and microphone permissions.")
                }
            }
        }
    }

    func disarm(_ reason: String = "Stopped · Microphone off") {
        generation = UUID()
        watchdog?.cancel()
        watchdog = nil
        watch.stop()
        preparing = false
        armed = false
        transcribing = false
        speechDetected = false
        missedQuestion = false
        meter.stop()
        quietInput = false
        audioStream?.finish()
        audioStream = nil
        mic.stop()
        mic.onLevel = nil
        mic.onChunk = nil
        automaticSteps = false
        actions.end()
        guide.end()
        controller.reset()
        runner.stop(reason)
    }
}

private struct InputLevelView: View {
    @ObservedObject var meter: InputMeter

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<InputMeter.count, id: \.self) { index in
                Capsule()
                    .fill(index < meter.bars ? Color.green : Color.secondary.opacity(0.23))
                    .frame(width: 5, height: 13)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone level")
        .accessibilityValue("\(meter.bars) of \(InputMeter.count)")
    }
}

struct LabWindow: View {
    @ObservedObject var session: VoiceSession
    @ObservedObject var runner: TurnRunner
    @ObservedObject var guide: DesktopGuide
    @ObservedObject var actions: DesktopActions
    @Environment(\.scenePhase) var phase
    private var micActive: Bool { session.armed || session.preparing }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Hands-free").font(.system(size: 26, weight: .semibold))
                    Text("Silero + Phonon on Mac  ·  Glimmer 1.5 on Olares")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { session.toggle() } label: {
                    Label(session.preparing ? "Cancel" : (session.armed ? "Mute" : session.startTitle),
                          systemImage: session.armed ? "mic.fill" : "mic")
                }.controlSize(.large).tint(session.armed ? .red : .accentColor).buttonStyle(.borderedProminent)
                    .disabled(!micActive && session.desktop && (!session.canGuide || runner.busy))
                Button("Stop") { session.disarm() }
                    .keyboardShortcut(.cancelAction).controlSize(.large)
            }
            Picker("Mode", selection: $session.mode) {
                Text("Practice").tag(HandsFreeMode.practice)
                Text("Desktop Guide").tag(HandsFreeMode.guide)
                Text("Actions").tag(HandsFreeMode.actions)
                Text("Glimmer Goals").tag(HandsFreeMode.goals)
            }.labelsHidden().pickerStyle(.segmented).disabled(micActive)
                .onChange(of: session.mode) { _, _ in session.modeChanged() }
            microphone
            if session.desktop {
                GuideSettings(session: session, guide: guide)
            } else {
                practice
            }
            HStack {
                if runner.busy || guide.busy || actions.busy || session.transcribing || session.preparing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: session.armed ? "waveform" : "mic.slash")
                        .foregroundStyle(session.armed ? Color.red : Color.secondary)
                }
                Text(session.statusText)
                    .font(.body.weight(.medium)).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                Spacer()
            }.frame(minHeight: 32)
            Divider()
            if session.mode == .goals {
                Text(session.selected?.usesWebGoals == true ?
                     "Try “Freefall, scroll down and open Mountain Trails.” Say “Actually, open Summit Guide” to change course." :
                     "Try “Freefall, show me results for blue sky.” Before typing starts, say “Actually, find green hills.”")
                    .fixedSize(horizontal: false, vertical: true)
                Text("Say “Stop” to cancel the remaining steps. The mic stays on. Press Esc to mute. Completed clicks and inserted text stay in place.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            } else if session.isActing && session.automaticSteps {
                Text("Try “Freefall, search for blue sky.” Say “Actually, search for green hills” before typing starts.")
                    .fixedSize(horizontal: false, vertical: true)
                Text("Say “Stop” to cancel the remaining steps. Esc turns off the mic. Completed clicks and inserted text stay in place.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            } else if session.isActing {
                Text("Try “Freefall, click the search field” or “Freefall, type blue sky.”")
                Text("Say “Actually, type green hills” to revise. Say “Stop” to cancel, or press Esc to turn off the microphone. Text already inserted stays in place.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            } else if session.desktop {
                Text("Say “Freefall, where is Share?” Then try “Actually, where is Print?”")
                Text("Say “Stop” to clear a question. Click the stop button beside the pointer or return here to turn off the mic.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("In Practice, say “Click on blue.” Change your mind with “Actually, green.”")
                Text("Only the practice image and a color request go to Olares. No desktop capture or clicks. Escape turns off the microphone.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(26).frame(width: 652)
        .onAppear { session.refreshInputs() }
        .onDisappear { session.disarm() }
        .onChange(of: phase) { _, value in
            // The chosen window can completely cover the settings window.
            if value == .background && !session.desktop { session.disarm() }
            if value == .active { session.refreshInputs(); session.refreshTargets() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)) { event in
            let app = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            session.activationChanged(app?.processIdentifier)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in session.disarm() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in session.disarm() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in session.disarm() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.sessionDidResignActiveNotification)) { _ in session.disarm() }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))) { _ in session.disarm() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in session.disarm() }
    }

    private var microphone: some View {
        HStack(spacing: 10) {
            Label(session.microphoneStatus, systemImage: session.armed ? "mic.fill" : "mic.slash")
                .font(.callout.weight(.semibold))
                .foregroundStyle(session.armed ? Color.primary : Color.secondary)
                .frame(width: 132, alignment: .leading)
            InputLevelView(meter: session.meter)
                .help("Speak while listening. If the bars stay empty, mute and choose a different microphone.")
            Spacer()
            Picker("Microphone", selection: $session.microphoneUID) {
                Text(session.inputs.systemLabel).tag(String?.none)
                ForEach(session.inputs.devices, id: \.uid) { device in
                    Text(device.name).tag(Optional(device.uid))
                }
                if let uid = session.microphoneUID, session.inputs.id(for: uid) == nil {
                    Text("Disconnected input").tag(Optional(uid))
                }
            }
            .labelsHidden().lineLimit(1).frame(width: 295).disabled(micActive)
            Button { session.refreshInputs() } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Refresh microphone list").accessibilityLabel("Refresh microphone list").disabled(micActive)
        }
    }

    @ViewBuilder private var practice: some View {
        HStack {
            Label("Practice window", systemImage: "rectangle.dashed")
                .font(.headline)
            Spacer()
            Button { runner.flip() } label: {
                Label("Swap sides", systemImage: "arrow.left.arrow.right")
            }.disabled(micActive)
        }
        ZStack {
            RoundedRectangle(cornerRadius: 15).fill(Color(red: 244/255, green: 246/255, blue: 250/255))
            ForEach(Target.allCases, id: \.self) { color in
                let left = (color == .blue) != runner.swapped
                Button {
                    if !micActive { runner.request(color) }
                } label: {
                    Text(color.rawValue.capitalized).font(.system(size: 27, weight: .semibold))
                        .foregroundStyle(.white).frame(width: 192, height: 108)
                        .background(color == .blue ? Color(red: 22/255, green: 89/255, blue: 212/255)
                                                   : Color(red: 0, green: 128/255, blue: 68/255))
                }.buttonStyle(.plain).allowsHitTesting(!micActive).accessibilityHidden(micActive).position(x: left ? 150 : 450, y: 180)
                    .accessibilityLabel("Ask Glimmer to locate \(color.rawValue)")
            }
            if let result = runner.marker, let x = result.x, let y = result.y {
                RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.85), lineWidth: 4)
                    .frame(width: 206, height: 122)
                    .environment(\.colorScheme, .light)
                    .position(x: 0.6 * CGFloat(x), y: 0.6 * CGFloat(y))
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }.frame(width: 600, height: 360)
    }
}

@main @MainActor struct HandsFreeApp: App {
    @StateObject private var session = VoiceSession(runner: TurnRunner())
    var body: some Scene {
        Window("Freefall HandsFree", id: "practice") {
            LabWindow(session: session, runner: session.runner, guide: session.guide, actions: session.actions)
        }.windowResizability(.contentSize)
    }
}
