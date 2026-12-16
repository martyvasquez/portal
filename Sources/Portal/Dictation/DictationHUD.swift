import AppKit
import Combine
import SwiftUI

/// The on-screen sign that dictation is on: a small pill near the bottom of the screen you're
/// working on, with a waveform that follows your voice while listening, a gentle ripple while
/// transcribing, and short messages. It never takes focus or clicks, so typing and pasting
/// carry on in the app you're in.
@MainActor
final class DictationHUD {
    private let panel: NSPanel
    private let controller: DictationController
    private var cancellable: AnyCancellable?
    private static let size = NSSize(width: 460, height: 90)

    init(controller: DictationController) {
        self.controller = controller
        panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: DictationHUDView(controller: controller))
        host.sizingOptions = []
        panel.contentView = host

        cancellable = controller.$phase
            .map { $0 != .idle }
            .removeDuplicates()
            .sink { [weak self] visible in self?.setVisible(visible) }
    }

    private func setVisible(_ visible: Bool) {
        if visible {
            guard !panel.isVisible || panel.alphaValue < 1 else { return }
            place()
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { $0.duration = 0.12; panel.animator().alphaValue = 1 }
        } else {
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.18; panel.animator().alphaValue = 0 }) { [panel] in
                MainActor.assumeIsolated { if panel.alphaValue == 0 { panel.orderOut(nil) } }
            }
        }
    }

    /// Bottom center of the screen the pointer is on.
    private func place() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        panel.setFrameOrigin(NSPoint(x: area.midX - Self.size.width / 2, y: area.minY + 40))
    }
}

struct DictationHUDView: View {
    @ObservedObject var controller: DictationController

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            content
                .padding(.horizontal, 14)
                .frame(height: 36)
                .background(Capsule().fill(Theme.card))
                .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.18), radius: 10, y: 3)
                .animation(Motion.standard, value: controller.phase)
                .animation(Motion.standard, value: controller.locked)
        }
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var content: some View {
        switch controller.phase {
        case .idle, .listening:
            HStack(spacing: 10) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                Waveform(levels: controller.levels, tint: Theme.accent)
                if controller.locked {
                    HStack(spacing: 6) {
                        Image(systemName: "lock.fill").font(.system(size: 10, weight: .semibold))
                        KeyCap(text: "esc")
                    }
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
                }
            }
            .accessibilityLabel(controller.locked ? "Listening hands-free" : "Listening")
        case .transcribing:
            HStack(spacing: 10) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Ripple(count: DictationController.levelCount)
            }
            .accessibilityLabel("Transcribing")
        case .preparing(let fraction):
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle").foregroundStyle(Theme.accent)
                Text("Getting the speech model ready").font(.callout)
                ProgressView(value: fraction).progressViewStyle(.linear).tint(Theme.accent).frame(width: 90)
                Text(fraction, format: .percent.precision(.fractionLength(0)))
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
        case .notice(let message, let failed):
            HStack(spacing: 8) {
                Image(systemName: failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(failed ? Color.orange : Theme.accent)
                Text(message).font(.callout).lineLimit(1).truncationMode(.tail)
            }
            .frame(maxWidth: 400)
        }
    }
}

/// Bars for the last few microphone levels, newest on the right.
private struct Waveform: View {
    let levels: [Float]
    let tint: Color

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(levels.indices, id: \.self) { i in
                Capsule()
                    .fill(tint.opacity(0.45 + 0.55 * Double(i) / Double(max(levels.count - 1, 1))))
                    .frame(width: 3, height: 3 + CGFloat(levels[i]) * 19)
            }
        }
        .frame(height: 22)
        .animation(.easeOut(duration: 0.08), value: levels)
    }
}

/// A quiet travelling wave in the same bars: working on it.
private struct Ripple: View {
    let count: Int

    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 2) {
                ForEach(0..<count, id: \.self) { i in
                    let wave = (sin(t * 7 - Double(i) * 0.45) + 1) / 2
                    Capsule()
                        .fill(Color.secondary.opacity(0.35 + 0.35 * wave))
                        .frame(width: 3, height: 3 + CGFloat(wave) * 7)
                }
            }
            .frame(height: 22)
        }
    }
}
