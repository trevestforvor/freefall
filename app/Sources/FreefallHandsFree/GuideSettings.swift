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
                        Text(target.name).tag(Optional(target))
                    }
                }.labelsHidden().frame(maxWidth: .infinity).controlSize(.large).disabled(locked)
                Text(session.isActing ? "Start Actions, then bring the intended window forward. Stay in that window." :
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
                Image(systemName: "hand.raised").foregroundStyle(session.isActing ? Color.orange : Color.secondary)
                if session.isActing {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Approve each click or insertion").font(.headline)
                        Text("Review the target and text before clicking to approve. Named controls and dictation use local checks. A visual request like “click the blue button” shares one window image and a description with Olares.")
                            .font(.callout).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    }
                } else {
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
