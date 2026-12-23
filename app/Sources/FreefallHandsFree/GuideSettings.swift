import AppKit
import SwiftUI
import FreefallClient

struct GuideSettings: View {
    @ObservedObject var session: VoiceSession
    @ObservedObject var guide: DesktopGuide
    private var locked: Bool { session.armed || session.preparing }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Shared app", systemImage: "macwindow").font(.headline)
                    Spacer()
                    Button { session.refreshTargets() } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }.disabled(locked)
                }
                Picker("Shared app", selection: $session.selected) {
                    Text("Choose a visible app…").tag(GuideTarget?.none)
                    ForEach(session.targets) { target in
                        let duplicate = session.targets.contains { $0.id != target.id && $0.name == target.name }
                        Text(duplicate ? "\(target.name) (\(String(target.id)))" : target.name).tag(Optional(target))
                    }
                }.labelsHidden().frame(maxWidth: .infinity).controlSize(.large).disabled(locked)
                Text(session.mode == .goals && session.selected?.usesWebGoals == true ?
                     "After starting, bring your browser forward and click an empty area of the page." :
                     session.isActing ? "After starting, bring the intended window forward and keep it in front." :
                     "Start Guide, then switch to that app. Keep its window in front while asking.")
                    .foregroundStyle(.secondary)
            }
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                permission("Screen Recording", detail: "Read the selected app’s front window.", ready: session.screenAllowed) {
                    _ = CGRequestScreenCaptureAccess()
                    session.refreshTargets()
                }
                permission("Accessibility", detail: session.isActing ? "Check controls, focus fields, click and type." :
                           "Check for protected fields before sharing.", ready: session.accessibilityAllowed) {
                    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                    session.refreshTargets()
                }
                if !session.screenAllowed || !session.accessibilityAllowed {
                    Text("Allow access in System Settings › Privacy & Security. Reopen HandsFree if macOS requests it.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Divider()
            HStack(alignment: .top, spacing: 10) {
                if session.mode == .goals {
                    Image(systemName: "scope").foregroundStyle(.orange).frame(height: 20)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Up to five supported actions per goal without approval").font(.headline)
                        Text(session.selected?.usesWebGoals == true ?
                             "Freefall can scroll and follow links within one site and tab. It may request full browser accessibility. Olares sees page images, your goal, controls and steps. Anyone in earshot can give commands." :
                             "Glimmer works in one window. Each step sends your goal, a cropped window image, supported control names and locations, and completed steps to Olares. Audio stays on this Mac. Anyone in earshot can give commands.")
                            .font(.callout).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    }
                } else if session.isActing {
                    Image(systemName: session.automaticSteps ? "list.number" : "hand.raised")
                        .foregroundStyle(.orange).frame(height: 22)
                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Hands-free steps", isOn: $session.automaticSteps)
                            .font(.headline).toggleStyle(.switch).disabled(locked || !session.canAutomate)
                        if session.automaticSteps {
                            Text("Run up to five named steps without approval in this window. Anyone in earshot can give commands. Say “then” between steps. All checks stay on this Mac.")
                        } else if session.selected != nil && !session.canAutomate {
                            Text("Only reviewed actions are available in this app. A visual request shares one window image with Olares.")
                        } else {
                            Text("Approve each click or insertion. Named controls and dictation stay on this Mac. A visual request like “click the blue button” shares one window image with Olares.")
                        }
                    }
                    .font(.callout).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                } else {
                    Image(systemName: "hand.raised").foregroundStyle(.secondary)
                    Text("Each question sends one window image and your request to Olares. A correction also includes the previous request. Audio stays on this Mac. Guide can point and answer, but can’t click or type.")
                        .font(.callout).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(20).background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))
    }

    private func permission(_ title: String, detail: String, ready: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: ready ? "checkmark.circle.fill" : "circle.dashed")
                .font(.title3).foregroundStyle(ready ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                Text(detail).foregroundStyle(.secondary).font(.callout)
            }
            Spacer()
            if ready {
                Text("Allowed").foregroundStyle(.secondary)
            } else {
                Button("Allow…", action: action).disabled(locked)
            }
        }
    }
}
