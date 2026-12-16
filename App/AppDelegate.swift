import UIKit
import Darwin
#if !targetEnvironment(macCatalyst)
import AppIntents

@available(iOS 16.0, *)
struct OpenCarWithinIntent: AppIntent {
    static let title: LocalizedStringResource = "打开 DuylCarPlay"
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        // Shortcuts brings the app forward. Projection follows its own settings.
        .result()
    }
}

@available(iOS 16.0, *)
struct StartLocalCarPlayIntent: AppIntent {
    static let title: LocalizedStringResource = "启动 DuylCarPlay"
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        SceneDelegate.routeProjection(.start)
        return .result()
    }
}

@available(iOS 16.0, *)
struct StopCarPlayIntent: AppIntent {
    static let title: LocalizedStringResource = "停止 DuylCarPlay"
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        SceneDelegate.routeProjection(.stop)
        return .result()
    }
}

@available(iOS 16.0, *)
struct CarWithinShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartLocalCarPlayIntent(), phrases: [
            "\(.applicationName) 启动",
            "启动 \(.applicationName)",
            "\(.applicationName) 启动 CarPlay"
        ], shortTitle: "启动 DuylCarPlay", systemImageName: "play.fill")
        AppShortcut(intent: StopCarPlayIntent(), phrases: [
            "\(.applicationName) 停止",
            "停止 \(.applicationName)",
            "\(.applicationName) 停止 CarPlay"
        ], shortTitle: "停止 DuylCarPlay", systemImageName: "stop.fill")
        AppShortcut(intent: OpenCarWithinIntent(), phrases: [
            "打开 \(.applicationName)"
        ], shortTitle: "打开 DuylCarPlay", systemImageName: "car.fill")
    }
}
#endif


// 1.10.14: signal crash capture. Handler is async-signal-safe
// only: write signal number + backtrace frames to a pre-opened
// fd, then re-raise with default handler. Read on next launch.
private var duylSignalFD: Int32 = -1
private func duylSignalHandler(_ sig: Int32) {
    if duylSignalFD >= 0 {
        var header = Array("signal=\(sig)\n".utf8)
        _ = header.withUnsafeMutableBufferPointer { write(duylSignalFD, $0.baseAddress, $0.count) }
        var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 32)
        let count = backtrace(&frames, 32)
        backtrace_symbols_fd(&frames, count, duylSignalFD)
        fsync(duylSignalFD)
    }
    signal(sig, SIG_DFL)
    raise(sig)
}
enum SignalCapture {
    static var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("crash-signal.txt")
    }
    static func install() {
        duylSignalFD = open(fileURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGTRAP] { signal(sig, duylSignalHandler) }
    }
    static func consumePrevious() -> String? {
        guard let text = try? String(contentsOf: fileURL, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        try? FileManager.default.removeItem(at: fileURL)
        return String(text.prefix(2000))
    }
}

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // 1.9.6: clean-exit marker. The process died mid
        // mic SETUP/TEARDOWN loop twice with no stop reason in
        // the log; this distinguishes crash/kill from a normal
        // stop on the next launch.
        let defaults = UserDefaults.standard
        let wasClean = defaults.object(forKey: "duylCleanExit") as? Bool ?? true
        let clock = DateFormatter(); clock.dateFormat = "HH:mm:ss.SSS"
        LocalDiagnosticLog.append("\(clock.string(from: Date()))  应用启动：上次退出\(wasClean ? "干净" : "非干净（崩溃/被系统杀/强退）")")
        // 1.9.7: report last crash evidence (exception record and/or
        // synchronous microphone step marker), then clear it.
        if let signalInfo = SignalCapture.consumePrevious() {
            LocalDiagnosticLog.append("\(clock.string(from: Date()))  上次信号崩溃：\(signalInfo)")
        }
        SignalCapture.install()
        if let crash = defaults.string(forKey: "duylCrashInfo"), !crash.isEmpty {
            LocalDiagnosticLog.append("\(clock.string(from: Date()))  上次未捕获异常：\(crash)")
            defaults.removeObject(forKey: "duylCrashInfo")
        }
        if !wasClean, let step = defaults.string(forKey: "duylMicStep"), !step.isEmpty {
            LocalDiagnosticLog.append("\(clock.string(from: Date()))  上次退出时麦克风最后步骤：\(step)")
        }
        defaults.removeObject(forKey: "duylMicStep")
        defaults.set(false, forKey: "duylCleanExit")
        // Record uncaught exceptions synchronously; signal crashes
        // still leave the step marker above.
        NSSetUncaughtExceptionHandler { exception in
            let stack = exception.callStackSymbols.prefix(8).joined(separator: " | ")
            let info = "\(exception.name.rawValue)：\(exception.reason ?? "无原因")；栈：\(stack)"
            let store = UserDefaults.standard
            store.set(info, forKey: "duylCrashInfo")
            store.synchronize()
        }
        return true
    }
    func applicationWillTerminate(_ application: UIApplication) {
        UserDefaults.standard.set(true, forKey: "duylCleanExit")
    }
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Receiver", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private weak var receiverController: ReceiverViewController?
    private static var pendingProjection: ReceiverViewController.ProjectionCommand?

    static func routeProjection(_ command: ReceiverViewController.ProjectionCommand) {
        // An intent can execute while Shortcuts is bringing the single main scene forward.
        let receiver = UIApplication.shared.connectedScenes.compactMap {
            ($0.delegate as? SceneDelegate)?.receiverController
        }.first
        if let receiver {
            receiver.handleProjectionCommand(command)
        } else {
            pendingProjection = command
        }
    }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let controller = ReceiverViewController()
        receiverController = controller
        let navigation = UINavigationController(rootViewController: controller)
        let appearance = UINavigationBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.titleTextAttributes = [.foregroundColor: UIColor.label]
        navigation.navigationBar.standardAppearance = appearance
        navigation.navigationBar.scrollEdgeAppearance = appearance
        navigation.navigationBar.tintColor = .systemBlue
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        self.window = window
        if let command = Self.pendingProjection {
            Self.pendingProjection = nil
            controller.handleProjectionCommand(command)
        }
        if let url = connectionOptions.urlContexts.first?.url { controller.handleProjectionURL(url) }
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let url = contexts.first?.url { receiverController?.handleProjectionURL(url) }
    }
}
