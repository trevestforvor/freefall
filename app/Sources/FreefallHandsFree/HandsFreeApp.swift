import AppKit
import AVFoundation
import FreefallClient
import SwiftUI

@MainActor final class VoiceSession: ObservableObject {
    let runner: TurnRunner
    let controller: HandsFreeController
    let guide: DesktopGuide
    @Published var desktop = false
    @Published var selected: GuideTarget?
    @Published private(set) var targets: [GuideTarget] = []
    @Published private(set) var screenAllowed = false
    @Published private(set) var accessibilityAllowed = false
    var canGuide: Bool { selected != nil && screenAllowed && accessibilityAllowed }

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
         guide: DesktopGuide? = nil) {
        self.guide = guide ?? DesktopGuide()
        controller = HandsFreeController(checkout: checkout)
        self.runner = runner
        self.mic = mic
        self.guide.onStop = { [weak self] in self?.disarm() }
        controller.onSpeechStart = { [weak self] in
            guard let self else { return }
            if self.desktop { self.guide.speechBegan() } else { self.runner.speechBegan() }
        }
        controller.onCommand = { [weak self] in self?.receive($0, correction: false) }
        controller.onCorrection = { [weak self] in self?.receive($0, correction: true) }
        controller.onStop = { [weak self] in
            guard let self else { return }
            if self.desktop { self.guide.stopQuestion() }
            else { self.runner.stop("Stopped · Microphone still on") }
        }
        controller.onBusy = { [weak self] busy in
            guard let self else { return }
            self.transcribing = busy
            if self.desktop {
                if busy { self.guide.transcribing() } else { self.guide.finishedTranscribing() }
            }
        }
        controller.onError = { [weak self] error in self?.disarm(error) }
    }

    private func receive(_ text: String, correction: Bool) {
        lastAddressed = Date()
        if desktop { guide.ask(text, correction: correction) }
        else { runner.recognize(text, correction: correction) }
    }

    func refreshTargets() {
        guard desktop, !armed, !preparing else { return }
        screenAllowed = CGPreflightScreenCaptureAccess()
        accessibilityAllowed = AXIsProcessTrusted()
        targets = HandsFreeGuideCapture.availableTargets()
        if let selected, !targets.contains(selected) { self.selected = nil }
    }

    func checkTarget() {
        guard desktop, armed else { return }
        if !guide.checkFocus() {
            disarm("Guide stopped because the selected app lost focus.")
        }
    }

    func activationChanged(_ pid: pid_t?) {
        guard desktop, armed, let pid, let selected else { return }
        if pid == selected.id { checkTarget() }
        else if guide.entered || pid != getpid() {
            disarm("Guide stopped because another app came forward.")
        }
    }

    func modeChanged() {
        disarm(desktop ? "Choose an app to use Desktop Guide." : "Click a color to try Glimmer, or start listening.")
        selected = nil
        refreshTargets()
    }

    func toggle() {
        guard !armed && !preparing else { disarm(); return }
        if desktop {
            refreshTargets()
            guard canGuide else { runner.stop("Choose a running app and allow both permissions."); return }
        }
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
                    guide.begin(selected)
                    checkTarget()
                } else {
                    runner.stop("Listening · Say “Freefall, point to the blue button.”")
                }
                watchdog = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        guard let self, token == self.generation else { return }
                        self.checkTarget()
                        guard token == self.generation else { return }
                        if self.desktop && !self.guide.entered && Date().timeIntervalSince(self.lastAddressed) > 30 {
                            self.disarm("Microphone off. Bring the selected app forward within 30 seconds of starting Guide.")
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
                        if !desktop || guide.entered { controller.push(data) }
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
        audioStream?.finish()
        audioStream = nil
        mic.stop()
        mic.onChunk = nil
        guide.end()
        controller.reset()
        runner.stop(reason)
    }
}

struct LabWindow: View {
    @ObservedObject var session: VoiceSession
    @ObservedObject var runner: TurnRunner
    @ObservedObject var guide: DesktopGuide
    @Environment(\.scenePhase) var phase
    private var micActive: Bool { session.armed || session.preparing }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Hands-free").font(.system(size: 26, weight: .semibold))
                    Text("Silero + Phonon on Mac  ·  Glimmer 1.5 on Olares")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { session.toggle() } label: {
                    Label(session.preparing ? "Cancel" : (session.armed ? "Mute" : (session.desktop ? "Start Guide" : "Start listening")),
                          systemImage: session.armed ? "mic.fill" : "mic")
                }.controlSize(.large).tint(session.armed ? .red : .accentColor).buttonStyle(.borderedProminent)
                    .disabled(!micActive && session.desktop && (!session.canGuide || runner.busy))
                Button("Stop") { session.disarm() }
                    .keyboardShortcut(.cancelAction).controlSize(.large)
            }
            Picker("Mode", selection: $session.desktop) {
                Text("Practice").tag(false)
                Text("Desktop Guide").tag(true)
            }.labelsHidden().pickerStyle(.segmented).disabled(micActive)
                .onChange(of: session.desktop) { _, _ in session.modeChanged() }
            if session.desktop {
                GuideSettings(session: session, guide: guide)
            } else {
                practice
            }
            HStack {
                if runner.busy || guide.busy || session.transcribing || session.preparing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: session.armed ? "waveform" : "mic.slash")
                        .foregroundStyle(session.armed ? Color.red : Color.secondary)
                }
                Text(session.transcribing ? "Transcribing on this Mac…" :
                     (session.desktop && session.armed ? guide.status : runner.message))
                    .font(.body.weight(.medium)).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if session.armed { Text("MIC ON").font(.caption.bold()).foregroundStyle(.red) }
            }.frame(minHeight: 32)
            Divider()
            if session.desktop {
                Text("Say “Freefall, where is Share?” Then try “Actually, where is Print?”")
                Text("Say “Stop” to clear a question. Click the stop button beside the pointer or return here to turn off the mic.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Say “Freefall, point to green.” Then interrupt with “Actually, blue.”")
                Text("Only the practice image and a color request go to Olares. No desktop capture or clicks. Escape turns off the microphone.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(26).frame(width: 652)
        .onDisappear { session.disarm() }
        .onChange(of: phase) { _, value in
            // The chosen window can completely cover the settings window.
            if value == .background && !session.desktop { session.disarm() }
            if value == .active { session.refreshTargets() }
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
            LabWindow(session: session, runner: session.runner, guide: session.guide)
        }.windowResizability(.contentSize)
    }
}
