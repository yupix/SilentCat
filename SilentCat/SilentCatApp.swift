import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    let engine: Engine

    override init() {
        // 2 つ目のインスタンスは、音声の経路を作る前に終わる
        if let id = Bundle.main.bundleIdentifier, NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
            exit(0)
        }
        engine = Engine()
        super.init()
    }

    func applicationWillTerminate(_ notification: Notification) { engine.shutdown() }
}

@main
struct SilentCatApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra("SilentCat", systemImage: "waveform") { Menu(engine: delegate.engine) }
    }
}

private struct Menu: View {
    @ObservedObject var engine: Engine

    var body: some View {
        Text(text(engine.status))
        Divider()
        Toggle("処理を有効にする", isOn: $engine.enabled)
        Toggle("ノイズ抑制", isOn: $engine.noiseSuppression)
        Divider()
        Button("終了") { NSApp.terminate(nil) }
    }

    private func text(_ status: Engine.Status) -> String {
        switch status {
        case .idle: "待機中（通話アプリで SilentCat Microphone を選んでください）"
        case .running: "動作中"
        case .noDriver: "ドライバーが入っていません"
        case .noMicPermission: "マイクの権限がありません"
        case .noMic: "マイクが見つかりません"
        case .rateMismatch: "マイクのサンプルレートが 48 kHz ではありません"
        case .failed: "音声の経路を作れません"
        }
    }
}
