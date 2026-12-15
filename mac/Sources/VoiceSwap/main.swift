import AppKit
import SwiftUI

// Command-line modes for testing (the app itself ignores these):
//   --dsptest    check the audio processing with test tones, no devices needed
//   --selftest   combine the connected headsets and run silent audio through them for a second
//   --snapshot <file.png>   save a picture of the window, then quit
let arguments = CommandLine.arguments
if arguments.contains("--dsptest") { exit(SelfTest.dsp()) }
if arguments.contains("--selftest") { exit(SelfTest.devices()) }
VoiceSwapApp.main()

struct VoiceSwapApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        Window("Voice Swap", id: "main") {
            ContentView().environmentObject(model)
        }
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button(model.operatorMode ? "Guest Mode" : "Setup…") { model.operatorMode.toggle() }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}

extension AppModel {
    static let shared = AppModel()
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.activate(ignoringOtherApps: true)
        Theme.registerFonts()
        // Z/X and N/M turn the knobs from the keyboard.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let mods = event.modifierFlags.intersection([.command, .control, .option])
            if mods.isEmpty, event.keyCode == 53 { AppModel.shared.operatorMode = false; return nil }   // Esc
            if mods.isEmpty, let c = event.charactersIgnoringModifiers, AppModel.shared.handleKey(c) { return nil }
            return event
        }
        if let i = arguments.firstIndex(of: "--snapshot"), i + 1 < arguments.count {
            let path = arguments[i + 1]
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                if arguments.contains("--guest") { AppModel.shared.operatorMode = false }
                if arguments.contains("--setup") { AppModel.shared.operatorMode = true }
                if let v = arguments.firstIndex(of: "--knobs"), v + 2 < arguments.count {
                    AppModel.shared.setKnob(0, Double(arguments[v + 1]) ?? 0); AppModel.shared.setKnob(1, Double(arguments[v + 2]) ?? 0)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) {
                if let view = NSApp.windows.first(where: { $0.isVisible })?.contentView,
                   let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
                NSApp.terminate(nil)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) { AppModel.shared.stop() }
}
