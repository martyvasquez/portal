import AppKit
import SwiftUI
import Testing
@testable import Portal

/// Renders the dictation indicator in each state to PNGs, for looking at the design.
/// Runs only with PORTAL_HUD_SNAPSHOTS=<folder>.
@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["PORTAL_HUD_SNAPSHOTS"] != nil))
struct DictationHUDSnapshot {
    @Test func render() throws {
        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PORTAL_HUD_SNAPSHOTS"]!)
        let controller = DictationController.shared
        var voice: [Float] = []
        for i in 0..<DictationController.levelCount {
            let x = Double(i)
            let wave: Double = (sin(x * 0.7) + 1) / 2
            let ramp: Double = x / 28
            voice.append(Float(wave * 0.9 * ramp + 0.05))
        }
        let states: [(String, DictationController.Phase, Bool)] = [
            ("listening", .listening, false), ("locked", .listening, true), ("transcribing", .transcribing, false),
            ("preparing", .preparing(0.42), false), ("notice", .notice("Copied — you switched apps", failed: false), false),
            ("failed", .notice("Microphone access is off in System Settings › Privacy & Security.", failed: true), false),
        ]
        for scheme in [ColorScheme.light, .dark] {
            for (name, phase, locked) in states {
                controller.debugShow(phase, levels: voice, locked: locked)
                let view = DictationHUDView(controller: controller)
                    .frame(width: 460, height: 90)
                    .background(scheme == .dark ? Color(white: 0.12) : Color(white: 0.93))
                    .environment(\.colorScheme, scheme)
                let host = NSHostingView(rootView: view)
                host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                host.frame = NSRect(x: 0, y: 0, width: 460, height: 90)
                host.layoutSubtreeIfNeeded()
                let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                rep.size = host.bounds.size
                host.cacheDisplay(in: host.bounds, to: rep)
                let png = try #require(rep.representation(using: .png, properties: [:]))
                try png.write(to: folder.appendingPathComponent("hud-\(name)-\(scheme == .dark ? "dark" : "light").png"))
            }
        }
        controller.debugShow(.idle)
    }
}
