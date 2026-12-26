#if os(iOS) && !targetEnvironment(macCatalyst)
import ActivityKit
#endif
import UIKit
import MediaPlayer
import SwiftUI
import Combine
import AVKit
import AVFoundation
import Network
import NetworkExtension
import CoreLocation
import PhotosUI
import ImageIO
import UniformTypeIdentifiers
import Security
import ExternalAccessory

final class ReceiverViewController: UIViewController, CLLocationManagerDelegate {
    private let receiver = NativeReceiver()
    private let bluetooth = BLEBootstrap()
    private let sameDevice = SameDeviceProbe()
    private let transportProbe = DirectAccessoryTransport()
    private let controlBrowser = CarPlayControlBrowser()
    private let receiverBrowser = TDSCarKitReceiverBrowser()
    private let receiverPicker = UIButton(type: .system)
    private var remoteTarget: TDSCarKitReceiverBrowser.Target?
    private let modeControl = UISegmentedControl(items: [CWL("接收其他设备"), CWL("本机 CarPlay"), CWL("投送到 iPad")])
    private let nameField = UITextField()
    private let ipField = UITextField()
    private let ssidField = UITextField()
    private let passwordField = UITextField()
    private var passwordLoadedForSSID: String?
    private let channelField = UITextField()
    private let wifiBandControl = UISegmentedControl(items: ["2.4 GHz", "5 GHz"])
    private let openNetworkSwitch = UISwitch()
    private enum SoundOutput: Int, CaseIterable {
        case carWithin = 0, phone = 1
        var title: String { [CWL("在接收设备上播放"), CWL("由 iPhone 输出")][rawValue] }
        var explanation: String {
            switch self {
            case .carWithin: return CWL("声音由当前接收设备播放，例如 iPad 的扬声器。")
            case .phone: return CWL("用 iPhone 当前的声音输出。想让车机出声，请先配对并选中车机蓝牙。")
            }
        }
    }
    private var selectedSoundOutput: SoundOutput = {
        let defaults = UserDefaults.standard
        let receivesOnPad = UIDevice.current.userInterfaceIdiom == .pad
        let legacy: SoundOutput = receivesOnPad && (defaults.object(forKey: "speakerAudio") as? Bool ?? true)
            ? .carWithin : .phone
        let saved = (defaults.object(forKey: "soundOutput") as? Int).flatMap(SoundOutput.init(rawValue:)) ?? legacy
        if saved == .carWithin && !receivesOnPad {
            defaults.set(SoundOutput.phone.rawValue, forKey: "soundOutput")
            return .phone
        }
        return saved
    }()
    private var receivesAudioFromAnotherDevice: Bool { modeControl.selectedSegmentIndex == 0 }
    /// 1.8.9: wired CarLife audio active when output is CarLife and
    /// route is MyLife 有线 (3) or 自动 (0, wired preferred). Explicit
    /// 车机蓝牙 (1) / iPhone 扬声器 (2) selections are never overridden.
    private var wiredAudioActive: Bool {
        guard outputMode == .carLife || outputMode == .carLifeWired else { return false }
        let route = UserDefaults.standard.object(forKey: "duylAudioRoute") as? Int ?? 0
        return route == 3 || route == 0
    }
    /// 1.9.0: phone microphone switch (default on). Siri/call/voice
    /// input uses the iPhone microphone fed back into the CarPlay
    /// session; the head-unit microphone (CarLife ch5) is not used.
    private var phoneMicrophoneEnabled: Bool {
        UserDefaults.standard.object(forKey: "duylPhoneMicrophone") as? Bool ?? true
    }
    /// Live phone-microphone state shown on the sound settings page.
    private var microphoneStatusText = CWL("未启动（Siri/通话/语音输入时自动采集）")
    private let callTestPrompt = StatusLabel()
    private let callTestDetail = StatusLabel()
    private var callTestStep: UUID?
    private var callTestWaitingForSubmit = false
    private var callTestReport = ""
    private var callTestObservation = ""
    private var appBuildLabel: String {
        let info = Bundle.main.infoDictionary
        return "DuylCarPlay \(info?["CFBundleShortVersionString"] as? String ?? "-") (\(info?["CFBundleVersion"] as? String ?? "-"))"
    }
    private var callTestManualResults: [CallProbeCheck: Int] = [:]
    private var soundOutput: SoundOutput {
        // CarLife output: wired audio claims the CarPlay audio
        // resource (audioEnabled) so PCM reaches the app and is
        // forwarded to the head unit. 1.9.0: the phone microphone
        // also needs the resource declared (audioInputFormats),
        // otherwise the iPhone never requests the voice uplink;
        // with the switch on the resource is claimed on every
        // route and downlink still follows the chosen route
        // (wired forward, or local playback to Bluetooth/speaker).
        // Switch off + Bluetooth/speaker route keeps the old
        // behaviour: audio stays on the phone, routed by iOS.
        if outputMode == .carLife || outputMode == .carLifeWired {
            return (wiredAudioActive || phoneMicrophoneEnabled) ? .carWithin : .phone
        }
        if selectedSoundOutput == .carWithin && !receivesAudioFromAnotherDevice { return .phone }
        return selectedSoundOutput
    }
    private let portStatus = StatusLabel()
    private let pictureInPictureButton = UIButton(type: .system)
    private let driveControl = ChoiceMenu(items: [CWL("左舵"), CWL("右舵")])
    private let networkSummary = UILabel()
    /// Wi-Fi 预设一致性状态（主页常显；不一致只警告不阻断）。
    private let wifiCheckLabel = UILabel()
    /// 1.9.9: home microphone source/combo status line.
    private let micStatusLabel = UILabel()
    private var micTester: MicAutoTester?
    private var micTestRecommended: MicCombo?
    private let wifiCheckSettingsLabel = UILabel()
    /// 主页 Wi-Fi 预设行（对照 OpenXPlay 主页 pill：SSID + 频段 + 一致绿勾）。
    private let wifiPresetRow = UIButton(type: .system)
    private let wifiPresetSSIDLabel = UILabel()
    private let wifiPresetBandLabel = UILabel()
    private let wifiPresetCheckIcon = UIImageView(image: UIImage(systemName: "checkmark.circle.fill"))
    private var wifiPresetMatches = false
    private var awaitingWiFiCheckPermission = false
    private var wifiCheckInFlight = false
    private let locationManager = CLLocationManager()
    private var awaitingNetworkPermission = false
    private var activeWiFiForm: UUID?
    private var fetchingNetwork = false
    private var canDetectWiFiName: Bool { (Bundle.main.object(forInfoDictionaryKey: "TDSWiFiNameDetection") as? String) == "YES" }
    /// The settings sheet while it is shown.
    private weak var settingsNavigation: UINavigationController?
    private let transportProbeButton = UIButton(type: .system)
    private let orientationControl = ChoiceMenu(items: [CWL("横屏"), CWL("竖屏")])
    private let wifiPathMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var networkStartupTask: Task<Void, Never>?
    private var waitingForNetwork = false
    private var networkRestartCount = 0
    private var localStartupID: UUID?
    private let aspectRatioControl = ChoiceMenu(items: [CWL("预设比例")] + ReceiverConfiguration.aspectRatios.map(\.title))
    private let resolutionControl = ChoiceMenu(items: ReceiverConfiguration.resolutions.map { "\($0.label)（\($0.width)×\($0.height)）" })
    /// 有线帧率滑杆：30–60 FPS，步进 1，值存 displayMaxFPS。
    /// 全宽行（SettingsRow.view）：.control 的 accessoryView + sizeToFit 会把滑杆栈压成零宽不显示。
    private let frameRateSlider = UISlider()
    private let frameRateTitleLabel = UILabel()
    private let frameRateValueLabel = UILabel()
    private lazy var frameRateControl: UIStackView = {
        let icon = UIImageView(image: SettingsIcon.image("gauge.with.dots.needle.67percent", .systemGreen))
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        frameRateTitleLabel.text = CWL("有线帧率")
        frameRateTitleLabel.setContentHuggingPriority(.required, for: .horizontal)
        frameRateTitleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        frameRateSlider.minimumValue = 30
        frameRateSlider.maximumValue = 60
        frameRateSlider.value = 60
        frameRateSlider.minimumTrackTintColor = .systemGreen
        frameRateSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        frameRateSlider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        frameRateValueLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        frameRateValueLabel.textColor = .secondaryLabel
        frameRateValueLabel.textAlignment = .right
        frameRateValueLabel.widthAnchor.constraint(equalToConstant: 62).isActive = true
        frameRateValueLabel.setContentHuggingPriority(.required, for: .horizontal)
        frameRateValueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let stack = UIStackView(arrangedSubviews: [icon, frameRateTitleLabel, frameRateSlider, frameRateValueLabel])
        stack.axis = .horizontal; stack.spacing = 12; stack.alignment = .center
        stack.heightAnchor.constraint(greaterThanOrEqualToConstant: 29).isActive = true
        return stack
    }()
    /// 帧率全宽行；标题随输出模式切换。
    fileprivate func frameRateSettingsRow() -> SettingsRow {
        let row = SettingsRow.view(frameRateControl)
        frameRateTitleLabel.text = (outputMode == .carLife || outputMode == .carLifeWired) ? CWL("有线帧率") : CWL("帧率")
        return row
    }
    private var selectedFrameRate: Int { max(30, min(60, Int(frameRateSlider.value.rounded()))) }
    private let codecControl = ChoiceMenu(items: [CWL("自动"), "H.264", "H.265"])
    /// 0 = follow the head unit's screen, 1 = the fixed resolution.
    private let sizeModeControl = ChoiceMenu(items: [CWL("跟随车机"), CWL("固定尺寸")])
    private let iconSizeControl = ChoiceMenu(items: ReceiverConfiguration.iconSizes.map { "\($0.title)（\($0.widthMM) mm）" })
    private let autoRestartSwitch = UISwitch()
    private let carButtonSwitch = UISwitch()
    private static let customVehicleIconKey = "customVehicleButtonPNG"
    private var customVehicleIcon: Data? { UserDefaults.standard.data(forKey: Self.customVehicleIconKey) }
    private var importingVehicleIcon = false
    /// 0 = off, 1 = when leaving the app, 2 = as soon as CarPlay shows.
    private let pictureInPictureTiming = ChoiceMenu(items: [CWL("关闭"), CWL("离开 App 时"), CWL("出画面后立即")])
    private var didRequestImmediatePiP = false
    /// What the running session was started with; compared against what the head unit reports.
    private var liveDisplay: DisplayPlan?
    /// Screen reported by a browser in this run; it wins over the saved default.
    /// Automatic restarts for lighter settings in this connection; at most two.
    /// 0 = normal, 1 = 30 FPS, 2 = also at most 720p. Raised by CWL("自动重启") when a browser keeps hitching.
    private var pendingRestartReason: String?
    private let appearanceControl = ChoiceMenu(items: ReceiverConfiguration.Appearance.allCases.map(\.title))
    // 1.10.18 六项：自动连接 / 音量记忆 / 触摸校正（设置简洁，默认即用）
    private let autoConnectSwitch = UISwitch()
    private var autoConnectTask: DispatchWorkItem?
    private var autoConnectStableSince: TimeInterval?
    private var autoConnectManualSuppressed = false
    private let volumeSlider = UISlider()
    private let volumeValueLabel = UILabel()
    private let touchOffsetXSlider = UISlider()
    private let touchOffsetYSlider = UISlider()
    private let touchScaleSlider = UISlider()
    private let touchOffsetXLabel = UILabel()
    private let touchOffsetYLabel = UILabel()
    private let touchScaleLabel = UILabel()
    /// CarPlay keys under the inline video.
    private let controlBar = UIStackView()
    private let carLifeCard = UIStackView()
    private let carLifeCardStatus = UILabel()
    private let bluetoothSetupSwitch = UISwitch()
    private var needsNetworkDetails: Bool { modeControl.selectedSegmentIndex != 0 || bluetoothSetupSwitch.isOn }
    private let startButton = UIButton(type: .system)
    // 个性化：壁纸 + 界面风格 + 状态栏样式（1.4.0）
    private let wallpaperImageView = UIImageView()
    private let wallpaperDimView = UIView()
    private var heroCard: UIStackView?
    private var heroIconView: UIImageView?
    private var statusIconView: UIImageView?
    private var statusRowView: UIStackView?
    private var pickingWallpaper = false
    private let styleControl = ChoiceMenu(items: ["青绿夜行", "深蓝巡航", "曜橙竞速", "绯红激情", "紫电霓虹"])
    private let statusBarStyleControl = ChoiceMenu(items: ["深色背景（浅字）", "浅色背景（深字）", "跟随壁纸"])
    private let wallpaperDimSlider = UISlider()
    private let wallpaperDimLabel = UILabel()
    private static let styleKey = "duylStylePreset"
    private static let statusBarStyleKey = "duylStatusBarStyle"
    private static let wallpaperDimKey = "duylWallpaperDim"
    private var stylePreset: Int { min(4, max(0, UserDefaults.standard.integer(forKey: Self.styleKey))) }
    private var accentColor: UIColor {
        [UIColor(red: 0.25, green: 0.95, blue: 0.75, alpha: 1),
         UIColor(red: 0.30, green: 0.65, blue: 1.00, alpha: 1),
         UIColor(red: 1.00, green: 0.62, blue: 0.15, alpha: 1),
         UIColor(red: 1.00, green: 0.35, blue: 0.40, alpha: 1),
         UIColor(red: 0.72, green: 0.45, blue: 1.00, alpha: 1)][stylePreset]
    }
    private var styleBackground: UIColor {
        [UIColor(red: 0.04, green: 0.06, blue: 0.08, alpha: 1),
         UIColor(red: 0.03, green: 0.05, blue: 0.12, alpha: 1),
         UIColor(red: 0.10, green: 0.06, blue: 0.03, alpha: 1),
         UIColor(red: 0.11, green: 0.04, blue: 0.05, alpha: 1),
         UIColor(red: 0.08, green: 0.04, blue: 0.13, alpha: 1)][stylePreset]
    }
    private var wallpaperURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("duyl-wallpaper.jpg")
    }
    private var hasWallpaper: Bool { FileManager.default.fileExists(atPath: wallpaperURL.path) }
    private let heading = UILabel()
    private let explanation = UILabel()
    private let statusLabel = UILabel()
    // 1.8.5 主页实时链路状态：Wi-Fi / USB 分开显示，任一断开清
    // 「连接成功」。carLifeConnected 只在首帧已发且会话存活时为真。
    private let wifiLinkLabel = UILabel()
    private let usbLinkLabel = UILabel()
    private var carLifeConnected = false
    /// 1.8.6: 状态横幅警示色（断开=橙色，连接成功/正常=主题绿）。
    private var statusWarning = false
    private var usbLinkConnected = false
    private var usbAccessoryName: String?
    private var lastWiFiCheckResult: WiFiPresetCheck.Result?
    // 1.8.3 自动会话层：stored 3=自动。连不上自动切下一层
    // （OpenXPlay→百度→Crelay，上次成功层优先），全程 App 内停启；
    // 独立标志 allowAutoLayerRestart 做 App 内停启，手动选具体层
    // 时绝不自动切换。失败判定：已收到车机 98305 后 12 秒未收到
    // 98313 且未发出首帧，或 98305 重复达 4 次仍未推进；未收到
    // 98305（没插线/车机未开 CarLife）不判失败、不切换。
    private var autoLayerActive = false
    private var autoLayerOrder: [Int] = []
    private var autoLayerAttemptIndex = 0
    private var autoLayerCurrent: Int?
    private var autoLayerSaw98305 = false
    private var autoLayerRepeat98305 = 0
    private var autoLayerSaw98313 = false
    private var autoLayerSucceeded = false
    private var autoLayerDeadline: DispatchWorkItem?
    private var autoLayerSwitchRestartPending = false
    private var autoLayerRestartScheduled = false

    private func sessionLayerName(_ layer: Int) -> String {
        layer == 1 ? "OpenXPlay" : layer == 2 ? "Crelay" : CWL("百度CarLife")
    }
    /// UI 顺序 自动/百度/OpenXPlay/Crelay ↔ 存储值 3/0/1/2。
    private func sessionLayerUIIndex(forStored stored: Int) -> Int {
        stored == 3 ? 0 : min(2, max(0, stored)) + 1
    }
    private func storedSessionLayer(forUIIndex index: Int) -> Int {
        index == 0 ? 3 : min(2, max(0, index - 1))
    }
    /// Underlying factors for one concrete layer (0/1/2); does not touch
    /// the stored duylSessionLayer selection (auto stays 3 while trying).
    private func applyConcreteSessionLayerFactors(_ layer: Int) {
        let d = UserDefaults.standard
        let ox = layer == 1, crelay = layer == 2
        // 当前实际试的层（自动模式存储值保持 3，靠此键区分）；
        // 内帧 type 写法由它决定：百度层走百度批序，其余层走
        // type 表+旧批序（见 CarLifeSession.sendBatch）。
        d.set(layer, forKey: "duylSessionLayerCurrent")
        d.set(ox, forKey: "duylLayerOXOrder")
        d.set(ox, forKey: "duylLayerOXIdent")
        d.set(ox, forKey: "duylLayerOXMainLoop")
        d.set(ox, forKey: "duylLayerOXTrigger")
        d.set(crelay, forKey: "duylLayerSplitWrite")
        d.set(crelay, forKey: "duylLayerWaitStream")
        d.set(crelay, forKey: "duylLayerRunLoopCommon")
    }
    private func autoLayerStatusText() -> String {
        CWL("自动会话层：正在试 {1}（{2}/3）",
            [sessionLayerName(autoLayerCurrent ?? 0), String(autoLayerAttemptIndex + 1)])
    }
    private func cancelAutoLayerState() {
        autoLayerDeadline?.cancel(); autoLayerDeadline = nil
        autoLayerActive = false
        autoLayerSwitchRestartPending = false
        autoLayerRestartScheduled = false
    }
    /// Called at every receiver start. Fresh start builds the try order
    /// (last-good layer first, then OpenXPlay→百度→Crelay without
    /// repeats); an auto-switch restart keeps order/index. Manual layer
    /// Manual concrete layer: auto layer stays out entirely.
    private func beginAutoLayerAttemptIfNeeded() {
        let d = UserDefaults.standard
        guard modeControl.selectedSegmentIndex == 1, outputMode == .carLifeWired,
              d.integer(forKey: "duylSessionLayer") == 3 else {
            autoLayerActive = false
            autoLayerSwitchRestartPending = false
            return
        }
        if autoLayerSwitchRestartPending, !autoLayerOrder.isEmpty {
            autoLayerSwitchRestartPending = false
        } else {
            var order = [1, 0, 2]  // 1.10.15: OpenXPlay 优先（百度层握手失败实测）
            if let lastGood = d.object(forKey: "duylSessionLayerLastGood") as? Int,
               (0...2).contains(lastGood) {
                order = [lastGood] + order.filter { $0 != lastGood }
            }
            autoLayerOrder = order
            autoLayerAttemptIndex = 0
            log(CWL("自动会话层：本轮顺序 {1}",
                    [order.map { sessionLayerName($0) }.joined(separator: " → ")]))
        }
        autoLayerActive = true
        autoLayerCurrent = autoLayerOrder[autoLayerAttemptIndex]
        autoLayerSaw98305 = false; autoLayerRepeat98305 = 0
        autoLayerSaw98313 = false; autoLayerSucceeded = false
        autoLayerDeadline?.cancel(); autoLayerDeadline = nil
        applyConcreteSessionLayerFactors(autoLayerCurrent ?? 0)
        statusLabel.text = autoLayerStatusText()
        updateCarLifeStatus(autoLayerStatusText())
        log(autoLayerStatusText())
    }
    /// 98305/98313 signals from CarLifeSession (main thread). No 98305
    /// yet = cable/head unit not ready: keep waiting, never switch.
    private func handleCarLifeHandshakeEvent(_ messageID: Int) {
        guard autoLayerActive, running, !autoLayerSucceeded else { return }
        if messageID == 98313 {
            autoLayerSaw98313 = true
            autoLayerDeadline?.cancel(); autoLayerDeadline = nil
            log(CWL("自动会话层：{1} 已收到 98313 推流请求，握手推进，不再判失败",
                    [sessionLayerName(autoLayerCurrent ?? 0)]))
            return
        }
        guard messageID == 98305, !autoLayerSaw98313 else { return }
        if !autoLayerSaw98305 {
            autoLayerSaw98305 = true
            statusLabel.text = autoLayerStatusText()
            updateCarLifeStatus(autoLayerStatusText())
            log(CWL("自动会话层：{1} 已收到车机 98305，12 秒内未推流判失败",
                    [sessionLayerName(autoLayerCurrent ?? 0)]))
            let attempt = autoLayerAttemptIndex
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.autoLayerActive, self.running,
                      self.autoLayerAttemptIndex == attempt,
                      self.autoLayerSaw98305, !self.autoLayerSaw98313,
                      !self.autoLayerSucceeded else { return }
                self.failAutoLayerAttempt(reason: CWL("收到 98305 后 12 秒未收到 98313 且未发出首帧"))
            }
            autoLayerDeadline = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: work)
        } else {
            autoLayerRepeat98305 += 1
            log(CWL("自动会话层：{1} 车机重复发 98305 第 {2} 次",
                    [sessionLayerName(autoLayerCurrent ?? 0), String(autoLayerRepeat98305)]))
            if autoLayerRepeat98305 >= 4 {
                failAutoLayerAttempt(reason: CWL("收到 98305 后车机重复发 98305 达 4 次仍未推进"))
            }
        }
    }
    private func failAutoLayerAttempt(reason: String) {
        guard autoLayerActive, !autoLayerSucceeded, !autoLayerRestartScheduled else { return }
        autoLayerDeadline?.cancel(); autoLayerDeadline = nil
        let failed = autoLayerCurrent ?? 0
        log(CWL("自动会话层：{1} 判定失败（{2}）", [sessionLayerName(failed), reason]))
        guard autoLayerAttemptIndex + 1 < autoLayerOrder.count else {
            autoLayerActive = false
            statusLabel.text = CWL("三会话层均未连通")
            updateCarLifeStatus(CWL("三会话层均未连通，可手动重新启动再试一轮"))
            log(CWL("自动会话层：三层均未连通，停在 {1}，不循环；手动重新启动可再试一轮",
                    [sessionLayerName(failed)]))
            return
        }
        autoLayerAttemptIndex += 1
        let next = autoLayerOrder[autoLayerAttemptIndex]
        autoLayerCurrent = next
        applyConcreteSessionLayerFactors(next)
        log(CWL("自动会话层：切换到 {1}（{2}/3），App 内自动停启",
                [sessionLayerName(next), String(autoLayerAttemptIndex + 1)]))
        autoLayerSwitchRestartPending = true
        autoLayerRestartScheduled = true
        stop(reason: "自动会话层切换到" + sessionLayerName(next), allowAutoLayerRestart: true)
        statusLabel.text = autoLayerStatusText()
        updateCarLifeStatus(autoLayerStatusText())
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            self.autoLayerRestartScheduled = false
            guard !self.running, self.autoLayerSwitchRestartPending else { return }
            self.log(CWL("自动会话层：自动重新启动，试 {1}", [self.sessionLayerName(next)]))
            self.startReceiverAfterWiFiCheck()
        }
    }
    /// First frame sent to the head unit (existing 连接成功 trigger):
    /// remember the winning layer so auto mode tries it first next time.
    private func noteCarLifeFirstFrameForSessionLayer() {
        let d = UserDefaults.standard
        guard outputMode == .carLifeWired else { return }
        let stored = d.integer(forKey: "duylSessionLayer")
        let layer = stored == 3 ? autoLayerCurrent
                                 : ((0...2).contains(stored) ? stored : nil)
        guard let layer else { return }
        autoLayerSucceeded = true
        autoLayerDeadline?.cancel(); autoLayerDeadline = nil
        d.set(layer, forKey: "duylSessionLayerLastGood")
        log(CWL("会话层成功：{1} 首帧已发往车机，已记为上次成功层", [sessionLayerName(layer)]))
        // 1.10.3: prewarm phone capture so first voice is instant.
        NativeMicrophone.prewarmCapture(log: { [weak self] line in self?.log(line) })
        if autoLayerActive {
            autoLayerActive = false
            log(CWL("自动会话层：{1} 连通成功，停止自动切换", [sessionLayerName(layer)]))
        }
    }
    private let startupHint = UILabel()
    private var startupHintTask: DispatchWorkItem?
    private var startupHintGeneration = UUID()
    private let connectionHelp = UILabel()
    private let logView = UITextView()
    private let debugModeSwitch = UISwitch()
    private let videoSurface = H264Surface()
    private let inlineVideoContainer = UIView()
    private var inlineVideoConstraints: [NSLayoutConstraint] = []
    private lazy var pictureInPicture = CarPlayPictureInPicture(surface: videoSurface)
    private let keepAlive = BackgroundKeepAlive()
    private let keepAliveSwitch = UISwitch()
    private let headUnitOutput = ChoiceMenu(items: HeadUnitOutput.menuOrder.map(\.title), wrapsTitle: true)
    private enum HeadUnitOutput: Int {
        // 1.8.0: only CarLife outputs remain. Raw values keep the
        // persisted headUnitOutputV2 numbering (local reuses the old
        // browser slot 0; unknown legacy values fall back to wired).
        case local = 0, carLife = 1, carLifeWired = 203
        static let menuOrder: [Self] = [.carLifeWired, .carLife, .local]
        var menuIndex: Int { Self.menuOrder.firstIndex(of: self)! }
        var title: String {
            switch self {
            case .local: return CWL("本机预览")
            case .carLife: return CWL("CarLife 无线（实验）")
            case .carLifeWired: return CWL("CarLife 有线（USB）")
            }
        }
    }
    private var outputMode: HeadUnitOutput {
        let index = headUnitOutput.selectedSegmentIndex
        return HeadUnitOutput.menuOrder.indices.contains(index) ? HeadUnitOutput.menuOrder[index] : .carLifeWired
    }
    private let audioRoutePicker: AVRoutePickerView = {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.widthAnchor.constraint(equalToConstant: 44).isActive = true
        picker.heightAnchor.constraint(equalToConstant: 36).isActive = true
        return picker
    }()
    /// DuylCarPlay MyLife 式声音出口：0 自动 / 1 车机蓝牙 / 2 iPhone 扬声器 / 3 MyLife（有线）
    private let audioRouteControl = ChoiceMenu(items: [CWL("自动"), CWL("车机蓝牙"), CWL("iPhone 扬声器"), CWL("MyLife（有线）")])
    private let audioRouteMusicControl = ChoiceMenu(items: [CWL("跟随总出口"), CWL("车机蓝牙"), CWL("iPhone 扬声器")])
    private let audioRouteNavControl = ChoiceMenu(items: [CWL("跟随总出口"), CWL("车机蓝牙"), CWL("iPhone 扬声器")])
    private let audioRouteSiriControl = ChoiceMenu(items: [CWL("跟随总出口"), CWL("车机蓝牙"), CWL("iPhone 扬声器")])
    private let audioRouteCallControl = ChoiceMenu(items: [CWL("跟随总出口"), CWL("车机蓝牙"), CWL("iPhone 扬声器")])
    private var audioRouteDescription: String {
        AVAudioSession.sharedInstance().currentRoute.outputs.map { "\($0.portName)（\($0.portType.rawValue)）" }.joined(separator: "、")
    }
    /// 车机协议：0 自动 / 1 MyLife 4.x（认证）/ 2 MyLife 3.x（不认证），参考 OpenXPlay 设置
    private let carLifeProtocolControl = ChoiceMenu(items: [CWL("自动"), CWL("MyLife 4.x"), CWL("MyLife 3.x（不认证）")])
    private let carLifeCustomVersionField = UITextField()
    /// 会话层存储值：3 自动（默认，连不了自动切下一层）/ 0 百度CarLife /
    /// 1 OpenXPlay / 2 Crelay；UI 顺序把「自动」放第一。
    private let sessionLayerControl = ChoiceMenu(items: [CWL("自动"), CWL("百度CarLife"), CWL("OpenXPlay"), CWL("Crelay")])
    private let carLifeAddressField = UITextField()
    private let carLifeStatus = StatusLabel()
    private func updateCarLifeStatus(_ message: String) {
        carLifeStatus.text = message
        carLifeCardStatus.text = message
    }
    struct DisplayPlan: Equatable {
        var width: Int; var height: Int; var fps: Int; var codec: VideoCodec; var iconWidthMM: Int
    }
    /// Local frames were dropped in the background; the display needs a new keyframe on return.
    private var skippedLocalVideo = false
    /// The session survives backgrounding through PiP or the silent keep-alive audio.
    private var canRunInBackground: Bool { keepAlive.isRunning || pictureInPicture.canKeepSessionInBackground }
    private let fullscreenButton = UIButton(type: .system)
    private let videoActions = UIStackView()
    private let passwordStatus = StatusLabel()
    private var videoHeight: NSLayoutConstraint!
    private var fullscreenContainer: UIView?
    private var fullscreenConstraints: [NSLayoutConstraint] = []
    private var sessionHasVehicleButton = false
    private weak var fullscreenExitButton: UIButton?
    private var fullscreenFadeTimer: Timer?
    override var prefersStatusBarHidden: Bool { fullscreenContainer != nil }
    override var preferredStatusBarStyle: UIStatusBarStyle {
        switch UserDefaults.standard.integer(forKey: Self.statusBarStyleKey) {
        case 1: return .darkContent
        case 2:
            // 跟随壁纸：按壁纸平均亮度决定深浅字，无壁纸时浅字。
            guard let image = wallpaperImageView.image,
                  let avg = Self.averageColor(of: image) else { return .lightContent }
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            avg.getRed(&r, green: &g, blue: &b, alpha: &a)
            return (0.299 * r + 0.587 * g + 0.114 * b) > 0.6 ? .darkContent : .lightContent
        default: return .lightContent
        }
    }
    private static func averageColor(of image: UIImage) -> UIColor? {
        guard let cg = image.cgImage else { return nil }
        var pixel: [UInt8] = [0, 0, 0, 0]
        guard let ctx = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8,
                                  bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return UIColor(red: CGFloat(pixel[0]) / 255, green: CGFloat(pixel[1]) / 255,
                       blue: CGFloat(pixel[2]) / 255, alpha: 1)
    }
    override var prefersHomeIndicatorAutoHidden: Bool { fullscreenContainer != nil }
    private var displayedVideo = false
    private var projectionRecoveryTask: UIBackgroundTaskIdentifier = .invalid
    private var projectionRecoveryID: UUID? {
        didSet {
            if projectionRecoveryID == nil { endProjectionRecoveryTask() }
        }
    }
    private var lastAutoRestartAt: Date?
    private var identity: AccessoryIdentity?
    private var running = false
    private static let projectURL = URL(string: "https://github.com/xmz28/CarWithin")!
    private static let releasesURL = projectURL.appendingPathComponent("releases")
    private var lines: [String] = []
    private let logClock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()
    private var launchedTransportTest = false
    enum ProjectionCommand { case start, stop }
    private var pendingProjectionCommand: ProjectionCommand?
    #if os(iOS) && !targetEnvironment(macCatalyst)
    private var projectionActivity: (any Sendable)?
    private var projectionActivityTask: Task<Void, Never>?
    private var projectionLastPhase: String?
    #endif
    private var projectionPhase: String?
    private let projectionActivityEnabledKey = "projectionActivityEnabled"
    private let projectionActivityDefaultEnabled = false


    func handleProjectionURL(_ url: URL) {
        guard ["duylcarplay", "carwithin"].contains(url.scheme?.lowercased() ?? ""),
              url.path.isEmpty, url.query == nil, url.fragment == nil,
              url.user == nil, url.password == nil, url.port == nil else { return }
        switch url.host?.lowercased() {
        case "start": handleProjectionCommand(.start)
        case "stop": handleProjectionCommand(.stop)
        default: break
        }
    }

    func handleProjectionCommand(_ command: ProjectionCommand) {
        pendingProjectionCommand = command
        runPendingProjectionCommand()
    }

    private func runPendingProjectionCommand() {
        guard isViewLoaded, view.window != nil,
              view.window?.windowScene?.activationState == .foregroundActive,
              let command = pendingProjectionCommand else { return }
        pendingProjectionCommand = nil
        switch command {
        case .start:
            guard !running, !waitingForNetwork else { return }
            if presentedViewController != nil { dismiss(animated: false) }
            modeControl.selectedSegmentIndex = 1
            modeChanged()
            toggleReceiver()
            if !running, !waitingForNetwork { endProjectionActivity() }
        case .stop:
            pendingRestartReason = nil
            stop(reason: "URL/快捷指令停止命令")
        }
    }

    private func updateProjectionActivity(_ phase: String, force: Bool = false) {
        projectionPhase = phase
        refreshProjectionActivity(force: force)
    }

    private func refreshProjectionActivity(force: Bool = false) {
        guard UserDefaults.standard.object(forKey: projectionActivityEnabledKey) as? Bool ?? projectionActivityDefaultEnabled else { return }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        guard #available(iOS 16.2, *) else { return }
        guard let phase = projectionPhase,
              let newPhase = ProjectionActivity.Phase(rawValue: phase) else {
            if projectionLastPhase != nil { endProjectionActivity(clearPhase: false) }
            return
        }
        if !force, projectionLastPhase == phase { return }
        let state = ProjectionActivity.ContentState(phase: newPhase)
        let content = ActivityContent(state: state, staleDate: nil)
        if let activity = projectionActivity as? Activity<ProjectionActivity> {
            projectionLastPhase = phase
            projectionActivityTask?.cancel()
            projectionActivityTask = Task {
                guard !Task.isCancelled else { return }
                await activity.update(content)
            }
        } else if UIApplication.shared.applicationState == .active, ActivityAuthorizationInfo().areActivitiesEnabled {
            let attributes = ProjectionActivity(output: headUnitOutput.selectedTitle, startedAt: .now)
            do {
                projectionActivity = try Activity.request(attributes: attributes, content: content)
                projectionLastPhase = phase
            } catch {
                log("DuylCarPlay Live Activity: " + error.localizedDescription)
                projectionLastPhase = phase
            }
        }
        #endif
    }

    private func endProjectionActivity(clearPhase: Bool = true) {
        if clearPhase { projectionPhase = nil }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        projectionLastPhase = nil
        projectionActivityTask?.cancel()
        projectionActivityTask = nil
        if #available(iOS 16.2, *), let activity = projectionActivity as? Activity<ProjectionActivity> {
            projectionActivity = nil
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
        #endif
        if clearPhase { refreshProjectionActivity() }
    }

    /// 1.10.2: first-launch permission requests (user request):
    /// microphone, then location (Wi-Fi SSID read), then local
    /// network (Bonjour browse trigger). Once only, persisted
    /// marker set before asking so a kill mid-flow never
    /// re-prompts every launch; denied users re-enable via
    /// 设置→关于→打开系统设置.
    private func requestFirstLaunchPermissionsIfNeeded() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "duylFirstLaunchPermissionsV1102") else { return }
        d.set(true, forKey: "duylFirstLaunchPermissionsV1102")
        log(CWL("首次启动：依次请求麦克风、定位、本地网络权限（仅首次）"))
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else { return }
                self.log(granted ? CWL("首次启动：麦克风权限已授权") : CWL("首次启动：麦克风权限被拒绝，可在系统设置开启"))
                if self.locationManager.authorizationStatus == .notDetermined {
                    self.locationManager.requestWhenInUseAuthorization()
                }
                // Local-network prompt has no direct API: a brief
                // Bonjour browse triggers it (NSLocalNetworkUsage
                // Description + NSBonjourServices already declared).
                let browser = NWBrowser(for: .bonjour(type: "_airplay._tcp", domain: nil), using: .tcp)
                browser.start(queue: .main)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { browser.cancel() }
                self.log(CWL("首次启动：已触发定位与本地网络权限请求"))
            }
        }
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        requestFirstLaunchPermissionsIfNeeded()
        if !running { modeChanged() }
        checkWiFiPresetConsistency(requestPermission: false, logResult: false)
        runPendingProjectionCommand()
        #if DEBUG
        if !launchedTransportTest, ProcessInfo.processInfo.arguments.contains("--test-same-device-transport") {
            launchedTransportTest = true
            revealSettings()
            testSameDeviceTransport()
        } else if !launchedTransportTest, ProcessInfo.processInfo.arguments.contains("--test-local-transport") {
            launchedTransportTest = true
            modeControl.selectedSegmentIndex = 1; modeChanged(); toggleReceiver()
        } else if !launchedTransportTest, let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--open-settings") {
            launchedTransportTest = true
            revealSettings()
            let arguments = ProcessInfo.processInfo.arguments
            let pages: [String: () -> UIViewController] = [
                "display": displayPage, "wifi": wifiPage, "presets": presetsPage,
                "vehicle": vehiclePage, "sound": soundPage, "output": headUnitPage,
                "log": logPage, "debug": debugModePage, "lab": diagnosticsPage, "about": aboutPage,
                "usage": usagePage]
            if arguments.indices.contains(index + 1), let make = pages[arguments[index + 1]] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.settingsNavigation?.pushViewController(make(), animated: false)
                }
            }
        }
        #endif
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // 1.8.0 默认可连接：调试关、Wi-Fi 预设默认（WiFiPresetStore
        // 种子 DuylCar-DVR）；1.8.3 会话层默认自动。一次性迁移清掉
        // 旧版残留诊断值，避免旧实验值影响默认连接；之后用户在
        // 设置里改的值不再被覆盖。
        UserDefaults.standard.register(defaults: ["debugModeEnabled": false,
                                                  "duylSessionLayer": 3, "duylCarMicScheme": 1,
                                                  "duylCallTiming": 0,
                                                  "duylVoiceScheme": 0, "duylCallScheme": 0,
                                                  // OpenXPlay build 464 call path:
                                                  // resident VR module table + call state frames.
                                                  "duylCallPlan": 2])
        // 1.10.18 OpenXPlay defaults (user: set his as
        // default; build464 voice/video call proven): car
        // mic voice, call A dual-frame deferred open.
        // One-time migration, manual choices persist after.
        if !UserDefaults.standard.bool(forKey: "duylV11018OpenXPlayDefaults") {
            let d = UserDefaults.standard
            d.set(true, forKey: "duylV11018OpenXPlayDefaults")
            d.set(0, forKey: "duylVoiceScheme")
            d.set(0, forKey: "duylMicSource")
            d.set(1, forKey: "duylCarMicScheme")
            d.set(0, forKey: "duylCallScheme")
            d.set(1, forKey: "duylCallTiming")
            d.set(true, forKey: "duylMicAutoTest")
        }
        // 1.10.25: 1.10.24 immediate-open default never took
        // effect (stored duylCallTiming=1 from 1.10.18
        // migration; 2026-12-21 log still deferred). One-time
        // migrate to immediate (0) for outgoing ringback/mic.
        if !UserDefaults.standard.bool(forKey: "duylV11025CallTiming") {
            let d = UserDefaults.standard
            d.set(true, forKey: "duylV11025CallTiming")
            d.set(0, forKey: "duylCallTiming")
        }
        // Existing installs did not have a stored call-plan value because the
        // setting was introduced after the original defaults. Preserve an
        // explicit user choice, but make an untouched install use OpenXPlay.
        if UserDefaults.standard.object(forKey: "duylCallPlan") == nil {
            UserDefaults.standard.set(2, forKey: "duylCallPlan")
        }
        // 1.11.12 用户定调：通话走蓝牙，CarPlay 电话弹窗不盖上来、
        // 通话音频 mute，挂断接回 CarPlay 音道。一次性关电话通知，
        // 之后用户在设置里改的值不再被覆盖。
        if !UserDefaults.standard.bool(forKey: "duylV11112BluetoothCall") {
            let d = UserDefaults.standard
            d.set(true, forKey: "duylV11112BluetoothCall")
            d.set(false, forKey: "duylPhoneNotifications")
        }
        if !UserDefaults.standard.bool(forKey: "duylV180DefaultsReset") {
            let d = UserDefaults.standard
            d.set(true, forKey: "duylV180DefaultsReset")
            let layer = min(2, max(0, d.integer(forKey: "duylSessionLayer")))
            d.set(layer, forKey: "duylSessionLayer")
            LocalDiagnosticLog.isDebugModeEnabled = false
        }
        // 1.8.3 自动会话层：一次性默认切到自动（3），之后用户手动
        // 选择持久保存，不再覆盖。底层因素先按上次成功层（无则百度）摆好。
        if !UserDefaults.standard.bool(forKey: "duylV183AutoLayerDefault") {
            let d = UserDefaults.standard
            d.set(true, forKey: "duylV183AutoLayerDefault")
            d.set(3, forKey: "duylSessionLayer")
            let lastGood = d.object(forKey: "duylSessionLayerLastGood") as? Int
            let first = lastGood.flatMap { (0...2).contains($0) ? $0 : nil } ?? 0
            applyConcreteSessionLayerFactors(first)
        }
        // 1.8.3 删除自动矩阵与 type 模式：一次性清掉全部旧诊断键
        // （含矩阵续跑/有效值/已应用标记与 type 模式键），再按当前
        // 会话层选择重摆底层因素，残留值不再影响连接。
        if !UserDefaults.standard.bool(forKey: "duylV183MatrixTypeRemoved") {
            let d = UserDefaults.standard
            d.set(true, forKey: "duylV183MatrixTypeRemoved")
            for key in d.dictionaryRepresentation().keys where key.hasPrefix("duylDiag") {
                d.removeObject(forKey: key)
            }
            let stored = d.integer(forKey: "duylSessionLayer")
            if stored == 3 {
                let lastGood = d.object(forKey: "duylSessionLayerLastGood") as? Int
                applyConcreteSessionLayerFactors(
                    lastGood.flatMap { (0...2).contains($0) ? $0 : nil } ?? 0)
            } else {
                applyConcreteSessionLayerFactors(min(2, max(0, stored)))
            }
        }
        // 1.9.5 仪表盘功能整套去除（用户令，画面回归优先）：
        // 一次性清掉仪表盘显示四开关旧键。
        if !UserDefaults.standard.bool(forKey: "duylV195DashboardRemoved") {
            let d = UserDefaults.standard
            d.set(true, forKey: "duylV195DashboardRemoved")
            for key in d.dictionaryRepresentation().keys where key.hasPrefix("duylDash") {
                d.removeObject(forKey: key)
            }
        }
        // 1.10.15 实测默认：百度会话层握手失败、OpenXPlay 层连通，
        // B 谷歌 VR窗口车机麦命中（峰值3048）。一次性切到自动会话层
        // （OpenXPlay 优先）+ B 方案，之后用户手动选择持久保存。
        if !UserDefaults.standard.bool(forKey: "duylV11015Defaults") {
            let d = UserDefaults.standard
            d.set(true, forKey: "duylV11015Defaults")
            d.set(3, forKey: "duylSessionLayer")
            d.set(1, forKey: "duylSessionLayerLastGood")
            d.set(1, forKey: "duylCarMicScheme")
            applyConcreteSessionLayerFactors(1)
        }
        // 1.10.16: mic auto default (car B -> two phone mics),
        // one-time; manual source choice persists after.
        if !UserDefaults.standard.bool(forKey: "duylV11016MicAuto") {
            let d = UserDefaults.standard
            d.set(true, forKey: "duylV11016MicAuto")
            d.set(0, forKey: "duylMicSource")
            d.set(1, forKey: "duylCarMicScheme")
            d.set(true, forKey: "duylMicAutoTest")
        }
        title = "DuylCarPlay"
        navigationItem.largeTitleDisplayMode = .never
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = styleBackground
        wallpaperImageView.contentMode = .scaleAspectFill
        wallpaperImageView.clipsToBounds = true
        wallpaperImageView.translatesAutoresizingMaskIntoConstraints = false
        wallpaperDimView.backgroundColor = .black
        wallpaperDimView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(wallpaperImageView)
        view.addSubview(wallpaperDimView)
        NSLayoutConstraint.activate([
            wallpaperImageView.topAnchor.constraint(equalTo: view.topAnchor),
            wallpaperImageView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            wallpaperImageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wallpaperImageView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            wallpaperDimView.topAnchor.constraint(equalTo: view.topAnchor),
            wallpaperDimView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            wallpaperDimView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wallpaperDimView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        loadWallpaper()
        navigationItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "gearshape.fill"), style: .plain, target: self, action: #selector(toggleSettings))
        navigationItem.rightBarButtonItem?.accessibilityLabel = CWL("设置")
        locationManager.delegate = self
        heading.font = .systemFont(ofSize: 34, weight: .heavy)
        heading.textColor = .white
        heading.numberOfLines = 0

        explanation.font = .preferredFont(forTextStyle: .body); explanation.textColor = .secondaryLabel; explanation.numberOfLines = 0
        [heading, explanation, statusLabel, connectionHelp, networkSummary, wifiCheckLabel, wifiCheckSettingsLabel, micStatusLabel].forEach { $0.adjustsFontForContentSizeCategory = true; $0.lineBreakMode = .byWordWrapping }
        wifiCheckLabel.font = .preferredFont(forTextStyle: .subheadline); wifiCheckLabel.numberOfLines = 0
        wifiCheckLabel.textColor = .secondaryLabel
        micStatusLabel.font = .preferredFont(forTextStyle: .subheadline); micStatusLabel.numberOfLines = 0
        micStatusLabel.textColor = .secondaryLabel
        micStatusLabel.text = CWL("麦克风：{1}", [microphoneStatusText])
        wifiCheckSettingsLabel.font = .preferredFont(forTextStyle: .subheadline); wifiCheckSettingsLabel.numberOfLines = 0
        wifiCheckSettingsLabel.textColor = .secondaryLabel
        statusLabel.font = .systemFont(ofSize: 26, weight: .bold); statusLabel.numberOfLines = 0
        statusLabel.textColor = UIColor(red: 0.25, green: 0.95, blue: 0.75, alpha: 1)
        let savedName = UserDefaults.standard.string(forKey: "receiverName")
        // Earlier default names follow the rename; a name the user typed is kept.
        let legacyDefaults: Set<String> = ["TDS Car Kit", "CarPlays", "CarWithin"]
        nameField.text = savedName.map { legacyDefaults.contains($0) ? "DuylCarPlay" : $0 } ?? "DuylCarPlay"
        ipField.text = ReceiverConfiguration.localIPv4Addresses().first
        let selectedPreset = WiFiPresetStore.selected()
        ssidField.text = selectedPreset?.ssid ?? UserDefaults.standard.string(forKey: "wifiSSID")
        ssidField.addTarget(self, action: #selector(networkNameChanged), for: .editingChanged)
        ssidField.addTarget(self, action: #selector(loadWiFiPassword), for: .editingDidEnd)
        UserDefaults.standard.removeObject(forKey: "hotspotModeEnabled")
        channelField.text = String(Int(selectedPreset?.channel ?? UInt8(UserDefaults.standard.object(forKey: "wifiChannel") as? Int ?? Int(WiFiPresetStore.defaultChannel))))
        wifiBandControl.selectedSegmentIndex = WiFiPresetStore.bandIndex(forChannel: UInt8(channelField.text ?? "") ?? WiFiPresetStore.defaultChannel)
        wifiBandControl.addTarget(self, action: #selector(wifiBandChanged), for: .valueChanged)
        channelField.addTarget(self, action: #selector(wifiChannelEdited), for: .editingChanged)
        openNetworkSwitch.isOn = selectedPreset?.isOpen ?? false
        channelField.keyboardType = .numberPad
        channelField.placeholder = CWL("默认 6（2.4 GHz），一般无需修改")
        bluetoothSetupSwitch.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        modeControl.selectedSegmentIndex = UIDevice.current.userInterfaceIdiom == .phone ? 1 : 0
        modeControl.isHidden = UIDevice.current.userInterfaceIdiom == .phone
        modeControl.setEnabled(UIDevice.current.userInterfaceIdiom == .phone, forSegmentAt: 1)
        modeControl.setEnabled(UIDevice.current.userInterfaceIdiom == .phone, forSegmentAt: 2)
        modeControl.addTarget(self, action: #selector(modeChanged), for: .valueChanged)
        connectionHelp.font = .preferredFont(forTextStyle: .body)
        connectionHelp.textColor = .secondaryLabel; connectionHelp.numberOfLines = 0
        receiverPicker.configuration = .bordered(); receiverPicker.showsMenuAsPrimaryAction = true
        let heroIcon = UIImageView(image: UIImage(systemName: "car.side.fill"))
        heroIconView = heroIcon
        heroIcon.tintColor = UIColor(red: 0.25, green: 0.95, blue: 0.75, alpha: 1)
        heroIcon.contentMode = .scaleAspectFit
        heroIcon.widthAnchor.constraint(equalToConstant: 48).isActive = true
        heroIcon.heightAnchor.constraint(equalToConstant: 48).isActive = true
        let titleStack = UIStackView(arrangedSubviews: [heroIcon, heading])
        titleStack.axis = .horizontal; titleStack.alignment = .center; titleStack.spacing = 14
        let statusIcon = UIImageView(image: UIImage(systemName: "circle.fill"))
        statusIconView = statusIcon
        statusIcon.tintColor = UIColor(red: 0.25, green: 0.95, blue: 0.75, alpha: 1)
        statusIcon.contentMode = .scaleAspectFit
        statusIcon.widthAnchor.constraint(equalToConstant: 9).isActive = true
        statusIcon.heightAnchor.constraint(equalToConstant: 9).isActive = true
        let statusRow = UIStackView(arrangedSubviews: [statusIcon, statusLabel])
        statusRow.axis = .horizontal; statusRow.alignment = .center; statusRow.spacing = 8
        statusRow.isLayoutMarginsRelativeArrangement = true
        statusRow.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)
        statusRow.backgroundColor = UIColor(red: 0.25, green: 0.95, blue: 0.75, alpha: 0.12)
        statusRow.layer.cornerRadius = 12; statusRow.layer.cornerCurve = .continuous
        startupHint.font = .preferredFont(forTextStyle: .footnote)
        startupHint.textColor = .secondaryLabel
        startupHint.numberOfLines = 0
        startupHint.adjustsFontForContentSizeCategory = true
        startupHint.isHidden = true
        // 主页预设行：Wi-Fi 图标（一致时绿勾角标）+ SSID + 频段 + chevron，点按进预设页。
        let wifiIcon = UIImageView(image: UIImage(systemName: "wifi"))
        wifiIcon.tintColor = .white; wifiIcon.contentMode = .scaleAspectFit
        wifiIcon.widthAnchor.constraint(equalToConstant: 26).isActive = true
        wifiPresetCheckIcon.tintColor = .systemGreen; wifiPresetCheckIcon.contentMode = .scaleAspectFit
        wifiPresetCheckIcon.widthAnchor.constraint(equalToConstant: 14).isActive = true
        wifiPresetCheckIcon.heightAnchor.constraint(equalToConstant: 14).isActive = true
        wifiPresetCheckIcon.isHidden = true
        let wifiIconStack = UIStackView(arrangedSubviews: [wifiIcon, wifiPresetCheckIcon])
        wifiIconStack.axis = .horizontal; wifiIconStack.alignment = .bottom; wifiIconStack.spacing = -8
        wifiPresetSSIDLabel.font = .systemFont(ofSize: 17, weight: .semibold); wifiPresetSSIDLabel.textColor = .white
        wifiPresetBandLabel.font = .preferredFont(forTextStyle: .footnote); wifiPresetBandLabel.textColor = .secondaryLabel
        let wifiTextStack = UIStackView(arrangedSubviews: [wifiPresetSSIDLabel, wifiPresetBandLabel])
        wifiTextStack.axis = .vertical; wifiTextStack.spacing = 1
        let wifiChevron = UIImageView(image: UIImage(systemName: "chevron.right"))
        wifiChevron.tintColor = .secondaryLabel; wifiChevron.contentMode = .scaleAspectFit
        wifiChevron.widthAnchor.constraint(equalToConstant: 12).isActive = true
        let wifiRowStack = UIStackView(arrangedSubviews: [wifiIconStack, wifiTextStack, UIView(), wifiChevron])
        wifiRowStack.axis = .horizontal; wifiRowStack.alignment = .center; wifiRowStack.spacing = 10
        wifiRowStack.isUserInteractionEnabled = false
        wifiRowStack.translatesAutoresizingMaskIntoConstraints = false
        wifiPresetRow.addSubview(wifiRowStack)
        NSLayoutConstraint.activate([
            wifiRowStack.topAnchor.constraint(equalTo: wifiPresetRow.topAnchor, constant: 10),
            wifiRowStack.bottomAnchor.constraint(equalTo: wifiPresetRow.bottomAnchor, constant: -10),
            wifiRowStack.leadingAnchor.constraint(equalTo: wifiPresetRow.leadingAnchor, constant: 16),
            wifiRowStack.trailingAnchor.constraint(equalTo: wifiPresetRow.trailingAnchor, constant: -16)
        ])
        wifiPresetRow.backgroundColor = UIColor.white.withAlphaComponent(0.08)
        wifiPresetRow.layer.cornerRadius = 22; wifiPresetRow.layer.cornerCurve = .continuous
        wifiPresetRow.addAction(UIAction { [weak self] _ in self?.revealSettings(wifi: true) }, for: .touchUpInside)
        for label in [wifiLinkLabel, usbLinkLabel] {
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.numberOfLines = 0; label.adjustsFontForContentSizeCategory = true
            label.lineBreakMode = .byWordWrapping
        }
        wifiLinkLabel.text = CWL("Wi-Fi：检测中…")
        usbLinkLabel.text = CWL("USB：未连接")
        let linkStack = UIStackView(arrangedSubviews: [wifiLinkLabel, usbLinkLabel])
        linkStack.axis = .vertical; linkStack.spacing = 4
        linkStack.isLayoutMarginsRelativeArrangement = true
        linkStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12)
        linkStack.backgroundColor = UIColor.white.withAlphaComponent(0.06)
        linkStack.layer.cornerRadius = 12; linkStack.layer.cornerCurve = .continuous
        let heroStack = UIStackView(arrangedSubviews: [titleStack, explanation, statusRow, linkStack, startupHint, connectionHelp, receiverPicker, wifiPresetRow, networkSummary, wifiCheckLabel, micStatusLabel])
        heroStack.axis = .vertical; heroStack.spacing = 18
        heroStack.isLayoutMarginsRelativeArrangement = true
        heroStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 22, leading: 20, bottom: 22, trailing: 20)
        heroStack.backgroundColor = UIColor(red: 0.08, green: 0.11, blue: 0.14, alpha: 1)
        heroStack.layer.cornerRadius = 24; heroStack.layer.cornerCurve = .continuous
        heroCard = heroStack
        statusRowView = statusRow
        let stack = UIStackView(arrangedSubviews: [heroStack])
        configureSettingsControls()
        if #available(iOS 17.0, *) {
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in self.applyAppearance() }
        }
        applyAppearance()
        refreshOutputSummary()

        startButton.configuration = .filled(); startButton.setTitle(CWL("启动本机 CarPlay"), for: .normal)
        startButton.addTarget(self, action: #selector(toggleReceiverButton), for: .touchUpInside)
        startButton.configuration?.cornerStyle = .large
        startButton.configuration?.image = UIImage(systemName: "play.fill")
        startButton.configuration?.imagePadding = 8
        startButton.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 24, leading: 28, bottom: 24, trailing: 28)
        startButton.configuration?.baseBackgroundColor = UIColor(red: 0.1, green: 0.85, blue: 0.6, alpha: 1)
        startButton.configuration?.baseForegroundColor = UIColor(red: 0.02, green: 0.08, blue: 0.06, alpha: 1)
        startButton.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var attributes = attributes
            attributes.font = .systemFont(ofSize: 24, weight: .heavy)
            return attributes
        }
        heroStack.addArrangedSubview(startButton)
        applyPersonalization()

        configureConnectionCard(carLifeCard, title: CWL("CarLife 连接"), symbol: "car.rear.fill", color: .systemGreen,
            instructions: CWL("手机连 Wi-Fi，数据线插车机 USB 口，打开车机上的 CarLife，再点上方启动。"),
            status: carLifeCardStatus)
        let carLifeSettings = UIButton(type: .system)
        carLifeSettings.configuration = .tinted()
        carLifeSettings.configuration?.title = CWL("连接设置")
        carLifeSettings.addAction(UIAction { [weak self] _ in self?.revealSettings(output: true) }, for: .touchUpInside)
        carLifeCard.addArrangedSubview(carLifeSettings)
        stack.addArrangedSubview(carLifeCard)
        inlineVideoContainer.isHidden = true
        inlineVideoContainer.clipsToBounds = true
        inlineVideoContainer.layer.cornerRadius = 20
        inlineVideoContainer.layer.cornerCurve = .continuous
        videoSurface.translatesAutoresizingMaskIntoConstraints = false
        restoreInlineVideoSurface()
        videoHeight = inlineVideoContainer.heightAnchor.constraint(equalTo: inlineVideoContainer.widthAnchor,
                                                                    multiplier: displayAspectHeight)
        videoHeight.priority = .defaultLow
        videoHeight.isActive = true
        stack.addArrangedSubview(inlineVideoContainer)
        videoActions.addArrangedSubview(fullscreenButton)
        videoActions.addArrangedSubview(pictureInPictureButton)
        videoActions.axis = .horizontal; videoActions.distribution = .fillEqually; videoActions.spacing = 10
        fullscreenButton.configuration = .borderedProminent()
        fullscreenButton.setTitle(CWL("全屏显示"), for: .normal)
        fullscreenButton.setImage(UIImage(systemName: "arrow.up.left.and.arrow.down.right"), for: .normal)
        fullscreenButton.addTarget(self, action: #selector(showFullscreen), for: .touchUpInside)
        pictureInPictureButton.configuration = .bordered()
        pictureInPictureButton.setTitle(CWL("画中画"), for: .normal)
        pictureInPictureButton.setImage(UIImage(systemName: "pip.enter"), for: .normal)
        pictureInPictureButton.addTarget(self, action: #selector(startPictureInPicture), for: .touchUpInside)
        videoActions.isHidden = true
        fullscreenButton.isHidden = false; pictureInPictureButton.isHidden = false
        videoActions.tag = 8801
        stack.addArrangedSubview(videoActions)
        Self.barControls.forEach { controlBar.addArrangedSubview(makeControlButton($0)) }
        controlBar.axis = .horizontal; controlBar.distribution = .fillEqually; controlBar.spacing = 8
        controlBar.isHidden = true
        stack.addArrangedSubview(controlBar)
        let logToggle = UIButton(type: .system)
        var logToggleConfig = UIButton.Configuration.tinted()
        logToggleConfig.title = CWL("运行日志")
        logToggleConfig.image = UIImage(systemName: "chevron.down")
        logToggleConfig.imagePlacement = .trailing
        logToggleConfig.imagePadding = 6
        logToggleConfig.baseForegroundColor = UIColor(red: 0.25, green: 0.95, blue: 0.75, alpha: 1)
        logToggle.configuration = logToggleConfig
        logToggle.contentHorizontalAlignment = .leading
        let mainLogView = UITextView()
        mainLogView.isEditable = false
        mainLogView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        mainLogView.backgroundColor = UIColor(red: 0.08, green: 0.11, blue: 0.14, alpha: 1)
        mainLogView.textColor = UIColor(white: 0.85, alpha: 1)
        mainLogView.layer.cornerRadius = 12
        mainLogView.heightAnchor.constraint(equalToConstant: 200).isActive = true
        mainLogView.isHidden = true
        logToggle.addAction(UIAction { [weak self] _ in
            mainLogView.isHidden.toggle()
            if !mainLogView.isHidden, let self {
                mainLogView.text = self.lines.joined(separator: "\n")
                if !mainLogView.text.isEmpty {
                    mainLogView.scrollRangeToVisible(NSRange(location: mainLogView.text.utf16.count - 1, length: 1))
                }
            }
            logToggle.configuration?.image = UIImage(systemName: mainLogView.isHidden ? "chevron.down" : "chevron.up")
        }, for: .touchUpInside)
        stack.addArrangedSubview(logToggle)
        stack.addArrangedSubview(mainLogView)
        logView.isEditable = false; logView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        logView.backgroundColor = .secondarySystemBackground; logView.layer.cornerRadius = 12
        logView.heightAnchor.constraint(equalToConstant: 220).isActive = true
        transportProbeButton.addTarget(self, action: #selector(testSameDeviceTransport), for: .touchUpInside)
        stack.axis = .vertical; stack.spacing = 16; stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = UIScrollView(); scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.keyboardDismissMode = .interactive
        scroll.panGestureRecognizer.require(toFail: videoSurface.touchOwnershipGestureRecognizer)
        view.addSubview(scroll); scroll.addSubview(stack)
        let preferredWidth = stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -48)
        preferredWidth.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor), scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            stack.centerXAnchor.constraint(equalTo: scroll.frameLayoutGuide.centerXAnchor),
            preferredWidth, stack.widthAnchor.constraint(lessThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor, constant: -48),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 720)
        ])
        receiver.onLog = { [weak self] in self?.log($0) }; bluetooth.onLog = { [weak self] in self?.log($0) }
        receiver.onControlVerified = { [weak self] in self?.sameDevice.didVerifyControl() }
        receiver.onVideo = { [weak self] data, codec in
            guard let self, self.running else { return }
            // Nothing local is visible in the background without PiP: save the decoding work.
            if UIApplication.shared.applicationState == .background && !self.pictureInPicture.canKeepSessionInBackground {
                self.skippedLocalVideo = true; return
            }
            do {
                try self.videoSurface.enqueue(accessUnit: data, codec: codec)
                if !self.displayedVideo {
                    self.inlineVideoContainer.isHidden = false
                    self.displayedVideo = true; self.statusLabel.text = CWL("正在显示 CarPlay")
                    self.clearStartupHint()
                    self.networkStartupTask?.cancel()
                    self.networkStartupTask = nil
                    self.videoActions.isHidden = false; self.controlBar.isHidden = false
                    self.log(CWL("视频已送入本机显示层"))
                    if UIDevice.current.userInterfaceIdiom == .pad { self.showFullscreen() }
                    self.updatePictureInPicturePolicy()
                }
                self.pictureInPicture.sourceMayBeReady()
            } catch {
                self.statusLabel.text = CWL("视频显示异常")
                self.log(CWL("视频显示失败：{1}", [String(describing: error.localizedDescription)]))
            }
        }
        videoSurface.onLog = { [weak self] in self?.log($0) }
        videoSurface.onKeyframeNeeded = { [weak self] reason in
            guard let self else { return }
            // In the background without PiP nothing is drawn locally.
            guard UIApplication.shared.applicationState != .background || self.pictureInPicture.canKeepSessionInBackground else { return }
            self.receiver.requestKeyFrame(reason: reason)
        }
        videoSurface.onTouches = { [weak self] points in
            self?.receiver.touches(source: "local", points)
            self?.refreshFullscreenExitButton()
        }
        receiver.onCarLifeState = { [weak self] message in
            guard let self, self.running, self.outputMode == .carLife || self.outputMode == .carLifeWired else { return }
            self.updateCarLifeStatus(message)
        }
        receiver.onCarUIRequested = { [weak self] in
            guard let self else { return }
            self.log(CWL("在 CarPlay 中点按了 CarWithin 车辆按钮"))
        }
        // 1.8.3 自动会话层判定信号：98305 到达/重复、98313 推流请求。
        receiver.onCarLifeHandshakeEvent = { [weak self] messageID in
            guard let self else { return }
            self.handleCarLifeHandshakeEvent(messageID)
        }
        // 1.8.0 连接成功提示：首帧已发往车机（车机请求画面后）时触发一次。
        receiver.onCarLifeConnected = { [weak self] in
            guard let self, self.running else { return }
            self.noteCarLifeFirstFrameForSessionLayer()
            self.showConnectedBanner()
        }
        // 1.8.5: USB 会话开/关实时更新主页 USB 行并清连接成功。
        receiver.onCarLifeUSBState = { [weak self] connected, name in
            guard let self else { return }
            self.noteUSBState(connected: connected, name: name)
        }
        // 1.9.0: phone-microphone state for the sound settings page.
        receiver.onMicrophoneState = { [weak self] capturing, detail in
            DispatchQueue.main.async {
                guard let self else { return }
                self.microphoneStatusText = capturing
                    ? CWL("采集中（{1}）", [detail]) : CWL("未采集（{1}）", [detail])
                self.micStatusLabel.text = CWL("麦克风：{1}", [self.microphoneStatusText])
                (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
            }
        }
        pictureInPicture.onLog = { [weak self] in self?.log($0) }
        pictureInPicture.onFailure = { [weak self] in
            guard let self, self.running else { return }
            if UIApplication.shared.applicationState == .background {
                if !self.keepAlive.isRunning { self.stop(reason: "画中画失败且后台无保持") }
            } else {
                self.statusLabel.text = CWL("画中画未开启，可点「画中画」重试")
            }
        }
        pictureInPicture.onStopped = { [weak self] in
            guard let self, self.running else { return }
            if UIApplication.shared.applicationState == .background {
                if !self.keepAlive.isRunning { self.stop(reason: "画中画关闭且后台无保持") }
            } else {
                self.resumeLocalVideo()
            }
        }
        keepAlive.onLog = { [weak self] in self?.log($0) }
        pictureInPicture.onRestore = { [weak self] in
            self?.hideFullscreen()
        }
        receiver.onFailure = { [weak self] in self?.stop(reason: "接收器失败回调 onFailure") }
        bluetooth.onFailure = { [weak self] message in
            self?.stop(reason: "蓝牙失败回调 onFailure")
            self?.statusLabel.text = message
        }
        bluetooth.onAdvertising = { [weak self] in
            guard let self, self.running else { return }
            self.statusLabel.text = CWL("蓝牙广播已开启，正在等待 iPhone")
        }
        controlBrowser.onLog = { [weak self] in self?.log($0) }
        receiverBrowser.onLog = { [weak self] in self?.log($0) }
        receiverBrowser.onTargets = { [weak self] targets in
            guard let self, !self.running, self.modeControl.selectedSegmentIndex == 2 else { return }
            if let selected = self.remoteTarget, !targets.contains(selected) { self.remoteTarget = nil }
            self.receiverPicker.isEnabled = !targets.isEmpty
            self.receiverPicker.setTitle(self.remoteTarget.map { "\($0.name) · \($0.address)" }
                ?? (targets.isEmpty ? CWL("正在搜索 iPad 接收端…") : CWL("选择 iPad 接收端")), for: .normal)
            self.receiverPicker.menu = UIMenu(children: targets.map { target in
                UIAction(title: target.name, subtitle: "\(target.address):\(target.port)") { [weak self] _ in
                    self?.remoteTarget = target
                    self?.receiverPicker.setTitle("\(target.name) · \(target.address)", for: .normal)
                }
            })
        }
        sameDevice.onStage = { [weak self] message in
            guard let self, self.running, !self.displayedVideo else { return }
            if self.modeControl.selectedSegmentIndex == 2 {
                self.statusLabel.text = CWL("正在连接 iPad…")
            } else {
                self.statusLabel.text = self.autoLayerActive ? self.autoLayerStatusText()
                                                              : CWL("正在连接 CarPlay…")
                self.scheduleStartupHint()
            }
        }
        sameDevice.onLog = { [weak self] in self?.log($0) }
        sameDevice.onFinished = { [weak self] message in
            if let self, self.projectionRecoveryID != nil {
                self.autoRestartCarPlay(reason: "本机投屏恢复失败：" + message)
                return
            }
            self?.stop(reason: "本机配件会话结束 onFinished")
            self?.statusLabel.text = message
        }
        wifiPathMonitor.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async {
                self?.refreshNetworkAddresses()
                // 1.8.5: 网络变化刷新 Wi-Fi 行（不弹定位授权）。
                self?.checkWiFiPresetConsistency(requestPermission: false, logResult: false)
            }
        }
        wifiPathMonitor.start(queue: DispatchQueue(label: "CarWithin.wifiPath"))
        loadIdentity()
        loadWiFiPassword()
        modeChanged()
        #if targetEnvironment(macCatalyst)
        log(CWL("正在 Mac Catalyst 上运行原生 UIKit 接收端"))
        #elseif targetEnvironment(simulator)
        log(CWL("模拟器无法验证蓝牙和 CoreAccessories 真机能力"))
        #else
        log(CWL("正在 iPhone/iPad 真机上运行"))
        #endif
        NotificationCenter.default.addObserver(self, selector: #selector(willResignActive), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(foregrounded), name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(backgrounded), name: UIApplication.didEnterBackgroundNotification, object: nil)
        // 1.8.5: USB 行常驻监听配件插拔（运行/未运行都更新）。
        EAAccessoryManager.shared().registerForLocalNotifications()
        NotificationCenter.default.addObserver(self, selector: #selector(usbAccessoryChanged(_:)),
                                               name: .EAAccessoryDidConnect, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(usbAccessoryChanged(_:)),
                                               name: .EAAccessoryDidDisconnect, object: nil)
        refreshUSBPhysicalState()
        refreshLinkStatusLabels()
    }
    /// 自动连接（默认开）：1.10.19 GPT质检阻断修复（谷歌方案）防抖加严——
    /// 配件稳定满2秒+前台才启动；2秒内断开取消重计；后台稳定则挂起，
    /// 回前台再判；手动停止抑制自动启动，物理拔线才解除。Wi-Fi拦截不变。
    private func scheduleAutoConnect() {
        guard UserDefaults.standard.object(forKey: "duylAutoConnect") as? Bool ?? true else { return }
        if autoConnectStableSince == nil {
            autoConnectStableSince = ProcessInfo.processInfo.systemUptime
        }
        autoConnectTask?.cancel()
        let task = DispatchWorkItem { [weak self] in self?.evaluateAutoConnect() }
        autoConnectTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: task)
    }
    private func evaluateAutoConnect() {
        guard UserDefaults.standard.object(forKey: "duylAutoConnect") as? Bool ?? true,
              !running, !waitingForNetwork, !autoConnectManualSuppressed,
              outputMode == .carLifeWired,
              let since = autoConnectStableSince,
              ProcessInfo.processInfo.systemUptime - since >= 2.0,
              EAAccessoryManager.shared().connectedAccessories.contains(where: {
                  $0.protocolStrings.contains(WiredCarLifeOutput.protocolName)
              }) else { return }
        guard UIApplication.shared.applicationState == .active else {
            log(CWL("自动连接：车机已稳定2秒但应用在后台，回前台再启动"))
            return
        }
        log(CWL("自动连接：车机 USB 稳定2秒且在前台，自动启动 CarPlay"))
        toggleReceiver()
    }
    @objc private func autoConnectChanged() {
        UserDefaults.standard.set(autoConnectSwitch.isOn, forKey: "duylAutoConnect")
        if !autoConnectSwitch.isOn { autoConnectTask?.cancel(); autoConnectTask = nil }
        log(autoConnectSwitch.isOn ? CWL("自动连接已开启：插线自动启动") : CWL("自动连接已关闭：插线后手动启动"))
    }
    @objc private func volumeChanged() {
        let value = min(1, max(0, volumeSlider.value))
        UserDefaults.standard.set(Double(value), forKey: "duylWiredVolume")
        CarPlayAudio.wiredVolume = value
        volumeValueLabel.text = "\(Int((value * 100).rounded()))%"
    }
    @objc private func touchCalibrationChanged() {
        let d = UserDefaults.standard
        d.set(Double(touchOffsetXSlider.value), forKey: "duylTouchOffsetX")
        d.set(Double(touchOffsetYSlider.value), forKey: "duylTouchOffsetY")
        d.set(Double(touchScaleSlider.value), forKey: "duylTouchScale")
        refreshTouchCalibrationLabels()
    }
    private func refreshTouchCalibrationLabels() {
        touchOffsetXLabel.text = String(format: "%+.0f%%", touchOffsetXSlider.value * 100)
        touchOffsetYLabel.text = String(format: "%+.0f%%", touchOffsetYSlider.value * 100)
        touchScaleLabel.text = String(format: "%.0f%%", touchScaleSlider.value * 100)
    }
    private func sliderRow(icon: String, color: UIColor, title: String,
                           slider: UISlider, value: UILabel) -> SettingsRow {
        let image = UIImageView(image: SettingsIcon.image(icon, color))
        image.setContentHuggingPriority(.required, for: .horizontal)
        let label = UILabel(); label.text = title
        label.setContentHuggingPriority(.required, for: .horizontal)
        slider.minimumTrackTintColor = color
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        slider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        value.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        value.textColor = .secondaryLabel; value.textAlignment = .right
        value.widthAnchor.constraint(equalToConstant: 52).isActive = true
        value.setContentHuggingPriority(.required, for: .horizontal)
        let stack = UIStackView(arrangedSubviews: [image, label, slider, value])
        stack.axis = .horizontal; stack.spacing = 12; stack.alignment = .center
        stack.heightAnchor.constraint(greaterThanOrEqualToConstant: 29).isActive = true
        return .view(stack)
    }
    private func touchCalibrationPage() -> SettingsPageController {
        page(CWL("触摸校正")) { [unowned self] in
            [
                SettingsSection(footer: CWL("车机触摸点偏了才调：左右/上下偏移 ±5%，缩放 95%–105%。默认 0 / 0 / 100% 即不校正，立即生效。"), [
                    self.sliderRow(icon: "arrow.left.and.right", color: .systemBlue, title: CWL("左右偏移"),
                                   slider: self.touchOffsetXSlider, value: self.touchOffsetXLabel),
                    self.sliderRow(icon: "arrow.up.and.down", color: .systemBlue, title: CWL("上下偏移"),
                                   slider: self.touchOffsetYSlider, value: self.touchOffsetYLabel),
                    self.sliderRow(icon: "arrow.up.left.and.arrow.down.right", color: .systemBlue, title: CWL("触摸缩放"),
                                   slider: self.touchScaleSlider, value: self.touchScaleLabel),
                    .action(CWL("恢复默认"), icon: ("arrow.counterclockwise", .systemGray)) { [unowned self] in
                        self.touchOffsetXSlider.value = 0; self.touchOffsetYSlider.value = 0
                        self.touchScaleSlider.value = 1; self.touchCalibrationChanged()
                        self.log(CWL("触摸校正已恢复默认"))
                    }
                ])
            ]
        }
    }
    @objc private func usbAccessoryChanged(_ note: Notification) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard note.name == .EAAccessoryDidDisconnect else {
                if !self.running { self.refreshUSBPhysicalState() }
                self.scheduleAutoConnect()
                return
            }
            self.autoConnectTask?.cancel(); self.autoConnectTask = nil
            self.autoConnectStableSince = nil
            // 1.8.6 物理断开判别：以 connectedAccessories 里是否还有
            // CarLife 配件为准。流关闭（看门狗重开/创建重试/会话层
            // 切换间隙）配件仍在，不进这里、绝不误停。
            let stillConnected = EAAccessoryManager.shared().connectedAccessories.contains {
                $0.protocolStrings.contains(WiredCarLifeOutput.protocolName)
            }
            if stillConnected {
                if !self.running { self.refreshUSBPhysicalState() }
                return
            }
            self.autoConnectManualSuppressed = false
            self.noteUSBState(connected: false, name: nil)
            guard self.running, self.modeControl.selectedSegmentIndex == 1,
                  self.outputMode == .carLifeWired else {
                if !self.running { self.refreshUSBPhysicalState() }
                return
            }
            // 物理拔线：自动完整停止（与手动点停止等价），按钮变回启动。
            // 停止函数会取消自动会话层状态，切换重启不会再被触发。
            self.log(CWL("USB 物理断开，自动停止 CarPlay"))
            self.stop(reason: "USB 物理断开自动停止")
            self.statusLabel.text = CWL("USB 已断开")
            self.applyStatusTone(warning: true)
            self.updateCarLifeStatus(CWL("USB 已断开，CarPlay 已停止"))
            self.refreshLinkStatusLabels()
        }
    }
    /// 状态横幅配色：断开警示橙色，连接成功/正常主题色。
    private func applyStatusTone(warning: Bool) {
        statusWarning = warning
        let color = warning ? UIColor.systemOrange : accentColor
        statusLabel.textColor = color
        statusIconView?.tintColor = color
        statusRowView?.backgroundColor = color.withAlphaComponent(warning ? 0.16 : 0.12)
    }
    /// 未运行/启动前：按 connectedAccessories 里有无 CarLife 配件显示 USB 行。
    private func refreshUSBPhysicalState() {
        let acc = EAAccessoryManager.shared().connectedAccessories.first {
            $0.protocolStrings.contains(WiredCarLifeOutput.protocolName)
        }
        usbLinkConnected = acc != nil
        usbAccessoryName = acc?.name
        refreshLinkStatusLabels()
    }
    /// WiredCarLifeOutput 的 EASession 开/关回调（主线程）。
    private func noteUSBState(connected: Bool, name: String?) {
        usbLinkConnected = connected
        if connected { usbAccessoryName = name ?? usbAccessoryName }
        if !connected { clearConnectedState(reason: CWL("USB 已断开")) }
        refreshLinkStatusLabels()
    }
    /// 断开/停止/切换时清「连接成功」：横幅撤下，状态文案改断开提示。
    /// 只在曾连接成功时改文案，不覆盖正在连接/切换中的状态。
    private func clearConnectedState(reason: String) {
        connectedBanner?.removeFromSuperview(); connectedBanner = nil
        // 断开类原因橙色警示；未连接/切换中恢复主题色。
        applyStatusTone(warning: reason.contains(CWL("已断开")) || reason.contains(CWL("不一致")))
        guard carLifeConnected else { return }
        carLifeConnected = false
        statusLabel.text = reason
        updateCarLifeStatus(reason)
        log(CWL("连接已断开：{1}，已清除连接成功状态", [reason]))
    }
    private func refreshLinkStatusLabels() {
        switch lastWiFiCheckResult {
        case let .match(_, current):
            wifiLinkLabel.text = CWL("Wi-Fi：已连接「{1}」✓", [current])
            wifiLinkLabel.textColor = .systemGreen
        case let .mismatch(preset, current):
            wifiLinkLabel.text = CWL("Wi-Fi：不一致，当前「{1}」，预设「{2}」", [current, preset])
            wifiLinkLabel.textColor = .systemOrange
        case let .noPreset(current):
            wifiLinkLabel.text = current.map { CWL("Wi-Fi：已连接「{1}」（无预设）", [$0]) }
                ?? CWL("Wi-Fi：未连接")
            wifiLinkLabel.textColor = current == nil ? .systemOrange : .secondaryLabel
        case .unknown, nil:
            wifiLinkLabel.text = CWL("Wi-Fi：无法读取当前网络")
            wifiLinkLabel.textColor = .secondaryLabel
        }
        if usbLinkConnected {
            usbLinkLabel.text = CWL("USB：已连接{1}", [usbAccessoryName.map { "「\($0)」" } ?? ""])
            usbLinkLabel.textColor = .systemGreen
        } else {
            usbLinkLabel.text = CWL("USB：未连接")
            usbLinkLabel.textColor = .systemOrange
        }
    }
    deinit {
        wifiPathMonitor.cancel()
        networkStartupTask?.cancel()
    }

    /// 1.8.0: 连接成功提示。首帧发往车机时主页状态 + 绿色横幅 + 震动，
    /// 横幅 4 秒自动消失；日志同步记录（CarLifeSession 首帧处）。
    private var connectedBanner: UILabel?
    private func showConnectedBanner() {
        carLifeConnected = true
        applyStatusTone(warning: false)
        refreshLinkStatusLabels()
        statusLabel.text = CWL("连接成功，车机正在显示 CarPlay")
        updateCarLifeStatus(CWL("连接成功：首帧已发往车机"))
        log(CWL("连接成功：车机画面已显示（首帧到达）"))
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        connectedBanner?.removeFromSuperview()
        let banner = UILabel()
        banner.text = CWL("✓ 连接成功，车机正在显示 CarPlay")
        banner.font = .systemFont(ofSize: 17, weight: .bold)
        banner.textColor = UIColor(red: 0.02, green: 0.08, blue: 0.06, alpha: 1)
        banner.backgroundColor = UIColor(red: 0.25, green: 0.95, blue: 0.75, alpha: 1)
        banner.textAlignment = .center
        banner.layer.cornerRadius = 14; banner.layer.cornerCurve = .continuous
        banner.clipsToBounds = true
        banner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(banner)
        NSLayoutConstraint.activate([
            banner.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            banner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            banner.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 20),
            banner.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -20),
            banner.heightAnchor.constraint(equalToConstant: 48)
        ])
        connectedBanner = banner
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak banner] in
            UIView.animate(withDuration: 0.3, animations: { banner?.alpha = 0 }) { _ in banner?.removeFromSuperview() }
        }
    }

    /// Presets are listed on their own settings page; refresh it if it is open.
    private func refreshWiFiPresetMenu() { reloadVisibleSettings() }
    private func applyWiFiPreset(_ preset: WiFiPreset) {
        WiFiPresetStore.select(preset.ssid)
        ssidField.text = preset.ssid
        channelField.text = String(preset.channel)
        openNetworkSwitch.isOn = preset.isOpen
        passwordField.text = ""
        passwordLoadedForSSID = nil
        loadWiFiPassword()
        wifiBandControl.selectedSegmentIndex = WiFiPresetStore.bandIndex(forChannel: preset.channel)
        refreshWiFiPresetMenu(); refreshNetworkSummary(); refreshWiFiPresetRow()
    }
    /// Band picker: 2.4 GHz -> channel 6, 5 GHz -> channel 36 (home row follows).
    @objc private func wifiBandChanged() {
        channelField.text = String(WiFiPresetStore.channel(forBandIndex: wifiBandControl.selectedSegmentIndex))
        refreshWiFiPresetRow()
    }
    @objc private func wifiChannelEdited() {
        if let channel = UInt8(channelField.text ?? "") {
            wifiBandControl.selectedSegmentIndex = WiFiPresetStore.bandIndex(forChannel: channel)
        }
        refreshWiFiPresetRow()
    }
    private func saveCurrentWiFiPreset() -> Bool {
        let ssid = ssidField.text ?? ""
        let channelText = channelField.text ?? ""
        let channel = channelText.isEmpty ? WiFiPresetStore.defaultChannel : UInt8(channelText)
        guard !ssid.isEmpty, ssid.utf8.count <= 32, let channel, (1...196).contains(channel) else {
            passwordStatus.text = CWL("请输入有效的 Wi-Fi 名称和 1–196 的兼容信道。"); return false
        }
        let password = openNetworkSwitch.isOn ? "" : (passwordField.text ?? "")
        guard openNetworkSwitch.isOn || (8...63).contains(password.utf8.count) else {
            passwordStatus.text = CWL("Wi-Fi 密码需要 8–63 字节。"); return false
        }
        do {
            try WiFiCredentials.save(password, for: ssid)
            WiFiPresetStore.upsert(ssid: ssid, channel: channel, isOpen: openNetworkSwitch.isOn)
            passwordStatus.text = WiFiCredentials.isTemporary(for: ssid)
                ? WiFiCredentials.temporaryNotice : CWL("已保存 Wi-Fi 预设“{1}”", [String(describing: ssid)])
            refreshWiFiPresetMenu()
            return true
        } catch { passwordStatus.text = CWL("保存 Wi-Fi 预设失败：{1}", [String(describing: error.localizedDescription)]); return false }
    }
    @objc private func displaySettingChanged() {
        guard !running else { return }
        saveDisplaySettings()
        updateVideoAspect()
        reloadVisibleSettings()
    }
    @objc private func frameRateChanged() {
        frameRateSlider.value = Float(selectedFrameRate)
        frameRateValueLabel.text = "\(selectedFrameRate) FPS"
        UserDefaults.standard.set(selectedFrameRate, forKey: "displayMaxFPS")
        guard !running else { return }
        saveDisplaySettings()
        updateVideoAspect()
    }
    private func saveDisplaySettings() {
        let defaults = UserDefaults.standard
        defaults.set(resolutionControl.selectedSegmentIndex, forKey: "displayResolutionIndex")
        defaults.set(aspectRatioControl.selectedTitle, forKey: "displayAspectRatio")
        defaults.set(selectedFrameRate, forKey: "displayMaxFPS")
        defaults.set(["auto", "h264", "h265"][max(0, codecControl.selectedSegmentIndex)], forKey: "videoCodec")
        defaults.set(sizeModeControl.selectedSegmentIndex, forKey: "displaySizeMode")
        defaults.set(ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM, forKey: "widthPhysicalMM")
        defaults.set(autoRestartSwitch.isOn, forKey: "autoRestart")
        defaults.set(carButtonSwitch.isOn, forKey: "carButton")
    }
    private var followsCarScreen: Bool { sizeModeControl.selectedSegmentIndex == 0 }
    /// The screen CWL("跟随车机") sizes for: reported in this run, else the ticked or latest saved one.

    /// Size, frame rate and codec for the next session from the settings, the known head-unit
    /// screen and any lighter level chosen by CWL("自动重启").
    /// Size, frame rate and codec for the next session. 1.8.0: CarLife
    /// head units decode H.264 up to 1080p; local preview uses the same plan.
    private func planDisplay() -> DisplayPlan {
        let cap = selectedResolution()
        let portrait = UIDevice.current.userInterfaceIdiom == .pad && orientationControl.selectedSegmentIndex == 1
        var width = portrait ? cap.height : cap.width, height = portrait ? cap.width : cap.height
        let capArea = min(cap.width * cap.height, 1920 * 1080)
        var scale = min(1, (Double(capArea) / Double(width * height)).squareRoot(), 3840 / Double(max(width, height)))
        scale = min(scale, 1920 / Double(width), 1080 / Double(height))
        width = max(320, Int(Double(width) * scale) / 2 * 2); height = max(320, Int(Double(height) * scale) / 2 * 2)
        if !followsCarScreen, let ratio = selectedAspectRatio {
            (width, height) = ReceiverConfiguration.fixedDisplaySize(area: capArea, ratio: ratio,
                maxWidth: 1920, maxHeight: 1080)
        }
        let codec: VideoCodec = codecControl.selectedSegmentIndex == 2 && outputMode == .local ? .h265 : .h264
        let iconWidth = ReceiverConfiguration.iconSizes[max(0, iconSizeControl.selectedSegmentIndex)].widthMM
        return DisplayPlan(width: width, height: height, fps: selectedFrameRate, codec: codec, iconWidthMM: iconWidth)
    }
    private func refreshScreenMenu() { reloadVisibleSettings() }
    private var selectedAspectRatio: ReceiverConfiguration.AspectRatio? {
        ReceiverConfiguration.aspectRatios.first { $0.title == aspectRatioControl.selectedTitle }
    }
    private func selectedResolution() -> (width: Int, height: Int) {
        let options = ReceiverConfiguration.resolutions
        let index = resolutionControl.selectedSegmentIndex
        let option = options.indices.contains(index) ? options[index] : options[ReceiverConfiguration.defaultResolutionIndex]
        return (option.width, option.height)
    }
    private func reloadVisibleSettings() {
        (settingsNavigation?.topViewController as? SettingsPageController)?.reload()
    }
    private func updateVideoAspect() {
        guard videoHeight != nil else { return }
        let plan = running ? (liveDisplay ?? planDisplay()) : planDisplay()
        videoHeight.isActive = false
        videoHeight = inlineVideoContainer.heightAnchor.constraint(equalTo: inlineVideoContainer.widthAnchor,
                                                           multiplier: CGFloat(plan.height) / CGFloat(plan.width))
        videoHeight.priority = .defaultLow
        videoHeight.isActive = true
    }
    @objc private func keepAliveChanged() {
        UserDefaults.standard.set(keepAliveSwitch.isOn, forKey: "backgroundKeepAlive")
        if !keepAliveSwitch.isOn { keepAlive.stop() }
        else if running, UIApplication.shared.applicationState == .active { keepAlive.start() }
    }
    @objc private func appearanceChanged() {
        UserDefaults.standard.set(appearanceControl.selectedSegmentIndex, forKey: "carPlayAppearance")
        applyAppearance()
    }
    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #unavailable(iOS 17.0) { applyAppearance() }
    }
    /// Sends the wanted day/night state; the receiver keeps it for the next session too.
    private func applyAppearance() {
        // iOS flips light/dark while taking the app-switcher snapshot; ignore changes off screen.
        guard UIApplication.shared.applicationState != .background else { return }
        let choice = ReceiverConfiguration.Appearance(rawValue: appearanceControl.selectedSegmentIndex) ?? .system
        let night: Bool
        switch choice {
        case .system: night = traitCollection.userInterfaceStyle == .dark
        case .light: night = false
        case .dark: night = true
        }
        receiver.setNightMode(night)
    }
    private func makeControlButton(_ control: CarPlayControl) -> UIButton {
        var configuration = UIButton.Configuration.tinted()
        configuration.image = UIImage(systemName: control.symbol)
        configuration.cornerStyle = .capsule
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .body)
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            self?.receiver.press(control)
        })
        button.accessibilityLabel = control.title
        button.showsLargeContentViewer = true; button.largeContentTitle = control.title
        return button
    }
    /// The keys worth a button on a touch screen; knob up/down/select stay on keyboards.
    private static let barControls: [CarPlayControl] = [.home, .back, .siri, .previous, .playPause, .next, .hookSwitch]
    private func configureOutputCard(_ card: UIStackView) {
        card.axis = .vertical
        card.spacing = 10
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 18, bottom: 16, trailing: 18)
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 20
        card.layer.cornerCurve = .continuous
    }

    @discardableResult
    private func configureConnectionCard(_ card: UIStackView, title: String, symbol: String, color: UIColor,
                                         instructions: String, status: UILabel, cardTitle: UILabel? = nil) -> UILabel {
        configureOutputCard(card)
        let icon = UIImageView(image: UIImage(systemName: symbol))
        icon.tintColor = color
        icon.contentMode = .scaleAspectFit
        icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
        let titleLabel = cardTitle ?? UILabel()
        titleLabel.text = title
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        let header = UIStackView(arrangedSubviews: [icon, titleLabel])
        header.spacing = 8; header.alignment = .center
        let help = UILabel()
        help.text = instructions
        help.font = .preferredFont(forTextStyle: .subheadline)
        status.font = .preferredFont(forTextStyle: .footnote)
        status.textColor = .secondaryLabel
        for label in [help, status] {
            label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
        }
        card.addArrangedSubview(header)
        card.addArrangedSubview(help)
        card.addArrangedSubview(status)
        return help
    }

    /// Home connection card visibility per output mode.
    private func refreshOutputSummary() {
        let showsLocalOutput = modeControl.selectedSegmentIndex != 2
        carLifeCard.isHidden = !showsLocalOutput || outputMode == .local
        if !running, outputMode == .carLife || outputMode == .carLifeWired {
            updateCarLifeStatus(CWL("等待启动 CarPlay"))
        }
    }
    @objc private func startPictureInPicture() {
        if !pictureInPicture.start() { statusLabel.text = CWL("暂时无法开启画中画") }
    }
    private var displayAspectHeight: CGFloat {
        let plan = planDisplay()
        return CGFloat(plan.height) / CGFloat(plan.width)
    }
    private func configureDisplay(_ config: inout ReceiverConfiguration) {
        let plan = planDisplay()
        config.rightHandDrive = driveControl.selectedSegmentIndex == 1
        config.width = plan.width; config.height = plan.height
        config.maxFPS = plan.fps; config.videoCodec = plan.codec
        config.widthPhysicalMM = plan.iconWidthMM
        config.viewArea = DisplayViewArea.load(output: outputMode.rawValue, instrument: nil)
        if carButtonSwitch.isOn {
            config.oemIconPNG = customVehicleIcon ?? Self.carButtonIcon
            config.oemIconLabel = String((nameField.text ?? "").prefix(12)).isEmpty ? "DuylCarPlay" : String((nameField.text ?? "").prefix(12))
        }
        config.carLifeEnabled = outputMode == .carLife
        config.carLifeWiredEnabled = outputMode == .carLifeWired
        let carLifeAddress = (carLifeAddressField.text ?? "").trimmingCharacters(in: .whitespaces)
        config.carLifeAddress = !config.carLifeEnabled || carLifeAddress.isEmpty ? nil : carLifeAddress
    }
    @objc private func toggleSettings() { revealSettings() }
    @objc private func driveChanged() {
        UserDefaults.standard.set(driveControl.selectedSegmentIndex == 1, forKey: "rightHandDrive")
    }
    @objc private func orientationChanged() {
        guard !running else { return }
        UserDefaults.standard.set(orientationControl.selectedSegmentIndex == 1, forKey: "portraitDisplay")
        updateVideoAspect()
        reloadVisibleSettings()
    }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        guard fullscreenContainer != nil, UIDevice.current.userInterfaceIdiom == .pad else { return .all }
        return orientationControl.selectedSegmentIndex == 1 ? .portrait : .landscape
    }
    @objc private func showFullscreen() {
        guard displayedVideo, fullscreenContainer == nil else { return }
        view.endEditing(true)
        NSLayoutConstraint.deactivate(inlineVideoConstraints)
        videoSurface.removeFromSuperview()
        let container = UIView(); container.backgroundColor = .black; container.translatesAutoresizingMaskIntoConstraints = false
        fullscreenContainer = container; view.addSubview(container); container.addSubview(videoSurface)
        videoSurface.translatesAutoresizingMaskIntoConstraints = false
        fullscreenConstraints = [container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor), container.topAnchor.constraint(equalTo: view.topAnchor),
            container.bottomAnchor.constraint(equalTo: view.bottomAnchor), videoSurface.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            videoSurface.trailingAnchor.constraint(equalTo: container.trailingAnchor), videoSurface.topAnchor.constraint(equalTo: container.topAnchor),
            videoSurface.bottomAnchor.constraint(equalTo: container.bottomAnchor)]
        NSLayoutConstraint.activate(fullscreenConstraints)
        if !sessionHasVehicleButton { addFullscreenExitButton(to: container) }
        navigationController?.setNavigationBarHidden(true, animated: false)
        setNeedsStatusBarAppearanceUpdate(); setNeedsUpdateOfHomeIndicatorAutoHidden()
        if UIDevice.current.userInterfaceIdiom == .pad {
            setNeedsUpdateOfSupportedInterfaceOrientations()
            view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: supportedInterfaceOrientations)) { [weak self] _ in
                self?.log(CWL("请把 iPad 旋转到所选方向以获得全屏画面"))
            }
        }
    }

    private func addFullscreenExitButton(to container: UIView) {
        let exit = UIButton(type: .system)
        let icon = UIImage(systemName: "arrow.down.right.and.arrow.up.left", withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))
        exit.setImage(icon, for: .normal)
        exit.tintColor = .white
        exit.backgroundColor = .clear
        exit.layer.cornerRadius = 22
        exit.layer.borderWidth = 1
        exit.layer.borderColor = UIColor.white.withAlphaComponent(0.35).cgColor
        exit.layer.shadowColor = UIColor.black.cgColor
        exit.layer.shadowOpacity = 0.8
        exit.layer.shadowRadius = 2
        exit.layer.shadowOffset = .zero
        exit.accessibilityLabel = CWL("退出全屏")
        exit.addTarget(self, action: #selector(hideFullscreen), for: .touchUpInside)
        exit.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(exit)
        fullscreenExitButton = exit

        let constraints = [
            exit.widthAnchor.constraint(equalToConstant: 44), exit.heightAnchor.constraint(equalToConstant: 44),
            exit.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 8),
            exit.leadingAnchor.constraint(equalTo: container.safeAreaLayoutGuide.leadingAnchor, constant: 8)]
        NSLayoutConstraint.activate(constraints)
        fullscreenConstraints += constraints
        refreshFullscreenExitButton()
    }
    private func refreshFullscreenExitButton() {
        guard let exit = fullscreenExitButton else { return }
        if exit.alpha < 1 {
            UIView.animate(withDuration: 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                exit.alpha = 1
            }
        }
        if let fullscreenFadeTimer {
            fullscreenFadeTimer.fireDate = Date(timeIntervalSinceNow: 5)
            return
        }
        let timer = Timer(timeInterval: 5, repeats: false) { [weak self, weak exit] _ in
            self?.fullscreenFadeTimer = nil
            UIView.animate(withDuration: 0.3, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                exit?.alpha = 0.3
            }
        }
        fullscreenFadeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func hideFullscreen() {
        guard let container = fullscreenContainer else { return }
        fullscreenFadeTimer?.invalidate()
        fullscreenFadeTimer = nil
        fullscreenExitButton = nil
        UIView.performWithoutAnimation {
            NSLayoutConstraint.deactivate(fullscreenConstraints)
            fullscreenConstraints = []
            videoSurface.removeFromSuperview()
            container.removeFromSuperview()
            fullscreenContainer = nil
            restoreInlineVideoSurface()
            navigationController?.setNavigationBarHidden(false, animated: false)
            setNeedsUpdateOfSupportedInterfaceOrientations()
            setNeedsStatusBarAppearanceUpdate()
            setNeedsUpdateOfHomeIndicatorAutoHidden()
            view.layoutIfNeeded()
        }
        pictureInPicture.sourceMayBeReady()
    }

    private func restoreInlineVideoSurface() {
        inlineVideoContainer.addSubview(videoSurface)
        inlineVideoConstraints = [
            videoSurface.leadingAnchor.constraint(equalTo: inlineVideoContainer.leadingAnchor),
            videoSurface.trailingAnchor.constraint(equalTo: inlineVideoContainer.trailingAnchor),
            videoSurface.topAnchor.constraint(equalTo: inlineVideoContainer.topAnchor),
            videoSurface.bottomAnchor.constraint(equalTo: inlineVideoContainer.bottomAnchor)
        ]
        NSLayoutConstraint.activate(inlineVideoConstraints)
    }

    @objc private func networkNameChanged() {
        passwordLoadedForSSID = nil
        passwordField.text = ""; openNetworkSwitch.isOn = false; passwordStatus.text = ""
        // No table rebuild while the user is typing an SSID or composing Chinese text.
        refreshNetworkSummary()
    }
    @objc private func loadWiFiPassword() {
        let ssid = ssidField.text ?? ""
        // Merely revisiting the name field must not overwrite an edited password with Keychain.
        guard passwordLoadedForSSID != ssid else { return }
        passwordLoadedForSSID = ssid
        do {
            if let saved = try WiFiCredentials.password(for: ssid) {
                passwordField.text = saved; openNetworkSwitch.isOn = saved.isEmpty
                passwordStatus.text = WiFiCredentials.isTemporary(for: ssid)
                    ? WiFiCredentials.temporaryNotice : CWL("已读取保存的 Wi-Fi 配置")
            }
        } catch {
            if (error as NSError).domain == NSOSStatusErrorDomain,
               (error as NSError).code == Int(errSecMissingEntitlement) {
                passwordStatus.text = CWL("当前签名无法读取钥匙串（-34018）。请手动输入 Wi-Fi 密码，密码仅在本次 App 运行期间保留。")
            } else { passwordStatus.text = CWL("无法读取已保存的密码，请重新输入。") }
        }
    }
    private func refreshNetworkSummary() {
        let name = ssidField.text ?? ""
        connectionHelp.isHidden = false
        if needsNetworkDetails, !name.isEmpty {
            networkSummary.text = CWL("CarPlay Wi-Fi 预设：{1}", [String(describing: name)])
        } else if needsNetworkDetails {
            networkSummary.text = CWL("请在设置中添加或选择 Wi-Fi 预设。")
        } else {
            networkSummary.text = CWL("让两台设备连接同一个 Wi-Fi。")
        }
        refreshWiFiPresetRow()
        checkWiFiPresetConsistency(requestPermission: false, logResult: false)
    }
    /// 校验当前实际 Wi-Fi 与预设是否一致：主页/设置页明示 + 打日志。
    /// 启动前核对对照 OpenXPlay：明确不一致阻断，读不到放行。
    /// requestPermission 时才弹定位授权（设置页手动验证/启动时）。
    private func checkWiFiPresetConsistency(requestPermission: Bool, logResult: Bool,
                                            completion: ((WiFiPresetCheck.Result) -> Void)? = nil) {
        let preset = (ssidField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let authorization = locationManager.authorizationStatus
        if authorization == .notDetermined {
            if requestPermission {
                awaitingWiFiCheckPermission = true
                locationManager.requestWhenInUseAuthorization()
            }
            let result = WiFiPresetCheck.evaluate(preset: preset, current: nil,
                                unknownReason: CWL("无法读取（未授权定位）"))
            applyWiFiCheckResult(result, logResult: logResult); completion?(result)
            return
        }
        guard authorization == .authorizedWhenInUse || authorization == .authorizedAlways else {
            let result = WiFiPresetCheck.evaluate(preset: preset, current: nil,
                                unknownReason: CWL("无法读取（定位未授权）"))
            applyWiFiCheckResult(result, logResult: logResult); completion?(result)
            return
        }
        guard !wifiCheckInFlight else { completion?(.unknown(preset: preset, reason: CWL("核对中"))); return }
        wifiCheckInFlight = true
        WiFiPresetCheck.fetchCurrentSSID { [weak self] current in
            DispatchQueue.main.async {
                guard let self else { return }
                self.wifiCheckInFlight = false
                let presetNow = (self.ssidField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let result = WiFiPresetCheck.evaluate(preset: presetNow, current: current,
                                                     unknownReason: CWL("无法读取（未连 Wi-Fi 或签名无 wifi-info 权限）"))
                self.applyWiFiCheckResult(result, logResult: logResult); completion?(result)
            }
        }
    }
    /// 主页预设行刷新：SSID + 频段（信道 ≤14 为 2.4 GHz，否则 5 GHz）+ 一致绿勾。
    private func refreshWiFiPresetRow() {
        let name = (ssidField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        wifiPresetSSIDLabel.text = name.isEmpty ? CWL("未选择 Wi-Fi 预设") : name
        let channel = Int(channelField.text ?? "") ?? Int(WiFiPresetStore.defaultChannel)
        wifiPresetBandLabel.text = channel <= 14 ? "2.4 GHz" : "5 GHz"
        wifiPresetCheckIcon.isHidden = !wifiPresetMatches
        wifiPresetRow.isHidden = !needsNetworkDetails
    }
    private func applyWiFiCheckResult(_ result: WiFiPresetCheck.Result, logResult: Bool) {
        lastWiFiCheckResult = result
        // 1.8.5: 明确不一致=没连预设 Wi-Fi，清连接成功；
        // unknown 只是读不到，不误清。
        if case .mismatch = result { clearConnectedState(reason: CWL("Wi-Fi 已断开或不一致")) }
        refreshLinkStatusLabels()
        wifiCheckLabel.text = result.summaryText
        wifiCheckSettingsLabel.text = result.summaryText
        let color: UIColor = result.isWarning ? .systemOrange : .secondaryLabel
        wifiCheckLabel.textColor = color
        wifiCheckSettingsLabel.textColor = color
        if case .match = result { wifiPresetMatches = true } else { wifiPresetMatches = false }
        refreshWiFiPresetRow()
        if logResult { log(result.logText) }
    }
    @objc private func detectNetwork() { refreshCurrentNetwork(requestPermission: true) }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if awaitingWiFiCheckPermission, manager.authorizationStatus != .notDetermined {
            awaitingWiFiCheckPermission = false
            checkWiFiPresetConsistency(requestPermission: false, logResult: true)
        }
        guard awaitingNetworkPermission, manager.authorizationStatus != .notDetermined else { return }
        awaitingNetworkPermission = false
        guard activeWiFiForm != nil else { return }
        refreshCurrentNetwork(requestPermission: true)
    }
    private func refreshCurrentNetwork(requestPermission: Bool) {
        guard canDetectWiFiName, !running, !waitingForNetwork, !fetchingNetwork, needsNetworkDetails,
              requestPermission || (activeWiFiForm == nil && (ssidField.text ?? "").isEmpty) else { return }
        let authorization = locationManager.authorizationStatus
        if authorization == .notDetermined, requestPermission {
            awaitingNetworkPermission = true; locationManager.requestWhenInUseAuthorization(); return
        }
        guard authorization == .authorizedWhenInUse || authorization == .authorizedAlways else {
            if requestPermission {
                passwordStatus.text = CWL("可以手动填写 Wi-Fi 名称，也可允许定位后自动读取。")
                reloadVisibleSettings()
            }
            return
        }
        fetchingNetwork = true
        let previousSSID = ssidField.text
        let form = activeWiFiForm
        NEHotspotNetwork.fetchCurrent { [weak self] network in
            DispatchQueue.main.async {
                guard let self else { return }; self.fetchingNetwork = false
                guard !self.running, !self.ssidField.isFirstResponder, !self.passwordField.isFirstResponder,
                      self.ssidField.text == previousSSID, self.activeWiFiForm == form, !self.waitingForNetwork else { return }
                guard let network else {
                    if requestPermission {
                        self.passwordStatus.text = CWL("无法读取 Wi-Fi 名称，请手动填写。")
                        self.reloadVisibleSettings()
                    }
                    return
                }
                if self.ssidField.text != network.ssid {
                    self.ssidField.text = network.ssid; self.networkNameChanged(); self.loadWiFiPassword()
                }
                self.refreshNetworkSummary()
                if requestPermission { self.reloadVisibleSettings() }
            }
        }
    }
    @objc private func forgetWiFiPassword() {
        let ssid = ssidField.text ?? ""
        guard !ssid.isEmpty else { return }
        do {
            try WiFiCredentials.forget(ssid)
            WiFiPresetStore.remove(ssid)
            if let next = WiFiPresetStore.selected() { applyWiFiPreset(next) }
            else {
                ssidField.text = ""; passwordField.text = ""; channelField.text = String(WiFiPresetStore.defaultChannel); wifiBandControl.selectedSegmentIndex = 0; openNetworkSwitch.isOn = false
                passwordLoadedForSSID = nil
                refreshWiFiPresetMenu(); refreshNetworkSummary()
            }
            passwordStatus.text = CWL("已删除 Wi-Fi 预设“{1}”", [String(describing: ssid)])
        } catch { passwordStatus.text = CWL("无法删除 Wi-Fi 预设：{1}", [String(describing: error.localizedDescription)]) }
    }
    private func saveSettings(_ config: ReceiverConfiguration) -> Bool {
        let saveWiFi = needsNetworkDetails
        do { if saveWiFi { try WiFiCredentials.save(config.password, for: config.ssid) } }
        catch { statusLabel.text = CWL("无法安全保存 Wi-Fi 密码，请重试。"); return false }
        if saveWiFi {
            passwordStatus.text = WiFiCredentials.savedMessage(for: config.ssid)
            UserDefaults.standard.set(config.ssid, forKey: "wifiSSID")
            UserDefaults.standard.set(Int(config.wifiChannel), forKey: "wifiChannel")
            WiFiPresetStore.upsert(ssid: config.ssid, channel: config.wifiChannel, isOpen: openNetworkSwitch.isOn)
            refreshWiFiPresetMenu()
        }
        audioSettingChanged()
        UserDefaults.standard.set(resolutionControl.selectedSegmentIndex, forKey: "displayResolutionIndex")
        saveDisplaySettings()
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex != 0, forKey: "pictureInPictureEnabled")
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex, forKey: "pictureInPictureTiming")
        saveHeadUnitOutput()
        if modeControl.selectedSegmentIndex != 2 { UserDefaults.standard.set(config.name, forKey: "receiverName") }
        return true
    }
    @objc private func testSameDeviceTransport() {
        guard !running else {
            statusLabel.text = CWL("请先停止 CarPlay，再测试本机传输。")
            saveTransportProbeResult(CWL("blocked: CarPlay 正在运行"))
            return
        }
        transportProbeButton.isEnabled = false
        transportProbe.stop()
        do {
            let identifier = "CarWithin-Transport-Probe-\(UUID().uuidString)"
            try transportProbe.start(withIdentifier: identifier, transportType: 2)
            statusLabel.text = CWL("本机传输能力可用")
            log(CWL("CoreAccessories 已创建并发布 protocol-4 iAP2 endpoint"))
            saveTransportProbeResult(CWL("success: CoreAccessories 已发布 protocol-4 iAP2 endpoint"))
        } catch {
            statusLabel.text = CWL("本机传输能力不可用")
            log(CWL("CoreAccessories 传输测试失败：{1}", [String(describing: error.localizedDescription)]))
            saveTransportProbeResult("failure: \(error.localizedDescription)")
        }
        transportProbe.stop()
        transportProbeButton.isEnabled = true
    }
    private func saveTransportProbeResult(_ result: String) {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let value = "\(ISO8601DateFormatter().string(from: Date()))\n\(result)\n"
        do {
            try value.write(to: documents.appendingPathComponent("transport-probe.txt"), atomically: true, encoding: .utf8)
        } catch {
            log(CWL("无法保存传输测试结果：{1}", [String(describing: error.localizedDescription)]))
        }
    }
    private func loadIdentity() {
        let importing = ProcessInfo.processInfo.arguments.contains("--import-mfi-identity")
        do {
            if importing {
                identity = try AccessoryIdentityStore.importFromDocuments()
                log(CWL("MFi 身份验证通过并已保存到本机 Keychain"))
                saveIdentityImportResult(CWL("success: MFi 身份已验证并保存到 Keychain"))
            } else if let keychainIdentity = try? AccessoryIdentityStore.load() {
                identity = keychainIdentity
                log(CWL("已从 Keychain 载入 MFi 身份，ECDSA 自检通过"))
            } else {
                identity = try AccessoryIdentityStore.loadFromBundle()
                log(CWL("已从内置资源载入 MFi 身份，ECDSA 自检通过"))
            }
            startButton.isEnabled = true
            statusLabel.text = CWL("可以开始连接")
        } catch {
            identity = nil
            statusLabel.text = CWL("尚未导入有效的 MFi 身份"); startButton.isEnabled = false
            log(CWL("请通过 Documents/IdentityImport 导入 certificate.p7b、leaf.cer 和 private.x963。错误：{1}", [String(describing: error.localizedDescription)]))
            if importing { saveIdentityImportResult("failure: \(error.localizedDescription)") }
        }
    }
    private func saveIdentityImportResult(_ result: String) {
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let value = "\(ISO8601DateFormatter().string(from: Date()))\n\(result)\n"
        do {
            try value.write(to: documents.appendingPathComponent("identity-import-result.txt"), atomically: true, encoding: .utf8)
        } catch {
            log(CWL("无法保存身份导入结果：{1}", [String(describing: error.localizedDescription)]))
        }
    }
    @objc private func toggleReceiverButton() { toggleReceiver(manual: true) }
    private func toggleReceiver(manual: Bool = false) {
        if running || waitingForNetwork {
            if manual { autoConnectManualSuppressed = true }
            stop(reason: manual ? "手动点按停止按钮" : "程序化 toggleReceiver 停止", manual: manual)
            return
        }
        log("[启动版本] \(appBuildLabel)")
        // 启动前核对 Wi-Fi（对照 OpenXPlay WiFiStartupCheck）：明确不一致
        // 阻断并提示；读不到/超时放行。超时阈值为我方取值，非对方确证值。
        var decided = false
        let proceed = { [weak self] (result: WiFiPresetCheck.Result?) in
            guard let self, !decided else { return }
            decided = true
            if let result, case let .mismatch(preset, current) = result {
                let popup = WiFiMismatchViewController(preset: preset, current: current)
                popup.onEdit = { [weak self] in self?.revealSettings(wifi: true) }
                popup.onIgnore = { [weak self] in
                    self?.log("Wi-Fi 预设校验：用户忽略不一致，继续启动")
                    self?.startReceiverAfterWiFiCheck()
                }
                popup.modalPresentationStyle = .overFullScreen
                popup.modalTransitionStyle = .crossDissolve
                (self.settingsNavigation ?? self).present(popup, animated: true)
                return
            }
            self.startReceiverAfterWiFiCheck()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { proceed(nil) }
        checkWiFiPresetConsistency(requestPermission: true, logResult: true) { proceed($0) }
    }

    private func startReceiverAfterWiFiCheck() {
        clearConnectedState(reason: CWL("未连接"))
        beginAutoLayerAttemptIfNeeded()
        let startupAt = ProcessInfo.processInfo.systemUptime
        if modeControl.selectedSegmentIndex == 1 {
            log("本机 CarPlay 启动计时：开始")
        }
        clearStartupHint()
        view.endEditing(true)
        refreshNetworkAddresses()
        let channel = UInt8(channelField.text ?? "") ?? WiFiPresetStore.defaultChannel
        guard (1...196).contains(channel) else {
            revealSettings(); statusLabel.text = CWL("兼容信道请输入 1–196，或留空使用默认值 6。"); return
        }
        let requiresWiFiCredentials = needsNetworkDetails
        guard !requiresWiFiCredentials || openNetworkSwitch.isOn || !(passwordField.text ?? "").isEmpty else {
            statusLabel.text = CWL("请输入 Wi-Fi 密码；开放网络请选择“无密码”。")
            revealSettings(wifi: true); return
        }
        let password = !requiresWiFiCredentials || openNetworkSwitch.isOn ? "" : (passwordField.text ?? "")
        if modeControl.selectedSegmentIndex == 2 {
            guard let identity, let target = remoteTarget else {
                statusLabel.text = CWL("请先选择 iPad 接收端，并确保两台设备位于同一 Wi-Fi。"); return
            }
            let config = ReceiverConfiguration(name: target.name, address: target.address,
                ssid: ssidField.text ?? "", password: password, port: target.port,
                wifiChannel: channel, audioEnabled: false, deviceID: target.deviceID)
            do { try config.validate(requiresLocalAddress: false) } catch {
                revealSettings(); statusLabel.text = error.localizedDescription; return
            }
            guard saveSettings(config) else { return }
            if keepAliveSwitch.isOn { keepAlive.start() }
            view.endEditing(true); running = true; keepAlive.carPlayActive = true; CarPlayAudio.resetDuckForNewSession(); modeControl.isEnabled = false; setEditing(false)
            receiverPicker.isEnabled = false; receiverBrowser.stop()
            UIApplication.shared.isIdleTimerDisabled = true
            startButton.setTitle(CWL("停止 iPad 连接"), for: .normal)
            log(CWL("正在请求把本机 CarPlay 投送到 {1}（{2}:{3}）", [String(describing: target.name), String(describing: target.address), String(describing: target.port)]))
            sameDevice.start(configuration: config, identity: identity, expectsLocalControl: false)
            return
        }
        if modeControl.selectedSegmentIndex == 1 {
            guard let identity else { return }
            guard let address = localCarPlayAddress else {
                waitForLocalNetwork()
                return
            }
            var config = ReceiverConfiguration(name: nameField.text ?? "DuylCarPlay", address: address,
                ssid: ssidField.text ?? "", password: password, wifiChannel: channel,
                audioEnabled: soundOutput != .phone,
                deviceID: ReceiverConfiguration.persistentDeviceID())
            configureDisplay(&config)
            do { try config.validate(requiresWiFiCredentials: requiresWiFiCredentials) } catch {
                log(CWL("无法启动本机 CarPlay：{1}", [String(describing: error.localizedDescription)]))
                revealSettings(); statusLabel.text = error.localizedDescription; return
            }
            liveDisplay = DisplayPlan(width: config.width, height: config.height, fps: config.maxFPS,
                                      codec: config.videoCodec, iconWidthMM: config.widthPhysicalMM)
            updateVideoAspect()
            guard saveSettings(config) else { return }
            sessionHasVehicleButton = CarPlayInfo.vehicleButtonSize(in: config) != nil
            if keepAliveSwitch.isOn { keepAlive.start() }
            view.endEditing(true)
            running = true; keepAlive.carPlayActive = true; CarPlayAudio.resetDuckForNewSession(); modeControl.isEnabled = false; setEditing(false)
            startButton.setTitle(CWL("停止 CarPlay"), for: .normal)
            startButton.configuration?.image = UIImage(systemName: "stop.fill")
            statusLabel.text = CWL("正在启动本机 CarPlay…")
            UIApplication.shared.isIdleTimerDisabled = true
            let startupID = UUID()
            localStartupID = startupID
            receiver.onMediaStalled = { [weak self] reason in
                guard let self, self.running, self.localStartupID == startupID, self.projectionRecoveryID == nil else { return }
                let recovery = UUID()
                self.projectionRecoveryID = recovery
                if config.carLifeWiredEnabled, self.keepAliveSwitch.isOn {
                    // 接收端已退役旧投屏。只在重连空档恢复播放器，不碰活跃的通话或投屏。
                    self.projectionRecoveryTask = UIApplication.shared.beginBackgroundTask(withName: "DuylCarPlay 投屏重连") { [weak self] in
                        guard let self, self.projectionRecoveryID == recovery else { return }
                        self.endProjectionRecoveryTask()
                    }
                    self.keepAlive.recoverBetweenProjections()
                    self.log("[MEDIA-HEALTH] 投屏重连保护：后台任务=\(self.projectionRecoveryTask != .invalid) 播放器=\(self.keepAlive.isPlaying)")
                }
                let restarted = self.sameDevice.restartWiredProjection()
                guard self.running, self.localStartupID == startupID, self.projectionRecoveryID == recovery else { return }
                guard restarted else {
                    self.autoRestartCarPlay(reason: reason)
                    return
                }
                self.log("[MEDIA-HEALTH] \(reason)，保留 USB 车机会话，仅重连本机投屏")
                self.updateProjectionActivity("reconnecting")
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                    guard let self, self.running, self.localStartupID == startupID, self.projectionRecoveryID == recovery else { return }
                    self.autoRestartCarPlay(reason: "本机重连10秒未收到关键帧")
                }
            }
            receiver.onProjectionVideoReady = { [weak self] in
                guard let self, self.running, self.localStartupID == startupID else { return }
                if self.projectionRecoveryID != nil {
                    self.projectionRecoveryID = nil
                    self.log("[MEDIA-HEALTH] 本机重连已收到关键帧，取消完整重启")
                }
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - startupAt) * 1000)
                self.log("本机 CarPlay 启动计时：收到首个视频关键帧，累计 \(elapsed) ms")
                self.sameDevice.didReceiveVideo()
                self.updateProjectionActivity("video")
            }
            // 有线 EA 打开时机：等 iAP2 配对完成（0x1D02）再打开
            // 车机会话（Crelay 配对门），2 秒未配对先打开兜底。
            receiver.deferWiredStart = config.carLifeWiredEnabled
            sameDevice.onIdentified = { [weak self] in
                guard let self, self.running, self.localStartupID == startupID else { return }
                self.receiver.openWiredSession(reason: CWL("iAP2 配对完成，现在打开车机会话"))
            }
            receiver.onListening = { [weak self] port in
                guard let self, self.running, self.localStartupID == startupID else { return }
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - startupAt) * 1000)
                self.log("本机 CarPlay 启动计时：控制监听就绪，累计 \(elapsed) ms")
                var live = config; live.port = port
                self.controlBrowser.start()
                self.sameDevice.start(configuration: live, identity: identity)
                if config.carLifeWiredEnabled {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                        guard let self, self.running, self.localStartupID == startupID else { return }
                        self.receiver.openWiredSession(reason: CWL("iAP2 未在 2 秒内完成配对，先打开车机会话"))
                    }
                }
            }
            receiver.start(configuration: config, identity: identity)
            if autoLayerActive {
                statusLabel.text = autoLayerStatusText()
                updateCarLifeStatus(autoLayerStatusText())
            }
            watchStartupAddress(address)
            return
        }
        guard let identity else { return }
        let addresses = ReceiverConfiguration.localIPv4Addresses()
        if !addresses.contains(ipField.text ?? "") { ipField.text = addresses.first }
        var config = ReceiverConfiguration(name: nameField.text ?? "DuylCarPlay", address: ipField.text ?? "",
            ssid: ssidField.text ?? "", password: password, wifiChannel: channel,
            audioEnabled: soundOutput != .phone,
            deviceID: ReceiverConfiguration.persistentDeviceID())
        configureDisplay(&config)
        do { try config.validate(requiresWiFiCredentials: needsNetworkDetails) } catch {
            statusLabel.text = error.localizedDescription
            log(CWL("无法启动：{1}", [String(describing: error.localizedDescription)]))
            revealSettings(wifi: config.ssid.isEmpty)
            return
        }
        guard saveSettings(config) else { return }
        sessionHasVehicleButton = CarPlayInfo.vehicleButtonSize(in: config) != nil
        if keepAliveSwitch.isOn { keepAlive.start() }
        view.endEditing(true)
        running = true; keepAlive.carPlayActive = true; CarPlayAudio.resetDuckForNewSession(); modeControl.isEnabled = false; setEditing(false)
        startButton.setTitle(CWL("停止接收"), for: .normal)
        startButton.configuration?.image = UIImage(systemName: "stop.fill")
        UIApplication.shared.isIdleTimerDisabled = true; statusLabel.text = CWL("正在启动接收服务…")
        receiver.onListening = { [weak self] port in
            guard let self, self.running else { return }
            var live = config; live.port = port
            self.statusLabel.text = CWL("正在等待 iPhone 连接")
            if self.bluetoothSetupSwitch.isOn { self.bluetooth.start(configuration: live) }
        }
        receiver.start(configuration: config, identity: identity)
    }

    private var localCarPlayAddress: String? {
        ReceiverConfiguration.wifiIPv4Address()
            ?? (UIDevice.current.userInterfaceIdiom == .phone ? nil : ReceiverConfiguration.localIPv4Addresses().first)
    }

    private func refreshNetworkAddresses() {
        if let address = ReceiverConfiguration.wifiIPv4Address() { ipField.text = address }
    }

    private func waitForLocalNetwork() {
        updateProjectionActivity("connecting")
        waitingForNetwork = true
        modeControl.isEnabled = false
        setEditing(false)
        startButton.setTitle(CWL("取消连接"), for: .normal)
        statusLabel.text = CWL("正在等待 Wi-Fi 分配 IP 地址…")
        networkStartupTask?.cancel()
        networkStartupTask = Task { [weak self] in
            var candidate: String?
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self else { return }
                let address = self.localCarPlayAddress
                if let address, address == candidate, UIApplication.shared.applicationState == .active {
                    self.waitingForNetwork = false
                    self.modeControl.isEnabled = true
                    self.setEditing(true)
                    self.toggleReceiver()
                    if !self.running, !self.waitingForNetwork { self.endProjectionActivity() }
                    return
                }
                candidate = address
            }
            guard let self else { return }
            self.stop(reason: "等待 Wi-Fi 地址超时")
            self.statusLabel.text = CWL("未获得 Wi-Fi 地址。请连接正确的 Wi-Fi 后重试。")
        }
    }

    private func watchStartupAddress(_ initialAddress: String) {
        networkStartupTask?.cancel()
        networkStartupTask = Task { [weak self] in
            var candidate: String?
            var stableSamples = 0
            var lostAddress = false
            for _ in 0..<90 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, let self, self.running, !self.displayedVideo else { return }
                let address = self.localCarPlayAddress
                self.refreshNetworkAddresses()
                if address == nil { lostAddress = true }
                if address != candidate { candidate = address; stableSamples = 0 }
                stableSamples += 1
                guard let address, address != initialAddress || lostAddress, stableSamples >= 3,
                      self.networkRestartCount < 2, UIApplication.shared.applicationState == .active else { continue }
                self.networkRestartCount += 1
                self.log(CWL("启动期间 Wi-Fi 已切换或恢复，使用当前地址重新连接 CarPlay"))
                self.stop(reason: "启动期间 Wi-Fi 切换自动重启")
                self.toggleReceiver()
                return
            }
        }
    }

    private func stop(reason: String = "未标注来源", manual: Bool = false,
                      preservingBackgroundAudio: Bool = false,
                      preservingProjectionActivity: Bool = false,
                      allowAutoLayerRestart: Bool = false) {
        // 记录每次停止来源（1.5.8 曾无日志自停，来源无从判读）。
        log(CWL("停止 CarPlay 接收：来源={1}", [reason]))
        // 1.8.5: 手动停止/自动切换间隙/推流停止都不残留连接成功。
        clearConnectedState(reason: allowAutoLayerRestart ? CWL("会话层切换中…") : CWL("未连接"))
        if !allowAutoLayerRestart { cancelAutoLayerState() }
        if !preservingProjectionActivity { endProjectionActivity() }
        localStartupID = nil
        receiver.onProjectionVideoReady = nil
        receiver.onMediaStalled = nil
        projectionRecoveryID = nil
        networkStartupTask?.cancel()
        networkStartupTask = nil
        waitingForNetwork = false
        clearStartupHint()
        updateCarLifeStatus(CWL("等待启动 CarPlay。"))
        running = false; keepAlive.carPlayActive = false
        sessionHasVehicleButton = false
        pictureInPicture.stop { [weak self] in
            guard let self, !self.running else { return }
            if !preservingBackgroundAudio { self.keepAlive.stop() }
            self.hideFullscreen()
            self.videoSurface.reset()
            self.inlineVideoContainer.isHidden = true
        }
        skippedLocalVideo = false
        videoActions.isHidden = true; controlBar.isHidden = true
        displayedVideo = false; didRequestImmediatePiP = false
        receiver.onListening = nil; bluetooth.stop(); sameDevice.stop(); controlBrowser.stop(); receiver.stop()
        receiverBrowser.stop()
        modeControl.isEnabled = true
        UIApplication.shared.isIdleTimerDisabled = false; setEditing(true)
        modeChanged()
        applyStatusTone(warning: false)
        statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : CWL("已停止")
        refreshUSBPhysicalState()
        checkWiFiPresetConsistency(requestPermission: false, logResult: false)
        log(CWL("CarPlay 接收已停止"))
    }

    private func clearStartupHint() {
        startupHintTask?.cancel()
        startupHintTask = nil
        startupHintGeneration = UUID()
        startupHint.text = nil
        startupHint.isHidden = true
    }

    private func scheduleStartupHint() {
        guard modeControl.selectedSegmentIndex == 1, startupHintTask == nil else { return }
        let generation = startupHintGeneration
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.startupHintGeneration == generation, self.running,
                  !self.displayedVideo, self.modeControl.selectedSegmentIndex == 1 else { return }
            self.startupHint.text = CWL("连接较久时，可尝试在系统设置中关闭再打开 Wi-Fi。当前仍在继续连接。")
            self.startupHint.isHidden = false
        }
        startupHintTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: task)
    }
    @objc private func modeChanged() {
()
                if UIDevice.current.userInterfaceIdiom == .phone { modeControl.selectedSegmentIndex = 1 }
        UserDefaults.standard.set(modeControl.selectedSegmentIndex, forKey: "connectionMode")
        let local = modeControl.selectedSegmentIndex == 1
        let remote = modeControl.selectedSegmentIndex == 2
        receiverBrowser.stop(); remoteTarget = nil
        receiverPicker.isHidden = !remote
        if remote {
            receiverPicker.menu = nil; receiverPicker.isEnabled = false
            receiverPicker.setTitle(CWL("正在搜索 iPad 接收端…"), for: .normal)
            receiverBrowser.start()
        }
        let title = remote ? CWL("连接到 iPad") : local ? "DuylCarPlay" : CWL("CarPlay 接收屏")
        let headingText = NSMutableAttributedString(string: title)
        if local, let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            headingText.append(NSAttributedString(string: "（\(version)）", attributes: [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold),
                .foregroundColor: UIColor.secondaryLabel
            ]))
        }
        heading.attributedText = headingText
        explanation.text = remote ? CWL("选择一台 iPad，把这台 iPhone 的 CarPlay 投送到它的屏幕。")
            : local ? nil : CWL("接收另一台 iPhone 的导航、音乐和触控画面。") // 1.10.20 首页删没用说明
        connectionHelp.text = remote
            ? CWL("让 iPhone 和 iPad 连接同一个 Wi-Fi。")
            : local ? nil
            : CWL("先启动此接收屏，再从另一台 iPhone 发起连接。")
        refreshNetworkSummary()
        refreshOutputSummary()
        startButton.isEnabled = identity != nil
        startButton.configuration?.image = UIImage(systemName: "play.fill")
        startButton.setTitle(remote ? CWL("连接到 iPad") : local ? CWL("启动本机 CarPlay") : CWL("启动 CarPlay 接收屏"), for: .normal)
        statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : remote ? CWL("请选择接收端") : CWL("准备就绪")
        refreshCurrentNetwork(requestPermission: false)
    }
    private func setEditing(_ value: Bool) {
        openNetworkSwitch.isEnabled = value
        orientationControl.isEnabled = value
        resolutionControl.isEnabled = value
        aspectRatioControl.isEnabled = value
        frameRateSlider.isEnabled = true
        codecControl.isEnabled = value
        driveControl.isEnabled = value
        bluetoothSetupSwitch.isEnabled = value
        transportProbeButton.isEnabled = value
        headUnitOutput.isEnabled = value
        carLifeAddressField.isEnabled = value
    }
    @objc private func willResignActive() {
        guard running else { return }
        if keepAliveSwitch.isOn { keepAlive.start() }
        pictureInPicture.awaitAutomaticStart()
    }
    @objc private func becameActive() {
        evaluateAutoConnect()
        refreshNetworkAddresses()
        checkWiFiPresetConsistency(requestPermission: false, logResult: false)
        if !running { refreshUSBPhysicalState() }
        refreshProjectionActivity()
        runPendingProjectionCommand()
        pictureInPicture.returnedToForeground()
        receiver.setLocalVideoEnabled(true)
        if running { UIApplication.shared.isIdleTimerDisabled = true }
        resumeLocalVideo()
        pictureInPicture.contentDidChange()
        pictureInPicture.sourceMayBeReady()
        if running, keepAliveSwitch.isOn { keepAlive.start() }
        if let reason = pendingRestartReason {
            pendingRestartReason = nil
            restartCarPlay(reason: reason)
        }
    }
    @objc private func pictureInPictureTimingChanged() {
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex, forKey: "pictureInPictureTiming")
        UserDefaults.standard.set(pictureInPictureTiming.selectedSegmentIndex != 0, forKey: "pictureInPictureEnabled")
        didRequestImmediatePiP = false
        pictureInPicture.cancelPendingStart()
        updatePictureInPicturePolicy()
    }

    private func updatePictureInPicturePolicy() {
        let timing = pictureInPictureTiming.selectedSegmentIndex
        pictureInPicture.setAutomatic(running && displayedVideo && timing != 0)
        guard running, displayedVideo, timing == 2, !didRequestImmediatePiP,
              presentedViewController == nil else { return }
        didRequestImmediatePiP = true
        _ = pictureInPicture.start()
    }

    private func requestRestart(reason: String) {
        guard UIApplication.shared.applicationState == .active else {
            pendingRestartReason = reason; log(CWL("回到 DuylCarPlay 后重启：{1}", [String(describing: reason)])); return
        }
        restartCarPlay(reason: reason)
    }
    private func endProjectionRecoveryTask() {
        guard projectionRecoveryTask != .invalid else { return }
        let task = projectionRecoveryTask
        projectionRecoveryTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }
    private func autoRestartCarPlay(reason: String) {
        guard running, modeControl.selectedSegmentIndex == 1 else { return }
        if let last = lastAutoRestartAt, Date().timeIntervalSince(last) < 30 {
            guard let recovery = projectionRecoveryID else { return }
            log("[MEDIA-HEALTH] 完整重启限频，等待30秒间隔：\(reason)")
            DispatchQueue.main.asyncAfter(deadline: .now() + max(1, 30 - Date().timeIntervalSince(last))) { [weak self] in
                guard let self, self.projectionRecoveryID == recovery else { return }
                self.autoRestartCarPlay(reason: reason)
            }
            return
        }
        lastAutoRestartAt = Date()
        restartCarPlay(reason: reason, preservingBackgroundAudio: projectionRecoveryID != nil && keepAliveSwitch.isOn)
    }
    private func restartCarPlay(reason: String, preservingBackgroundAudio: Bool = false) {
        guard running, modeControl.selectedSegmentIndex == 1 else { return }
        log(CWL("自动重启 CarPlay：{1}", [String(describing: reason)]))
        updateProjectionActivity("reconnecting")
        stop(reason: "自动重启 CarPlay：" + reason,
             preservingBackgroundAudio: preservingBackgroundAudio, preservingProjectionActivity: true)
        let restartID = UUID()
        localStartupID = restartID
        statusLabel.text = CWL("正在重启 CarPlay…")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, !self.running, !self.waitingForNetwork, self.localStartupID == restartID else { return }
            self.toggleReceiver()
            if !self.running, !self.waitingForNetwork { self.endProjectionActivity() }
        }
    }

    /// The car button on the CarPlay home screen: 120 px, a white car on the app's blue.
    private static let carButtonIcon: Data? = {
        let size = CGSize(width: 120, height: 120)
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            let colors = [UIColor(red: 0.18, green: 0.55, blue: 1, alpha: 1).cgColor, UIColor(red: 0.04, green: 0.32, blue: 0.86, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
            let symbol = UIImage(systemName: "car.side.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 58, weight: .semibold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal)
            if let symbol {
                symbol.draw(in: CGRect(x: (size.width - symbol.size.width) / 2, y: (size.height - symbol.size.height) / 2,
                                       width: symbol.size.width, height: symbol.size.height))
            }
        }
        return image.pngData()
    }()
    private func resumeLocalVideo() {
        guard running else { return }
        videoSurface.resumeAfterBackground(skippedFrames: skippedLocalVideo)
        skippedLocalVideo = false
    }
    @objc private func foregrounded() {
                refreshNetworkAddresses()
        guard running else {
            if !waitingForNetwork { modeChanged() }
            return
        }
        // Light/dark changes were ignored while off screen; send the current state once.
        DispatchQueue.main.async { [weak self] in self?.applyAppearance() }
    }
    @objc private func backgrounded() {
()
                receiverBrowser.stop()
        guard running else { return }
        // willResignActive may have failed to start it (e.g. the session was busy); try once more
        // before deciding the session cannot survive in the background.
        if keepAliveSwitch.isOn, !keepAlive.isRunning, keepAlive.start() { log(CWL("后台保持在进入后台时重试成功")) }
        if canRunInBackground {
            log("[KEEPALIVE] 进入后台：监测=\(keepAlive.isRunning) 播放器=\(keepAlive.isPlaying) 画中画=\(pictureInPicture.canKeepSessionInBackground)")
        } else {
            log(CWL("App 已进入后台且没有画中画或后台保持，iOS 会挂起 App，已停止 CarPlay"))
            stop(reason: "进入后台且无画中画/后台保持")
        }
    }
    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        guard running else { return }
        let state = UIApplication.shared.applicationState
        log("iOS 内存警告 · 投屏运行中 · 前台=\(state == .active)")
    }

    @objc private func copyLog() { UIPasteboard.general.string = lines.joined(separator: "\n") }
    private func log(_ message: String) {
        log(message, completion: nil)
    }
    private func log(_ message: String, completion: (() -> Void)?) {
        let timestamp = logClock.string(from: Date())
        lines.append("\(timestamp)  \(message)"); if lines.count > 200 { lines.removeFirst(lines.count - 200) }
        if logView.window != nil {
            logView.text = lines.joined(separator: "\n")
            if !logView.text.isEmpty { logView.scrollRangeToVisible(NSRange(location: logView.text.utf16.count - 1, length: 1)) }
        }
        LocalDiagnosticLog.append("\(timestamp)  \(message)", completion: completion)
        NSLog("[CarWithin] %@", message)
    }
}

// MARK: - Settings pages

extension ReceiverViewController {
    /// Initial values and change handlers for every setting control. The controls live on the
    /// settings pages; the rest of this controller reads them directly.
    fileprivate func configureSettingsControls() {
        debugModeSwitch.isOn = LocalDiagnosticLog.isDebugModeEnabled
        debugModeSwitch.addTarget(self, action: #selector(debugModeChanged), for: .valueChanged)
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "didApplyLeftHandDefaultV2") {
            defaults.set(false, forKey: "rightHandDrive"); defaults.set(true, forKey: "didApplyLeftHandDefaultV2")
        }
        driveControl.selectedSegmentIndex = defaults.bool(forKey: "rightHandDrive") ? 1 : 0
        driveControl.addTarget(self, action: #selector(driveChanged), for: .valueChanged)
        audioRouteControl.selectedSegmentIndex = min(3, max(0, defaults.object(forKey: "duylAudioRoute") as? Int ?? 0))
        audioRouteControl.addTarget(self, action: #selector(audioRouteChanged), for: .valueChanged)
        carLifeProtocolControl.selectedSegmentIndex = min(2, max(0, defaults.integer(forKey: "duylCarLifeProtocolMode")))
        carLifeProtocolControl.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            UserDefaults.standard.set(self.carLifeProtocolControl.selectedSegmentIndex, forKey: "duylCarLifeProtocolMode")
        }, for: .valueChanged)
        carLifeCustomVersionField.text = defaults.string(forKey: "duylCarLifeCustomVersion") ?? "4.0.0"
        // 1.7.1 manual session-layer preset (see applySessionLayer);
        // 1.8.3 UI order 自动/百度/OpenXPlay/Crelay ↔ stored 3/0/1/2.
        sessionLayerControl.selectedSegmentIndex = sessionLayerUIIndex(forStored: defaults.integer(forKey: "duylSessionLayer"))
        sessionLayerControl.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.applySessionLayer(self.storedSessionLayer(forUIIndex: self.sessionLayerControl.selectedSegmentIndex))
        }, for: .valueChanged)
        carLifeCustomVersionField.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            UserDefaults.standard.set(self.carLifeCustomVersionField.text ?? "4.0.0", forKey: "duylCarLifeCustomVersion")
        }, for: .editingChanged)
        for (control, key) in [(audioRouteMusicControl, "duylAudioRouteMusic"), (audioRouteNavControl, "duylAudioRouteNav"),
                               (audioRouteSiriControl, "duylAudioRouteSiri"), (audioRouteCallControl, "duylAudioRouteCall")] {
            control.selectedSegmentIndex = min(2, max(0, defaults.object(forKey: key) as? Int ?? 0))
            control.addAction(UIAction { [weak control] _ in
                guard let control else { return }
                UserDefaults.standard.set(control.selectedSegmentIndex, forKey: key)
            }, for: .valueChanged)
        }
        orientationControl.selectedSegmentIndex = defaults.bool(forKey: "portraitDisplay") ? 1 : 0
        orientationControl.addTarget(self, action: #selector(orientationChanged), for: .valueChanged)
        resolutionControl.selectedSegmentIndex = min(ReceiverConfiguration.resolutions.count - 1, max(0,
            defaults.object(forKey: "displayResolutionIndex") as? Int ?? ReceiverConfiguration.defaultResolutionIndex))
        aspectRatioControl.selectedSegmentIndex = ReceiverConfiguration.aspectRatios.firstIndex {
            $0.title == defaults.string(forKey: "displayAspectRatio")
        }.map { $0 + 1 } ?? 0
        sizeModeControl.selectedSegmentIndex = defaults.object(forKey: "displaySizeMode") as? Int ?? 0
        let savedFPS = defaults.object(forKey: "displayMaxFPS") as? Int ?? 60
        frameRateSlider.value = Float(savedFPS < 30 ? 60 : min(60, savedFPS))
        frameRateValueLabel.text = "\(selectedFrameRate) FPS"
        frameRateSlider.addTarget(self, action: #selector(frameRateChanged), for: .valueChanged)
        codecControl.selectedSegmentIndex = ["auto": 0, "h264": 1, "h265": 2][defaults.string(forKey: "videoCodec") ?? "h264"] ?? 1
        let savedWidth = defaults.object(forKey: "widthPhysicalMM") as? Int ?? CarPlayInfo.defaultWidthPhysicalMM
        iconSizeControl.selectedSegmentIndex = ReceiverConfiguration.iconSizes.firstIndex { $0.widthMM == savedWidth } ?? 1
        autoRestartSwitch.isOn = defaults.object(forKey: "autoRestart") as? Bool ?? false
        carButtonSwitch.isOn = defaults.object(forKey: "carButton") as? Bool ?? true
        let displayControls: [UIControl] = [resolutionControl, aspectRatioControl, sizeModeControl, codecControl, iconSizeControl,
                                            autoRestartSwitch, carButtonSwitch]
        displayControls.forEach { $0.addTarget(self, action: #selector(displaySettingChanged), for: .valueChanged) }
        appearanceControl.selectedSegmentIndex = defaults.integer(forKey: "carPlayAppearance")
        appearanceControl.addTarget(self, action: #selector(appearanceChanged), for: .valueChanged)
        autoConnectSwitch.isOn = defaults.object(forKey: "duylAutoConnect") as? Bool ?? true
        autoConnectSwitch.addTarget(self, action: #selector(autoConnectChanged), for: .valueChanged)
        volumeSlider.minimumValue = 0; volumeSlider.maximumValue = 1
        volumeSlider.value = Float(min(1, max(0, defaults.object(forKey: "duylWiredVolume") as? Double ?? 1)))
        CarPlayAudio.wiredVolume = volumeSlider.value
        volumeValueLabel.text = "\(Int((volumeSlider.value * 100).rounded()))%"
        volumeSlider.addTarget(self, action: #selector(volumeChanged), for: .valueChanged)
        for (slider, key, fallback, lo, hi) in [
            (touchOffsetXSlider, "duylTouchOffsetX", 0.0, Float(-0.05), Float(0.05)),
            (touchOffsetYSlider, "duylTouchOffsetY", 0.0, Float(-0.05), Float(0.05)),
            (touchScaleSlider, "duylTouchScale", 1.0, Float(0.95), Float(1.05))] {
            slider.minimumValue = lo; slider.maximumValue = hi
            slider.value = min(hi, max(lo, Float(defaults.object(forKey: key) as? Double ?? fallback)))
            slider.addTarget(self, action: #selector(touchCalibrationChanged), for: .valueChanged)
        }
        refreshTouchCalibrationLabels()
        passwordField.isSecureTextEntry = true
        passwordField.textContentType = .password
        ipField.keyboardType = .decimalPad
        let legacyPiPEnabled = defaults.object(forKey: "pictureInPictureEnabled") as? Bool ?? true
        pictureInPictureTiming.selectedSegmentIndex = defaults.object(forKey: "pictureInPictureTiming") as? Int ?? (legacyPiPEnabled ? 1 : 0)
        pictureInPictureTiming.addTarget(self, action: #selector(pictureInPictureTimingChanged), for: .valueChanged)
        keepAliveSwitch.isOn = defaults.object(forKey: "backgroundKeepAlive") as? Bool ?? true
        keepAliveSwitch.addTarget(self, action: #selector(keepAliveChanged), for: .valueChanged)
                // DuylCarPlay 默认输出 CarLife：一次性迁移强制选中，之后用户手动改的不再覆盖。
        if !defaults.bool(forKey: "duylDefaultCarLifeWiredV1") {
            defaults.set(HeadUnitOutput.carLifeWired.rawValue, forKey: "headUnitOutputV2")
            defaults.removeObject(forKey: "importedVehiclePresetID")
            defaults.set(true, forKey: "duylDefaultCarLifeWiredV1")
        }
        let savedOutput = defaults.object(forKey: "headUnitOutputV2") as? Int
        let previousOutput = defaults.object(forKey: "headUnitOutput") as? Int
        let legacyOutput: HeadUnitOutput = .carLifeWired
        let migratedOutput = previousOutput.map { $0 == 1 ? HeadUnitOutput.carLife : .local } ?? legacyOutput
        let restoredOutput = savedOutput.flatMap(HeadUnitOutput.init(rawValue:)) ?? migratedOutput
        // Retired output IDs stay reserved so existing preferences cannot select a different vehicle.
        headUnitOutput.selectedSegmentIndex = HeadUnitOutput.menuOrder.firstIndex(of: restoredOutput) ?? HeadUnitOutput.carLifeWired.menuIndex
        headUnitOutput.addTarget(self, action: #selector(headUnitOutputChanged), for: .valueChanged)
        carLifeAddressField.text = defaults.string(forKey: "carLifeAddress")
        carLifeAddressField.keyboardType = .decimalPad
        carLifeAddressField.addTarget(self, action: #selector(saveHeadUnitOutput), for: .editingDidEnd)
        updateCarLifeStatus(CWL("等待启动 CarPlay。"))
        nameField.addTarget(self, action: #selector(receiverNameChanged), for: .editingDidEnd)
        channelField.keyboardType = .numberPad
        for field in [nameField, ssidField, passwordField, ipField, channelField,
                      carLifeAddressField, carLifeCustomVersionField] {
            field.returnKeyType = .done
            field.addTarget(field, action: #selector(UIResponder.resignFirstResponder), for: .editingDidEndOnExit)
            if field.inputAccessoryView == nil {
                let toolbar = UIToolbar()
                toolbar.items = [.flexibleSpace(), UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak field] _ in
                    field?.resignFirstResponder()
                })]
                toolbar.sizeToFit()
                field.inputAccessoryView = toolbar
            }
        }
    }

    @objc private func saveHeadUnitOutput() {
        UserDefaults.standard.set(outputMode.rawValue, forKey: "headUnitOutputV2")
        UserDefaults.standard.set(carLifeAddressField.text ?? "", forKey: "carLifeAddress")
        refreshOutputSummary()
    }
    @objc private func headUnitOutputChanged() {
        saveHeadUnitOutput()
        refreshNetworkSummary()
        refreshOutputSummary()
        updateVideoAspect()
        reloadVisibleSettings()
    }
    @objc private func audioSettingChanged() {
        UserDefaults.standard.set(selectedSoundOutput.rawValue, forKey: "soundOutput")
    }
    @objc private func receiverNameChanged() {
        guard !running else { return }
        UserDefaults.standard.set(nameField.text ?? "DuylCarPlay", forKey: "receiverName")
    }

    /// Shows settings and, when needed, takes the user to the relevant connection settings.
    func revealSettings(wifi: Bool = false, output: Bool = false, vehicle: Bool = false) {
        view.endEditing(true)
        if let navigation = settingsNavigation {
            if wifi, activeWiFiForm == nil {
                navigation.popToRootViewController(animated: false)
                navigation.pushViewController(presetsPage(), animated: false)
                navigation.pushViewController(wifiPage(), animated: true)
            }
            return
        }
        let root = rootSettingsPage()
        let navigation = UINavigationController(rootViewController: root)
        navigation.navigationBar.prefersLargeTitles = false
        root.navigationItem.rightBarButtonItem = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { [weak self] _ in
            self?.settingsNavigation?.view.endEditing(true)
            self?.settingsNavigation?.dismiss(animated: true) { self?.settingsDismissed() }
        })
        navigation.presentationController?.delegate = self
        if wifi {
            navigation.pushViewController(presetsPage(), animated: false)
            navigation.pushViewController(wifiPage(), animated: false)
        }
        if output { navigation.pushViewController(headUnitPage(), animated: false) }
        settingsNavigation = navigation
        present(navigation, animated: true)
    }

    fileprivate func settingsDismissed() {
        view.endEditing(true)
        UserDefaults.standard.set(nameField.text ?? "DuylCarPlay", forKey: "receiverName")
        saveHeadUnitOutput()
        refreshNetworkSummary(); refreshOutputSummary(); updateVideoAspect()
        updatePictureInPicturePolicy()
    }

    private var editingLockedFooter: String? { running ? CWL("CarPlay 运行中，停止后才能修改这些设置。") : nil }
    private func onOff(_ toggle: UISwitch) -> () -> String? { { toggle.isOn ? CWL("开") : CWL("关") } }
    private func page(_ title: String, _ build: @escaping () -> [SettingsSection]) -> SettingsPageController {
        SettingsPageController(title: title, build: build)
    }
    private func alert(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("好"), style: .default))
        (settingsNavigation ?? self).present(alert, animated: true)
    }

    private func aboutLinks() -> [SettingsRow] {
        [
            .externalLink(CWL("GitHub 项目"), icon: ("chevron.left.forwardslash.chevron.right", .systemIndigo)) {
                UIApplication.shared.open(Self.projectURL)
            }
        ]
    }

    private func usagePage() -> SettingsPageController {
        page(CWL("使用说明")) {
            [
                SettingsSection(CWL("1. 先连 Wi-Fi"), [
                    .guide(CWL("让 iPhone 加入行车记录仪 Wi-Fi"), icon: ("wifi", .systemBlue),
                           CWL("无线 CarPlay 会话靠这个 Wi-Fi 建立，手机同时保留移动数据。")),
                    .guide(CWL("选择同名预设"), icon: ("list.bullet", .systemBlue),
                           CWL("回到 DuylCarPlay，在「Wi-Fi 预设」选择刚连的网络。第一次用，在「Wi-Fi 预设」里添加。"))
                ]),
                SettingsSection(CWL("2. 连接车机"), [
                    .guide(CWL("CarLife 有线（USB）"), icon: ("car.fill", .systemIndigo),
                           CWL("用数据线连车机左侧 USB 口，打开车机上的百度 CarLife，再在 App 里启动 CarPlay。连接成功后 App 会提示「连接成功」。")),
                    .guide(CWL("本机预览"), icon: ("iphone", .systemTeal),
                           CWL("不连车机时在本机看 CarPlay 画面，排查问题用。"))
                ]),
                SettingsSection(CWL("3. 常见问题"), [
                    .guide(CWL("卡在正在连接"), icon: ("arrow.clockwise", .systemOrange),
                           CWL("核对 iPhone 连的 Wi-Fi 和预设是否同名，车机 CarLife 是否已打开。仍连不上，关开一次 Wi-Fi，回到 App 重新启动。")),
                    .guide(CWL("车机没有画面"), icon: ("display", .systemPurple),
                           CWL("确认 USB 插在左侧数据口、输出选的是 CarLife 有线。先结束其他投屏，再看运行日志。"))
                ])
            ]
        }
    }

    fileprivate func rootSettingsPage() -> SettingsPageController {
        page(CWL("设置")) { [unowned self] in
            [
                SettingsSection(CWL("连接"), footer: CWL("自动连接：插线稳定2秒后自动启动，手动停止后不自启。Wi-Fi预设须与手机当前Wi-Fi同名。"), [
                    .page(CWL("Wi-Fi 预设"), icon: ("wifi", .systemBlue), detail: { WiFiPresetStore.selected()?.ssid ?? CWL("未选择") }) { [unowned self] in self.presetsPage() },
                    .control(CWL("自动连接"), icon: ("bolt.fill", .systemGreen), autoConnectSwitch),
                    .control(CWL("当前输出"), icon: ("point.3.connected.trianglepath.dotted", .systemIndigo), headUnitOutput),
                    .page(CWL("输出设置"), icon: ("slider.horizontal.3", .systemGray)) { [unowned self] in self.headUnitPage() },
                ]),
                SettingsSection(CWL("显示与声音"), [
                    .page(CWL("画面"), icon: ("rectangle.on.rectangle", .systemGreen), detail: { [unowned self] in
                        self.followsCarScreen ? CWL("跟随车机") : self.resolutionControl.selectedTitle.components(separatedBy: "（").first
                    }) { [unowned self] in self.displayPage() },
                    .control(CWL("昼夜模式"), icon: ("circle.lefthalf.filled", .systemBlue), appearanceControl),
                    .page(CWL("触摸校正"), icon: ("hand.tap.fill", .systemBlue), detail: { [unowned self] in
                        (self.touchOffsetXSlider.value == 0 && self.touchOffsetYSlider.value == 0
                         && self.touchScaleSlider.value == 1) ? CWL("默认") : CWL("已校正")
                    }) { [unowned self] in self.touchCalibrationPage() },
                    .page(CWL("声音"), icon: ("speaker.wave.2.fill", .systemOrange), detail: { [unowned self] in
                        "\(Int((self.volumeSlider.value * 100).rounded()))%"
                    }) { [unowned self] in self.soundPage() },
                    .page(CWL("方向盘按键"), icon: ("steeringwheel", .systemTeal)) { [unowned self] in self.steeringPage() },
                    .control(CWL("驾驶位"), icon: ("steeringwheel", .systemTeal), driveControl),
                ]),
                SettingsSection(CWL("个性化与车辆"), [
                    .page(CWL("个性化"), icon: ("paintpalette.fill", .systemPink)) { [unowned self] in self.personalizationPage() },
                    .page(CWL("车辆名称与按钮"), icon: ("car.fill", .systemTeal)) { [unowned self] in self.vehiclePage() },
                ]),
                SettingsSection(CWL("后台与小组件"), footer: CWL("锁屏前，请在 iPhone「设置 › 通用 › CarPlay › DuylCarPlay」中打开「锁定时允许 CarPlay」。桌面小组件点按即可打开 App 启动。"), [
                    .control(CWL("锁屏与后台继续运行"), icon: ("lock.fill", .systemPurple), keepAliveSwitch),
                    .control(CWL("画中画开启时机"), icon: ("pip.fill", .systemIndigo), pictureInPictureTiming)
                ] + projectionActivitySettingsRow()),
                SettingsSection(CWL("支持"), [
                    .page(CWL("使用说明"), icon: ("book.fill", .systemOrange)) { [unowned self] in self.usagePage() },
                    .page(CWL("连接调试"), icon: ("stethoscope", .systemTeal), detail: {
                        LocalDiagnosticLog.isDebugModeEnabled ? CWL("调试模式已开启") : nil
                    }) { [unowned self] in self.diagnosticsPage() }
                ])
            ]
        }
    }

    // MARK: CarPlay 画面

    fileprivate func displayPage() -> SettingsPageController {
        page(CWL("画面")) { [unowned self] in
            var size: [SettingsRow] = [.control(CWL("画面尺寸"), icon: ("aspectratio.fill", .systemGreen), sizeModeControl)]
            size.append(.control(followsCarScreen ? CWL("最高分辨率") : CWL("分辨率"), icon: ("arrow.up.left.and.arrow.down.right", .systemGreen), resolutionControl))
            if !followsCarScreen {
                size.append(.control(CWL("画面比例"), icon: ("aspectratio", .systemGreen), aspectRatioControl))
            }
            if UIDevice.current.userInterfaceIdiom == .pad, modeControl.selectedSegmentIndex != 2 {
                size.append(.control(CWL("CarPlay 方向"), icon: ("rotate.right.fill", .systemGreen), orientationControl))
            }
            let plan = planDisplay()
            return [
                SettingsSection(footer: CWL("启动时按所选分辨率出画，上限 1920×1080。选择比例后按分辨率档位计算尺寸，短边至少 320 像素。")
                    + CWL("\n下次启动：{1}×{2} · {3} FPS · {4}", [String(describing: plan.width), String(describing: plan.height), String(describing: plan.fps), String(describing: plan.codec.displayName)]), size),
                SettingsSection(footer: CWL("有线帧率 30–60 FPS 滑动调节，实际帧率不超过车机请求值。CarLife 输出固定 H.264；H.265 只用于本机预览。"), [
                    .control(CWL("视频编码"), icon: ("film.fill", .systemGreen), codecControl),
                    frameRateSettingsRow()
                ]),
                SettingsSection(footer: CWL("画面持续卡顿时，自动以更轻的画面重启 CarPlay（先降到 30 FPS，再降到 720P），每次连接最多两次。"), [
                    .control(CWL("自动重启"), icon: ("arrow.clockwise", .systemGreen), autoRestartSwitch)
                ]),
                viewAreaSection(),
                SettingsSection(CWL("图标"), footer: CWL("图标越小，一页放下的越多。"), [
                    .control(CWL("CarPlay 图标大小"), icon: ("square.grid.2x2.fill", .systemPurple), iconSizeControl)
                ]),
                SettingsSection(footer: editingLockedFooter, [])
            ].filter { !$0.rows.isEmpty || $0.footer != nil }
        }
    }

    /// Row on the display page that opens the CarPlay area editor for the current output.
    private func viewAreaSection() -> SettingsSection {
        SettingsSection(footer: CWL("只让 CarPlay 画在输出画面的一部分，其余留黑。用于只显示画面一部分的仪表或自定义仪表布局。"), [
            .page(CWL("CarPlay 显示区域"), icon: ("rectangle.inset.filled", .systemGreen), detail: { [unowned self] in
                let plan = self.planDisplay()
                let area = DisplayViewArea.load(output: self.outputMode.rawValue, instrument: nil)
                guard !area.isFull else { return CWL("全屏") }
                let rect = area.rect(width: plan.width, height: plan.height)
                return "\(rect.width)×\(rect.height)"
            }) { [unowned self] in self.viewAreaPage() }
        ])
    }

    /// Margins of the CarPlay area inside the output frame, saved per output.
    fileprivate func viewAreaPage() -> SettingsPageController {
        let output = outputMode.rawValue
        let instrument: String? = nil
        let preview = ViewAreaPreview()
        let summary = StatusLabel()
        summary.numberOfLines = 0
        summary.font = .preferredFont(forTextStyle: .footnote)
        summary.textColor = .secondaryLabel
        return page(CWL("CarPlay 显示区域")) { [unowned self] in
            let plan = self.planDisplay()
            func refresh() {
                let rect = DisplayViewArea.load(output: output, instrument: instrument).rect(width: plan.width, height: plan.height)
                preview.update(width: plan.width, height: plan.height, area: rect)
                summary.text = CWL("输出画面 {1}×{2}；CarPlay 区域 {3}×{4}，起点 ({5}, {6})。", [
                    String(plan.width), String(plan.height), String(rect.width), String(rect.height),
                    String(rect.x), String(rect.y)])
            }
            refresh()
            let current = DisplayViewArea.load(output: output, instrument: instrument)
            func margin(_ title: String, _ side: WritableKeyPath<DisplayViewArea, Int>, limit: Int) -> SettingsRow {
                let stepper = MarginStepper(maximum: limit)
                stepper.value = current[keyPath: side]
                stepper.isEnabled = !self.running
                stepper.addAction(UIAction { _ in
                    var area = DisplayViewArea.load(output: output, instrument: instrument)
                    area[keyPath: side] = stepper.value
                    area.save(output: output, instrument: instrument)
                    refresh()
                }, for: .valueChanged)
                return .control(title, stepper)
            }
            return [
                SettingsSection(self.headUnitOutput.selectedTitle, [.view(preview), .view(summary)]),
                SettingsSection(CWL("边距"), footer: (self.editingLockedFooter.map { $0 + "\n" } ?? "")
                    + CWL("按输出画面的像素计算，每种输出分别保存，下次启动 CarPlay 时生效。区域每边至少保留 320 像素。"), [
                    margin(CWL("左"), \.left, limit: plan.width),
                    margin(CWL("右"), \.right, limit: plan.width),
                    margin(CWL("上"), \.top, limit: plan.height),
                    margin(CWL("下"), \.bottom, limit: plan.height)
                ]),
                SettingsSection([.action(CWL("恢复全屏"), icon: ("arrow.up.left.and.arrow.down.right", .systemGray)) { [unowned self] in
                    guard !self.running else { return }
                    DisplayViewArea.full.save(output: output, instrument: instrument)
                    (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload()
                }])
            ]
        }
    }

    @objc private func audioRouteChanged() {
        let route = audioRouteControl.selectedSegmentIndex
        UserDefaults.standard.set(route, forKey: "duylAudioRoute")
        let session = AVAudioSession.sharedInstance()
        switch route {
        case 2:
            try? session.overrideOutputAudioPort(.speaker)
            log(CWL("声音出口已切换：iPhone 扬声器"))
        case 1:
            try? session.overrideOutputAudioPort(.none)
            log(CWL("声音出口已切换：车机蓝牙（需已配对并选中车机蓝牙）"))
        case 3:
            try? session.overrideOutputAudioPort(.none)
            log(CWL("声音出口已选择 MyLife（有线）：声音经 USB 发给车机（下次连接生效），无需蓝牙"))
        default:
            try? session.overrideOutputAudioPort(.none)
            log(CWL("声音出口已切换：自动"))
        }
    }

    fileprivate func steeringPage() -> SettingsPageController {
        page(CWL("方向盘按键")) { [unowned self] in
            let detect = savedSwitch("duylKeyDetect") { [weak self] on in
                self?.log(on ? CWL("方向盘按键检测已开启：按方向盘按键，键码会打到运行日志") : CWL("方向盘按键检测已关闭"))
            }
            return [
                SettingsSection(footer: CWL("开启后连接车机，逐个按方向盘按键，运行日志会显示键码和名称；按键照常生效。自定义映射等实测到思域键码后再加。"), [
                    .control(CWL("按键检测"), icon: ("steeringwheel", .systemTeal), detect)
                ]),
                SettingsSection(CWL("标准映射（CarLife 码）"), [
                    .info(CWL("播放/暂停"), "79 / 85"),
                    .info(CWL("下一曲 / 上一曲"), "87 / 88"),
                    .info(CWL("语音 / Siri"), "219 / 231"),
                    .info(CWL("音量+ / 音量-"), "24 / 25"),
                    .info(CWL("接听 / 挂断"), "5 / 6"),
                    .info(CWL("主页 / 返回"), "3 / 4"),
                    .info(CWL("选择 / 确认"), "23 / 66")
                ])
            ]
        }
    }

    fileprivate func soundPage() -> SettingsPageController {
        page(CWL("声音")) { [unowned self] in
            [
                SettingsSection([
                    .page(CWL("一通电话自动检测"), icon: ("waveform.badge.mic", .systemBlue)) { [unowned self] in
                        self.callTestPage()
                    }
                ]),
                SettingsSection(footer: CWL("自动：CarLife 连接时优先有线发声，无需蓝牙。MyLife（有线）：声音经 USB 发给车机。车机蓝牙需先配对并选中车机蓝牙。改出口后下次连接生效。车机音量自动记忆，下次连接恢复。"), [
                    .control(CWL("声音出口"), icon: ("speaker.wave.2.fill", .systemOrange), audioRouteControl),
                    self.sliderRow(icon: "speaker.wave.3.fill", color: .systemOrange, title: CWL("车机音量"),
                                   slider: self.volumeSlider, value: self.volumeValueLabel),
                    .info("当前声音路由", audioRouteDescription),
                    .control("选择耳机或扬声器", icon: ("headphones", .systemOrange), audioRoutePicker)
                ]),
                SettingsSection(CWL("麦克风"), footer: CWL("语音用车机麦克风，无声自动切手机麦克风；通话用车机麦克风。关总开关后语音/通话对方听不到，下次请求生效。"), [
                    .control(CWL("麦克风总开关"), icon: ("mic.fill", .systemRed),
                             savedSwitch("duylPhoneMicrophone", defaultValue: true) { [weak self] on in
                                 self?.log(on ? CWL("麦克风已开启（下次语音请求生效）") : CWL("麦克风已关闭（下次语音请求生效）"))
                             }),
                    .info(CWL("麦克风状态"), microphoneStatusText),
                    .control(CWL("通话方案"), icon: ("phone.arrow.up.right.fill", .systemGreen),
                             savedChoice("duylCallPlan", items: [CWL("1 经典通话"), CWL("2 OpenXPlay通话")], values: [1, 2]) { [weak self] idx in
                                 self?.log(idx == 1 ? CWL("通话方案已切 2 OpenXPlay通话（下次通话生效）") : CWL("通话方案已切 1 经典通话（下次通话生效）"))
                             })
                ]),
                SettingsSection(CWL("车机电话通知"), footer: CWL("有线方案 2 根据 iOS 提供的来电、外呼、接通和结束状态通知车机。微信未上报系统通话时，仍以手机推送的声音和画面为准。"), [
                    .control(CWL("通话时通知车机"), icon: ("phone.badge.waveform.fill", .systemGreen),
                             savedSwitch("duylPhoneNotifications", defaultValue: false) { [weak self] on in
                                 self?.log("车机电话通知\(on ? "已开启" : "已关闭")，下次通话生效")
                             })
                ]),
                SettingsSection(CWL("通话下行通道"), footer: CWL("有线方案 2 自动：对方声音走 ch3，车机麦回传走 ch5；语音识别走 ch5，提示音走 ch4。手动档只改下行，挂断后再切换。"), [
                    .control(CWL("通话下行通道"), icon: ("phone.fill", .systemGreen),
                             savedChoice("duylCallDownlinkChannel", items: [CWL("自动（有线 ch3）"), CWL("ch3（媒体）"), CWL("ch4（导航语音）"), CWL("ch5（语音）")], values: [0, 3, 4, 5]) { [weak self] idx in
                                 self?.log("[CALL-RX] 通话下行已选\(["自动", "ch3", "ch4", "ch5"][idx])，下次建立音频流生效")
                             })
                ]),
                SettingsSection(CWL("按声音类型"), footer: CWL("分类型出口设置暂只保存，实际蓝牙、扬声器和有线仍由总出口决定。CarLife 的音乐、提示和通话会按音频角色分流。"), [
                    .control(CWL("音乐"), icon: ("music.note", .systemPink), audioRouteMusicControl),
                    .control(CWL("导航播报"), icon: ("location.fill", .systemBlue), audioRouteNavControl),
                    .control("Siri", icon: ("mic.fill", .systemPurple), audioRouteSiriControl),
                    .control(CWL("通话"), icon: ("phone.fill", .systemGreen), audioRouteCallControl)
                ])
            ]
        }
    }

    private func callTestManualState(_ check: CallProbeCheck) -> String {
        switch callTestManualResults[check] {
        case 1: return "已记录：正常"
        case 0: return "已记录：异常"
        default: return "未记录"
        }
    }

    private func callTestManualRows() -> [SettingsRow] {
        CallProbeCheck.allCases.flatMap { check -> [SettingsRow] in
            let detail: () -> String? = { [weak self] in self?.callTestManualState(check) }
            return [
                .action("\(check.title) · 记录正常", icon: ("checkmark.circle", .systemGreen), detail: detail) { [weak self] in
                    self?.runCallTest(.check(check, passed: true))
                },
                .action("\(check.title) · 记录异常", icon: ("xmark.circle", .systemRed), detail: detail) { [weak self] in
                    self?.runCallTest(.check(check, passed: false))
                }
            ]
        }
    }

    private func callTestPage() -> SettingsPageController {
        callTestPrompt.numberOfLines = 0
        callTestPrompt.font = .preferredFont(forTextStyle: .title3)
        callTestPrompt.adjustsFontForContentSizeCategory = true
        if callTestStep == nil, callTestReport.isEmpty, callTestObservation.isEmpty {
            let settings = UserDefaults.standard
            if !wiredAudioActive || outputMode != .carLifeWired {
                callTestPrompt.text = "先选 CarLife 有线（USB），声音出口选自动或 MyLife（有线）。"
            } else if !phoneMicrophoneEnabled || (settings.object(forKey: "duylCallPlan") as? Int ?? 2) != 2
                        || settings.integer(forKey: "duylCallDownlinkChannel") != 0 {
                callTestPrompt.text = "建议打开麦克风，选择方案 2 和自动下行（有线 ch3）。"
            } else if !carLifeConnected {
                callTestPrompt.text = "停车后，连接有线 CarLife。\n等车机显示画面，再接通微信语音。"
            } else {
                callTestPrompt.text = "正常通话即可。接通或挂断后，点「查看通话实况」。"
            }
            callTestDetail.text = "本次有线连接自动统计电话流、车机麦间断和采集包，不保存录音。查看实况不切通道、不播放提示音。"
        }
        let controller = page(CWL("一通电话自动检测")) { [unowned self] in
            var controls: [SettingsRow]
            if let step = self.callTestStep {
                controls = [
                    .action("听到车机提示音", icon: ("speaker.wave.2.fill", .systemBlue)) { [weak self] in
                        self?.runCallTest(.mark(step, .cue))
                    },
                    .action("听到对方人声", icon: ("ear.fill", .systemGreen)) { [weak self] in
                        self?.runCallTest(.mark(step, .voice))
                    },
                    .action("对方听到我的声音", icon: ("waveform.and.mic", .systemOrange)) { [weak self] in
                        self?.runCallTest(.mark(step, .uplink))
                    }
                ]
                if self.callTestWaitingForSubmit {
                    controls.append(.action("提交本组并进入下一组", icon: ("checkmark.circle.fill", .systemGreen)) { [weak self] in
                        self?.runCallTest(.submit(step))
                    })
                }
                controls.append(.action("停止检测", icon: ("stop.circle.fill", .systemRed), destructive: true) { [weak self] in
                        self?.runCallTest(.stop)
                })
            } else {
                controls = [
                    .action("查看通话实况（当前或最近一次）", icon: ("waveform", .systemGreen)) { [weak self] in
                        self?.runCallTest(.inspect)
                    },
                    .action("高级：六组对照（会切换声音）", icon: ("play.circle.fill", .systemOrange)) { [weak self] in
                        self?.runCallTest(.start)
                    }
                ]
                controls.append(.action("清空人工记录并重新测试", icon: ("arrow.counterclockwise", .systemGray)) { [weak self] in
                    self?.runCallTest(.resetChecks)
                })
                if !self.callTestReport.isEmpty || !self.callTestObservation.isEmpty {
                    controls.insert(.action("分享检测报告", icon: ("square.and.arrow.up", .systemBlue)) { [weak self] in
                        guard let self else { return }
                        let file = FileManager.default.temporaryDirectory.appendingPathComponent("DuylCarPlay-通话检测.txt")
                        do {
                            var report = self.appBuildLabel + "\n"
                            if !self.callTestObservation.isEmpty {
                                report += self.callTestObservation + "\n"
                                for check in CallProbeCheck.allCases {
                                    if let value = self.callTestManualResults[check] {
                                        report += "\(check.title)=\(value == 1 ? "正常" : "异常")\n"
                                    }
                                }
                                if !self.callTestReport.isEmpty { report += "\n以下为此前的分组报告：\n" }
                            }
                            report += self.callTestReport
                            try report.write(to: file, atomically: true, encoding: .utf8)
                            self.presentShareSheet(for: file)
                        } catch { self.alert("报告导出失败", error.localizedDescription) }
                    }, at: 0)
                }
            }
            let help: String
            if self.callTestStep == nil {
                help = "实况是点击时的统计，再点可刷新。日常使用只需查看实况。高级对照会切换开麦方式、播放提示音并等待人工提交。"
            } else if self.callTestWaitingForSubmit {
                help = "本组已结束。请按实际听感选择三项结果，再点「提交本组并进入下一组」；未提交不会进入下一组。"
            } else {
                help = "听见对应声音才点，再点一次可撤销。最后请按提示说话；本组结束后会暂停，等待你选择并提交。"
            }
            return [
                SettingsSection("现在请做", [.view(self.callTestPrompt)]),
                SettingsSection(footer: help, controls),
                SettingsSection("人工场景记录", footer: "来电、车机铃声/界面、车机接听按键、双向听感、挂断恢复、锁屏保活和完整会话均需按实测结果记录。未记录项目不会被当作正常。", self.callTestManualRows()),
                SettingsSection(self.callTestStep == nil ? "说明与结果" : "实时数据", [.note(self.callTestDetail)])
            ]
        }
        controller.onLeave = { [weak self] in self?.runCallTest(.stop) }
        return controller
    }

    private func runCallTest(_ action: CallProbeAction) {
        if case .resetChecks = action {
            callTestReport = ""
            callTestObservation = ""
            callTestManualResults.removeAll()
            (settingsNavigation?.topViewController as? SettingsPageController)?.reload()
        }
        receiver.callTest(action) { [weak self] status in
            guard let self else { return }
            let hadReport = !self.callTestReport.isEmpty || !self.callTestObservation.isEmpty
            let changed = self.callTestStep != status.step
            let waitingChanged = self.callTestWaitingForSubmit != status.waitingForSubmit
            let manual = status.manualChecks.reduce(into: [CallProbeCheck: Int]()) { result, item in
                if let check = CallProbeCheck(rawValue: item.key) { result[check] = item.value ? 1 : 0 }
            }
            let preserveManual = status.step == nil && status.report.isEmpty && manual.isEmpty
            let manualChanged = !preserveManual && self.callTestManualResults != manual
            self.callTestStep = status.step
            self.callTestWaitingForSubmit = status.waitingForSubmit
            if !preserveManual { self.callTestManualResults = manual }
            self.callTestPrompt.text = status.prompt
            self.callTestDetail.text = status.detail
            if !status.observation.isEmpty {
                let route = AVAudioSession.sharedInstance().currentRoute
                let ports = "本 App 输入=\(route.inputs.map { $0.portType.rawValue }) 输出=\(route.outputs.map { $0.portType.rawValue })"
                self.log("[通话检测] \(self.appBuildLabel) \(ports)")
                self.callTestObservation = status.observation + "\n" + ports
            } else if status.step != nil { self.callTestObservation = "" }
            if !status.report.isEmpty { self.callTestReport = status.report }
            else if status.step != nil { self.callTestReport = "" }
            let hasReport = !self.callTestReport.isEmpty || !self.callTestObservation.isEmpty
            if changed || waitingChanged || manualChanged || hadReport != hasReport { (self.settingsNavigation?.topViewController as? SettingsPageController)?.reload() }
        }
    }

    /// 1.10.0: one-tap local microphone auto test page.
    fileprivate func micAutoTestPage() -> SettingsPageController {
        let label = UILabel()
        label.numberOfLines = 0
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.text = CWL("逐组合各采集约 3 秒（车机麦→手机麦各因素组合），测真实包数、峰值电平与输入路由，不依赖微信/CarPlay 上行。车机麦组合需已连接车机，未连接明示跳过。点开始后按提示对着手机/车机说话。")
        return page(CWL("麦克风自动测试")) { [unowned self] in
            [
                SettingsSection(footer: CWL("通过判据：真实包≥25 且峰值电平≥256/32768。测完汇总推荐组合，可一键设为上次成功/默认，下次语音请求优先用它。"), [
                    .note(label),
                    .action(CWL("开始自动测试"), icon: ("play.circle.fill", .systemGreen)) { [weak self] in
                        guard let self else { return }
                        self.refreshUSBPhysicalState()
                        let tester = MicAutoTester()
                        self.micTester = tester
                        self.micTestRecommended = nil
                        tester.onLog = { [weak self] message in self?.log(message) }
                        tester.onUpdate = { text in label.text = text }
                        tester.onFinish = { [weak self] _, recommended in
                            self?.micTestRecommended = recommended
                        }
                        tester.start(carConnected: self.usbLinkConnected)
                    },
                    .action(CWL("取消测试"), icon: ("stop.circle.fill", .systemRed)) { [weak self] in
                        self?.micTester?.cancel()
                    },
                    .action(CWL("设为上次成功/默认（推荐组合）"), icon: ("checkmark.circle.fill", .systemTeal)) { [weak self] in
                        guard let self else { return }
                        guard let recommended = self.micTestRecommended else {
                            label.text = CWL("暂无推荐组合：先完成自动测试且至少一个组合通过。")
                            return
                        }
                        UserDefaults.standard.set(recommended.id, forKey: "duylMicLastGood")
                        UserDefaults.standard.set(0, forKey: "duylMicSource")
                        self.log(CWL("麦克风推荐组合已设为上次成功/默认：「{1}」", [recommended.label]))
                        label.text = CWL("已设为上次成功/默认：「{1}」，下次语音请求优先用它。", [recommended.label])
                    }
                ])
            ]
        }
    }

    private var micLastGoodText: String {
        let labels = ["车机麦克风", "手机麦 default+内置", "手机麦 voiceChat+内置"]
        guard let id = UserDefaults.standard.object(forKey: "duylMicLastGood") as? Int, labels.indices.contains(id) else {
            return CWL("暂无（自动测试命中后记录）")
        }
        return labels[id]
    }

    private func savedChoice(_ key: String, items: [String], values: [Int]? = nil, changed: @escaping (Int) -> Void) -> ChoiceMenu {
        let control = ChoiceMenu(items: items)
        let saved = UserDefaults.standard.object(forKey: key) as? Int ?? (values?.first ?? 0)
        control.selectedSegmentIndex = values?.firstIndex(of: saved) ?? min(max(0, saved), items.count - 1)
        control.addAction(UIAction { [weak control] _ in
            guard let control else { return }
            let value = values?[control.selectedSegmentIndex] ?? control.selectedSegmentIndex
            UserDefaults.standard.set(value, forKey: key)
            changed(control.selectedSegmentIndex)
        }, for: .valueChanged)
        return control
    }

    private func savedSwitch(_ key: String, defaultValue: Bool = false, changed: @escaping (Bool) -> Void) -> UISwitch {
        let control = UISwitch()
        control.isOn = UserDefaults.standard.object(forKey: key) as? Bool ?? defaultValue
        control.addAction(UIAction { [weak control] _ in
            guard let control else { return }
            UserDefaults.standard.set(control.isOn, forKey: key)
            changed(control.isOn)
        }, for: .valueChanged)
        return control
    }

    private func projectionActivitySettingsRow() -> [SettingsRow] {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        if #available(iOS 16.2, *) {
            return [.page(CWL("小组件与实时活动"), icon: ("capsule.fill", .systemIndigo)) { [unowned self] in
                self.projectionActivitySettingsPage()
            }]
        }
        #endif
        return []
    }

    private func projectionActivitySettingsPage() -> SettingsPageController {
        page(CWL("小组件与实时活动")) { [unowned self] in
            let enabled = savedSwitch(projectionActivityEnabledKey, defaultValue: projectionActivityDefaultEnabled) { [weak self] active in
                guard let self else { return }
                if active { self.refreshProjectionActivity(force: true) }
                else { self.endProjectionActivity(clearPhase: false) }
            }
            return [
                SettingsSection([
                    .control(CWL("显示实时活动"), icon: ("capsule.fill", .systemIndigo), enabled)
                ])
            ]
        }
    }

    fileprivate func vehiclePage() -> SettingsPageController {
        page(CWL("车辆名称与按钮")) { [unowned self] in
            var sections: [SettingsSection] = []
            if modeControl.selectedSegmentIndex != 2 {
                sections.append(SettingsSection(footer: CWL("车辆名称显示在 iPhone 的 CarPlay 车辆列表中。"), [
                    .field(CWL("车辆名称"), nameField, placeholder: "DuylCarPlay")
                ]))
            }
            var button: [SettingsRow] = [.control(CWL("显示车辆按钮"), icon: ("car.side.fill", .systemTeal), carButtonSwitch)]
            if let data = customVehicleIcon ?? Self.carButtonIcon, let image = UIImage(data: data) {
                let thumbnail = UIImageView(image: image)
                thumbnail.layer.cornerRadius = 8
                thumbnail.clipsToBounds = true
                thumbnail.widthAnchor.constraint(equalToConstant: 36).isActive = true
                thumbnail.heightAnchor.constraint(equalToConstant: 36).isActive = true
                let preview = UILabel()
                preview.text = customVehicleIcon == nil ? CWL("当前图标 · 默认") : CWL("当前图标 · 自选图片")
                preview.font = .preferredFont(forTextStyle: .body)
                let row = UIStackView(arrangedSubviews: [thumbnail, preview])
                row.spacing = 12; row.alignment = .center
                button.append(.view(row))
            }
            if importingVehicleIcon {
                button.append(.info(CWL("正在读取照片…"), ""))
            } else if !running {
                button.append(.action(CWL("从照片选择图标"), icon: ("photo", .systemBlue)) { [unowned self] in
                    self.pickVehicleIcon()
                })
                if customVehicleIcon != nil {
                    button.append(.action(CWL("恢复默认图标")) { [unowned self] in
                        UserDefaults.standard.removeObject(forKey: Self.customVehicleIconKey)
                        self.reloadVisibleSettings()
                    })
                }
            }
            let footer = running ? CWL("停止 CarPlay 后可更换图标。") : CWL("图片会居中裁成正方形，下次启动 CarPlay 时生效。")
            sections.append(SettingsSection(CWL("CarPlay 车辆按钮"), footer: footer, button))
            return sections
        }
    }


    // MARK: 个性化（壁纸 / 风格 / 状态栏）

    private func loadWallpaper() {
        if let data = try? Data(contentsOf: wallpaperURL), let image = UIImage(data: data) {
            wallpaperImageView.image = image
        } else {
            wallpaperImageView.image = nil
        }
        applyPersonalization()
    }

    private func applyPersonalization() {
        let accent = accentColor
        view.backgroundColor = styleBackground
        heroIconView?.tintColor = accent
        // 状态横幅配色跟随警示状态，换风格不冲掉断开橙色。
        applyStatusTone(warning: statusWarning)
        startButton.configuration?.baseBackgroundColor = accent
        navigationController?.navigationBar.tintColor = accent
        let dim = UserDefaults.standard.object(forKey: Self.wallpaperDimKey) as? Double ?? 0.55
        wallpaperDimView.alpha = hasWallpaper ? CGFloat(dim) : 0
        wallpaperImageView.isHidden = !hasWallpaper
        heroCard?.backgroundColor = UIColor(red: 0.08, green: 0.11, blue: 0.14, alpha: hasWallpaper ? 0.72 : 1)
        setNeedsStatusBarAppearanceUpdate()
    }

    private func personalizationPage() -> SettingsPageController {
        page(CWL("个性化")) { [unowned self] in
            styleControl.selectedSegmentIndex = stylePreset
            styleControl.removeTarget(self, action: #selector(styleChanged), for: .valueChanged)
            styleControl.addTarget(self, action: #selector(styleChanged), for: .valueChanged)
            statusBarStyleControl.selectedSegmentIndex = min(2, max(0, UserDefaults.standard.integer(forKey: Self.statusBarStyleKey)))
            statusBarStyleControl.removeTarget(self, action: #selector(statusBarStyleChanged), for: .valueChanged)
            statusBarStyleControl.addTarget(self, action: #selector(statusBarStyleChanged), for: .valueChanged)
            wallpaperDimSlider.minimumValue = 0
            wallpaperDimSlider.maximumValue = 0.85
            wallpaperDimSlider.value = Float(UserDefaults.standard.object(forKey: Self.wallpaperDimKey) as? Double ?? 0.55)
            wallpaperDimSlider.removeTarget(self, action: #selector(wallpaperDimChanged), for: .valueChanged)
            wallpaperDimSlider.addTarget(self, action: #selector(wallpaperDimChanged), for: .valueChanged)
            wallpaperDimLabel.text = "\(Int(wallpaperDimSlider.value * 100))%"
            wallpaperDimLabel.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
            wallpaperDimLabel.textColor = .secondaryLabel
            if wallpaperDimLabel.constraints.isEmpty {
                wallpaperDimLabel.widthAnchor.constraint(equalToConstant: 52).isActive = true
            }
            let dimTitle = UILabel(); dimTitle.text = CWL("壁纸遮罩")
            dimTitle.setContentHuggingPriority(.required, for: .horizontal)
            wallpaperDimSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
            wallpaperDimSlider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let dimRow = UIStackView(arrangedSubviews: [dimTitle, wallpaperDimSlider, wallpaperDimLabel])
            dimRow.axis = .horizontal; dimRow.spacing = 12; dimRow.alignment = .center
            var wallpaperRows: [SettingsRow] = [
                .action(hasWallpaper ? CWL("更换壁纸") : CWL("选择壁纸"), icon: ("photo.fill", .systemPink)) { [unowned self] in self.pickWallpaper() }
            ]
            if hasWallpaper {
                wallpaperRows.append(.action(CWL("清除壁纸"), icon: ("trash.fill", .systemRed), destructive: true) { [unowned self] in
                    try? FileManager.default.removeItem(at: self.wallpaperURL)
                    self.loadWallpaper()
                    self.reloadVisibleSettings()
                })
                wallpaperRows.append(.view(dimRow))
            }
            return [
                SettingsSection(CWL("壁纸"), footer: CWL("壁纸显示在 App 主界面背景，遮罩保证文字可读。"), wallpaperRows),
                SettingsSection(CWL("图标与界面风格"), footer: CWL("风格改变主界面强调色与按钮配色。桌面图标暂无备选图标包，换图标需后续版本内置。"), [
                    .control(CWL("风格"), icon: ("paintpalette.fill", .systemPink), styleControl)
                ]),
                SettingsSection(CWL("状态栏"), footer: CWL("此处为 App 内状态栏。车机 CarPlay 状态栏由 iOS 系统绘制，本 App 无法修改。"), [
                    .control(CWL("状态栏样式"), icon: ("rectangle.topthird.inset.filled", .systemIndigo), statusBarStyleControl)
                ])
            ]
        }
    }

    @objc private func styleChanged() {
        UserDefaults.standard.set(styleControl.selectedSegmentIndex, forKey: Self.styleKey)
        applyPersonalization()
    }
    @objc private func statusBarStyleChanged() {
        UserDefaults.standard.set(statusBarStyleControl.selectedSegmentIndex, forKey: Self.statusBarStyleKey)
        setNeedsStatusBarAppearanceUpdate()
    }
    @objc private func wallpaperDimChanged() {
        UserDefaults.standard.set(Double(wallpaperDimSlider.value), forKey: Self.wallpaperDimKey)
        wallpaperDimLabel.text = "\(Int(wallpaperDimSlider.value * 100))%"
        applyPersonalization()
    }

    private func pickWallpaper() {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        pickingWallpaper = true
        (settingsNavigation ?? self).present(picker, animated: true)
    }

    private func importWallpaper(from provider: NSItemProvider, typeIdentifier: String) {
        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { [weak self] url, _ in
            let jpeg = url.flatMap(Self.wallpaperJPEG(at:))
            DispatchQueue.main.async {
                guard let self else { return }
                guard let jpeg else {
                    self.alert(CWL("无法读取图片"), CWL("请选择另一张照片再试。"))
                    return
                }
                try? jpeg.write(to: self.wallpaperURL, options: .atomic)
                self.loadWallpaper()
                self.reloadVisibleSettings()
            }
        }
    }

    private static func wallpaperJPEG(at url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1600,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.85)
    }

    private func pickVehicleIcon() {
        guard !running, !importingVehicleIcon else { return }
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        (settingsNavigation ?? self).present(picker, animated: true)
    }

    private static func vehicleIconPNG(at url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 512,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        let size = CGSize(width: 120, height: 120)
        let image = UIImage(cgImage: thumbnail)
        let scale = max(size.width / image.size.width, size.height / image.size.height)
        let width = image.size.width * scale
        let height = image.size.height * scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { _ in
            image.draw(in: CGRect(x: (size.width - width) / 2, y: (size.height - height) / 2, width: width, height: height))
        }
    }

    // MARK: Wi-Fi

    fileprivate func wifiPage() -> SettingsPageController { wifiForm(adding: false) }

    private func wifiForm(adding: Bool) -> SettingsPageController {
        let editable = !running && !waitingForNetwork
        let form = UUID()
        let previous = (ssidField.text, passwordField.text, channelField.text,
                        openNetworkSwitch.isOn, passwordLoadedForSSID, passwordStatus.text)
        let isAdding = adding && editable
        if isAdding {
            ssidField.text = ""; passwordField.text = ""; channelField.text = String(WiFiPresetStore.defaultChannel); wifiBandControl.selectedSegmentIndex = 0
            openNetworkSwitch.isOn = false; passwordLoadedForSSID = nil; passwordStatus.text = nil
        }
        wifiBandControl.selectedSegmentIndex = WiFiPresetStore.bandIndex(forChannel: UInt8(channelField.text ?? "") ?? WiFiPresetStore.defaultChannel)
        activeWiFiForm = form
        let title = isAdding ? CWL("添加 Wi-Fi") : editable ? CWL("编辑 Wi-Fi") : CWL("Wi-Fi 预设")
        let controller = page(title) { [unowned self] in
            var current: [SettingsRow] = []
            if canDetectWiFiName && editable {
                current.append(.action(CWL("读取当前 Wi-Fi"), icon: ("antenna.radiowaves.left.and.right", .systemBlue)) { [unowned self] in
                    guard !self.running else { return }
                    self.detectNetwork()
                })
            }
            var fields: [SettingsRow] = []
            if modeControl.selectedSegmentIndex == 0 {
                fields.append(.field(CWL("本机 IP 地址"), ipField))
            }
            fields += [
                .field(CWL("Wi-Fi 名称"), ssidField),
                .field(CWL("密码"), passwordField, placeholder: CWL("开放网络留空")),
                .control(CWL("开放网络（无密码）"), openNetworkSwitch),
                .control(CWL("频段"), wifiBandControl),
                .field(CWL("兼容信道"), channelField, placeholder: "6")
            ]
            current.append(.note(wifiCheckSettingsLabel))
            current.append(.action(CWL("验证当前 Wi-Fi 与预设"), icon: ("checkmark.shield", .systemOrange)) { [unowned self] in
                self.checkWiFiPresetConsistency(requestPermission: true, logResult: true)
            })
            var sections: [SettingsSection] = []
            sections.append(SettingsSection(current))
            sections.append(SettingsSection(footer: editingLockedFooter ?? CWL("返回自动保存。同名网络会更新原预设；记录仪热点一般是 2.4 GHz（信道 6）。"), fields))
            if editable, passwordStatus.text?.isEmpty == false { sections.append(SettingsSection([.note(passwordStatus)])) }
            return sections
        }
        controller.onLeave = { [weak self] in
            guard let self, self.activeWiFiForm == form else { return }
            self.activeWiFiForm = nil
            self.awaitingNetworkPermission = false
            guard editable, !self.running, !self.waitingForNetwork else { return }
            let hasName = !(self.ssidField.text ?? "").isEmpty
            if hasName, self.saveCurrentWiFiPreset() {
                self.refreshNetworkSummary()
                if WiFiCredentials.isTemporary(for: self.ssidField.text ?? "") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                        self?.alert(CWL("Wi-Fi 密码仅本次使用"), WiFiCredentials.temporaryNotice)
                    }
                }
                return
            }
            let reason = hasName ? self.passwordStatus.text : nil
            (self.ssidField.text, self.passwordField.text, self.channelField.text,
             self.openNetworkSwitch.isOn, self.passwordLoadedForSSID, self.passwordStatus.text) = previous
            self.refreshNetworkSummary()
            if let reason {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.alert(CWL("Wi-Fi 未保存"), reason)
                }
            }
        }
        return controller
    }

    /// Select, edit or remove a saved Wi-Fi preset. Wi-Fi 与网络的添加/验证
    /// 入口也合并在本页（根设置只保留「Wi-Fi 预设」一个入口）。
    fileprivate func presetsPage() -> SettingsPageController {
        page(CWL("Wi-Fi 预设")) { [unowned self] in
            let presets = WiFiPresetStore.presets()
            let editable = !running && !waitingForNetwork
            let checkSection = SettingsSection([
                .note(wifiCheckSettingsLabel),
                .action(CWL("验证当前 Wi-Fi 与预设"), icon: ("checkmark.shield", .systemOrange)) { [unowned self] in
                    self.checkWiFiPresetConsistency(requestPermission: true, logResult: true)
                }
            ])
            guard !presets.isEmpty else {
                return [SettingsSection(footer: editable ? CWL("添加预设后，切换网络时可直接选用。") : editingLockedFooter, editable ? [
                    .page(CWL("添加 Wi-Fi"), icon: ("plus", .systemBlue)) { [unowned self] in self.wifiForm(adding: true) }
                ] : []), checkSection]
            }
            let rows = presets.map { preset in
                var row = SettingsRow.action(preset.ssid) { [unowned self] in if editable { self.applyWiFiPreset(preset) } }
                if preset.isOpen { row.subtitle = { CWL("开放网络") } }
                row.checked = { WiFiPresetStore.selected()?.ssid == preset.ssid }
                row.onDelete = { [unowned self] in
                    guard !self.running else { return }
                    do { try WiFiCredentials.forget(preset.ssid) }
                    catch { self.alert(CWL("删除失败"), CWL("无法删除保存的密码，请重试。")); return }
                    WiFiPresetStore.remove(preset.ssid)
                    if self.ssidField.text == preset.ssid {
                        if let next = WiFiPresetStore.selected() { self.applyWiFiPreset(next) }
                        else {
                            self.ssidField.text = ""; self.passwordField.text = ""
                            self.passwordLoadedForSSID = nil; self.openNetworkSwitch.isOn = false
                            self.refreshNetworkSummary()
                        }
                    }
                }
                if !editable { row.onDelete = nil }
                return row
            }
            var sections = [SettingsSection(footer: editable ? CWL("轻点选用，左滑后确认删除。") : editingLockedFooter, rows)]
            if editable {
                sections.append(SettingsSection([
                    .page(CWL("添加 Wi-Fi"), icon: ("plus", .systemBlue)) { [unowned self] in self.wifiForm(adding: true) },
                    .page(CWL("编辑当前预设"), icon: ("pencil", .systemBlue)) { [unowned self] in self.wifiPage() }
                ]))
            }
            sections.append(checkSection)
            return sections
        }
    }

    // MARK: 输出方式

    fileprivate func headUnitPage() -> SettingsPageController {
        page(CWL("输出设置")) { [unowned self] in
            headUnitConnectionSections()
        }
    }

    private func headUnitConnectionSections() -> [SettingsSection] {
        switch outputMode {
        case .carLifeWired, .carLife:
            return carLifeOutputSections()
        case .local:
            return [
                SettingsSection(CWL("本机预览"), footer: CWL("不连车机，在本机显示 CarPlay 画面，用于排查问题。"), [
                    .note(carLifeStatus)
                ])
            ]
        }
    }

    private func applySessionLayer(_ layer: Int) {
        let d = UserDefaults.standard
        cancelAutoLayerState()
        d.set(layer, forKey: "duylSessionLayer")
        if layer == 3 {
            // 自动：底层因素先按上次成功层（无则百度）摆好，启动后
            // 连不了由自动会话层状态机逐层切换（存储值保持 3）。
            let lastGood = d.object(forKey: "duylSessionLayerLastGood") as? Int
            let first = lastGood.flatMap { (0...2).contains($0) ? $0 : nil } ?? 0
            applyConcreteSessionLayerFactors(first)
            log(CWL("会话层已切换：自动（连不了自动切下一层，从 {1} 开始，重启生效）",
                    [sessionLayerName(first)]))
        } else {
            applyConcreteSessionLayerFactors(layer)
            log(CWL("会话层已切换：{1}（识别/调度重启生效）",
                    [sessionLayerName(layer)]))
        }
    }

    private func carLifeOutputSections() -> [SettingsSection] {
        if outputMode == .carLifeWired {
            return [
                SettingsSection(CWL("CarLife 有线（USB）"), footer: CWL("思域默认：手机连行车记录仪 Wi-Fi 开 CarPlay 会话，数据走 USB 直连车机左前口，车机打开百度 CarLife。声音走 iPhone 与车机的蓝牙。车机协议自动=跟随车机声明；连不上时试 MyLife 4.x。默认自动会话层：连不了自动切下一层（OpenXPlay→百度→Crelay，上次成功层优先），可直接连接。"), [
                    .control(CWL("车机协议"), icon: ("car.rear.fill", .systemGreen), carLifeProtocolControl),
                    .field(CWL("自定义 MyLife 版本"), carLifeCustomVersionField, placeholder: "4.0.0"),
                    .control(CWL("会话层（自动=连不了自动切换，重启生效）"), icon: ("person.3.fill", .systemTeal), sessionLayerControl),
                    .note(carLifeStatus)
                ])
            ]
        }
        return [
            SettingsSection(CWL("CarLife 无线（实验）"), footer: CWL("车机与 iPhone 连同一个 Wi-Fi，打开车机上的 CarLife 后启动 CarPlay。使用 H.264，最高 1080p。"), [
                .field(CWL("车机 IP 地址"), carLifeAddressField, placeholder: CWL("留空自动发现"))
            ]),
            SettingsSection(CWL("连接状态"), footer: CWL("CarLife 传输画面和触控，声音走 iPhone 与车机的蓝牙。"), [.note(carLifeStatus)])
        ]
    }

    fileprivate func logPage() -> SettingsPageController {
        let controller = page(CWL("日志")) { [unowned self] in
            let debugEnabled = LocalDiagnosticLog.isDebugModeEnabled
            let footer = debugEnabled
                ? CWL("最近 200 条。调试模式已开启，可以查看和分享已存储的日志。")
                : CWL("最近 200 条。调试模式已关闭，调试日志仍可导出。")
            return [
                SettingsSection(footer: footer, [.view(logView)]),
                SettingsSection([
                    .action(CWL("复制日志"), icon: ("doc.on.doc.fill", .systemBlue)) { [unowned self] in
                        self.copyLog(); self.alert(CWL("已复制"), CWL("日志已复制到剪贴板。"))
                    },
                    .action(CWL("导出调试日志"), icon: ("square.and.arrow.up", .systemBlue)) { [unowned self] in
                        self.exportOrShareSessionLogs()
                    },
                    .page(CWL("调试模式"), icon: ("ant.fill", .systemOrange), detail: {
                        LocalDiagnosticLog.isDebugModeEnabled ? CWL("已开启") : CWL("已关闭")
                    }) { [unowned self] in
                        self.debugModePage()
                    }
                ])
            ]
        }
        logView.constraints.filter { $0.firstAttribute == .height }.forEach { $0.constant = 380 }
        controller.onAppear = { [unowned self] in
            self.logView.text = self.lines.joined(separator: "\n")
            if !self.logView.text.isEmpty { self.logView.scrollRangeToVisible(NSRange(location: self.logView.text.utf16.count - 1, length: 1)) }
        }
        return controller
    }

    fileprivate func debugModePage() -> SettingsPageController {
        page(CWL("调试模式")) { [unowned self] in
            let sizeDetail: () -> String? = {
                DiagnosticLogStore.formatByteCount(LocalDiagnosticLog.storageSummary().totalBytes)
            }
            let fileDetail: () -> String? = {
                let count = LocalDiagnosticLog.storageSummary().fileCount
                return count > 0 ? CWL("{1} 个文件", [String(count)]) : CWL("暂无文件")
            }
            return [
                SettingsSection(
                    footer: CWL("开启后最多保留 4 天的日志，每天最多 4 MB，达到上限时保留较新的记录。关闭后继续保留简短的调试日志。"),
                    [
                        .control(CWL("调试模式"), icon: ("ant.fill", .systemOrange), self.debugModeSwitch)
                    ]
                ),
                SettingsSection(
                    CWL("日志存储"),
                    footer: CWL("清理将删除已保留在存储中的全部日志文件。"),
                    [
                        SettingsRow(title: CWL("日志存储占用"), detail: sizeDetail, kind: .info),
                        .page(CWL("查看日志"), icon: ("doc.text.magnifyingglass", .systemBlue), detail: fileDetail) {
                            DebugLogViewerController()
                        },
                        .action(CWL("分享日志"), icon: ("square.and.arrow.up", .systemBlue)) { [unowned self] in
                            self.shareStoredLogs()
                        },
                        .action(CWL("一键清理日志"), icon: ("trash.fill", .systemRed), destructive: true) { [unowned self] in
                            self.clearStoredLogs()
                        }
                    ]
                )
            ]
        }
    }

    @objc private func debugModeChanged() {
        let enabled = debugModeSwitch.isOn
        LocalDiagnosticLog.isDebugModeEnabled = enabled
        if enabled {
            log(CWL("调试模式已开启，正在保留更多调试日志")) { [weak self] in
                (self?.settingsNavigation?.topViewController as? SettingsPageController)?.refreshDetails()
            }
        } else {
            log(CWL("调试模式已关闭，继续保留简短的调试日志"))
            (settingsNavigation?.topViewController as? SettingsPageController)?.refreshDetails()
        }
    }

    private func shareStoredLogs() {
        LocalDiagnosticLog.export { [weak self] url in
            guard let self else { return }
            guard let url else {
                self.alert(CWL("暂无已存储的日志"), CWL("请先开启「调试模式」并运行后再分享，或在「日志」页面复制当前会话日志。"))
                return
            }
            self.presentShareSheet(for: url)
        }
    }

    private func exportOrShareSessionLogs() {
        shareExportedSessionLogs()
    }

    private func shareExportedSessionLogs() {
        LocalDiagnosticLog.export { [weak self] url in
            guard let self else { return }
            if let url {
                self.presentShareSheet(for: url)
                return
            }
            LocalDiagnosticLog.exportTransientLines(self.lines) { [weak self] transientURL in
                guard let self else { return }
                guard let transientURL else {
                    self.alert(CWL("暂无日志"), CWL("当前没有可导出的日志。"))
                    return
                }
                self.presentShareSheet(for: transientURL)
            }
        }
    }

    private func presentShareSheet(for url: URL) {
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        var presenter: UIViewController = self
        while let next = presenter.presentedViewController { presenter = next }
        sheet.popoverPresentationController?.sourceView = presenter.view
        sheet.popoverPresentationController?.sourceRect = CGRect(
            x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1
        )
        presenter.present(sheet, animated: true)
    }

    private func clearStoredLogs() {
        LocalDiagnosticLog.clear { [weak self] in
            guard let self else { return }
            self.reloadVisibleSettings()
            self.alert(CWL("已清理"), CWL("已清空全部存储日志。"))
        }
    }

    private func experimentSections() -> [SettingsSection] {
        var sections = [SettingsSection(CWL("实验"), [
            .action(CWL("测试本机传输能力"), icon: ("checkmark.shield.fill", .systemPink), detail: { [unowned self] in self.statusLabel.text }) { [unowned self] in
                self.testSameDeviceTransport()
            }
        ])]
        if UIDevice.current.userInterfaceIdiom == .pad {
            sections.append(SettingsSection(CWL("iPad 模式"), footer: CWL("接收其他 iPhone 的 CarPlay，或把这台设备的 CarPlay 投送到另一台 iPad。"), [.view(modeControl)]))
            if modeControl.selectedSegmentIndex == 0 {
                sections.append(SettingsSection(footer: CWL("用蓝牙通知 iPhone 连接这块接收屏。"), [
                    .control(CWL("蓝牙引导"), icon: ("dot.radiowaves.right", .systemBlue), bluetoothSetupSwitch)
                ]))
            }
        }
        return sections
    }

    private func diagnosticsSection() -> SettingsSection {
        var system = utsname(); uname(&system)
        let model = withUnsafeBytes(of: &system.machine) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        var rows: [SettingsRow] = [
            .page(CWL("调试模式"), icon: ("ant.fill", .systemOrange), detail: {
                let summary = LocalDiagnosticLog.storageSummary()
                let state = LocalDiagnosticLog.isDebugModeEnabled ? CWL("已开启") : CWL("已关闭")
                if summary.totalBytes > 0 {
                    return "\(state) · \(DiagnosticLogStore.formatByteCount(summary.totalBytes))"
                }
                return state
            }) { [unowned self] in self.debugModePage() },
            .page(CWL("日志"), icon: ("doc.text.fill", .systemGray)) { [unowned self] in self.logPage() }
        ]
        rows += [
            .info(CWL("USB 车机"), usbLinkConnected ? (usbAccessoryName ?? CWL("已连接")) : CWL("未连接")),
            .info("Wi-Fi", wifiLinkLabel.text ?? CWL("检测中…")),
            .info(CWL("CarPlay"), carLifeConnected ? CWL("已连接，车机显示中") : (running ? CWL("连接中") : CWL("未启动"))),
            .info(CWL("自动连接"), (UserDefaults.standard.object(forKey: "duylAutoConnect") as? Bool ?? true) ? CWL("已开启") : CWL("已关闭")),
            .info(CWL("车机音量"), "\(Int((volumeSlider.value * 100).rounded()))%"),
            .info(CWL("麦克风"), microphoneStatusText),
            .info(CWL("设备"), "\(model) · iOS \(UIDevice.current.systemVersion)"),
        ]
        return SettingsSection(CWL("调试信息"), rows)
    }

    private func diagnosticsPage() -> SettingsPageController {
        page(CWL("连接调试")) { [unowned self] in
            experimentSections() + [diagnosticsSection()]
        }
    }

    fileprivate func aboutPage() -> SettingsPageController {
        page(CWL("关于")) { [unowned self] in
            [
                SettingsSection([.view(self.aboutIdentityCard())]),
                SettingsSection(footer: CWL("麦克风/定位/本地网络权限首次启动时请求；拒绝后在此跳转系统设置开启。"), [
                    .action(CWL("打开系统设置（权限）"), icon: ("gearshape.fill", .systemGray)) {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                ]),
                SettingsSection(footer: "Copyright © 2026 xmz28", self.aboutLinks())
            ]
        }
    }

    private func aboutIdentityCard() -> UIView {
        let info = Bundle.main.infoDictionary ?? [:]
        let primaryIcon = (info["CFBundleIcons"] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any]
        let iconName = (primaryIcon?["CFBundleIconFiles"] as? [String])?.first
        let image = iconName.flatMap { UIImage(named: $0) } ?? Self.carButtonIcon.flatMap { UIImage(data: $0) }
        let icon = UIImageView(image: image)
        icon.contentMode = .scaleAspectFit
        icon.layer.cornerRadius = 17
        icon.layer.cornerCurve = .continuous
        icon.clipsToBounds = true
        icon.isAccessibilityElement = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 76),
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor)
        ])
        let name = UILabel()
        name.text = "DuylCarPlay"
        name.font = .preferredFont(forTextStyle: .title2)
        name.adjustsFontForContentSizeCategory = true
        name.accessibilityTraits.insert(.header)
        let version = UILabel()
        version.text = CWL("版本 {1}（{2}）", [String(describing: info["CFBundleShortVersionString"] as? String ?? "-"), String(describing: info["CFBundleVersion"] as? String ?? "-")])
        version.font = .preferredFont(forTextStyle: .subheadline)
        version.textColor = .secondaryLabel
        version.adjustsFontForContentSizeCategory = true
        let introduction = UILabel()
        introduction.text = CWL("在 iPhone 上启动 CarPlay，通过 USB 有线 CarLife 在车机查看和操控。")
        introduction.font = .preferredFont(forTextStyle: .subheadline)
        introduction.textColor = .secondaryLabel
        introduction.adjustsFontForContentSizeCategory = true
        introduction.textAlignment = .center
        introduction.numberOfLines = 0

        let card = UIStackView(arrangedSubviews: [icon, name, version, introduction])
        card.axis = .vertical
        card.alignment = .center
        card.spacing = 4
        card.setCustomSpacing(12, after: icon)
        card.setCustomSpacing(12, after: version)
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 8, bottom: 16, trailing: 8)
        return card
    }

}

extension ReceiverViewController: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        settingsDismissed()
    }
}

extension ReceiverViewController: PHPickerViewControllerDelegate {
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        guard let provider = results.first?.itemProvider else {
            pickingWallpaper = false
            picker.dismiss(animated: true)
            return
        }
        let identifier = provider.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: .image) == true }
            ?? UTType.image.identifier
        picker.dismiss(animated: true) { [weak self] in
            guard let self else { return }
            if self.pickingWallpaper {
                self.pickingWallpaper = false
                self.importWallpaper(from: provider, typeIdentifier: identifier)
            } else {
                self.importVehicleIcon(from: provider, typeIdentifier: identifier)
            }
        }
    }

    private func importVehicleIcon(from provider: NSItemProvider, typeIdentifier: String) {
        importingVehicleIcon = true
        reloadVisibleSettings()
        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { [weak self] url, _ in
            let png = url.flatMap(Self.vehicleIconPNG(at:))
            DispatchQueue.main.async {
                guard let self else { return }
                self.importingVehicleIcon = false
                defer { self.reloadVisibleSettings() }
                guard let png else {
                    self.alert(CWL("无法读取图片"), CWL("请选择另一张照片再试。"))
                    return
                }
                UserDefaults.standard.set(png, forKey: Self.customVehicleIconKey)
            }
        }
    }
}

/// Wi-Fi 不一致弹窗（按 OpenXPlay 截图）：深色卡片、橙色 Wi-Fi 图标、
/// 已选网络 → 当前连接对比、绿色「编辑 Wi-Fi」、忽略放行、右上关闭。
final class WiFiMismatchViewController: UIViewController {
    var onEdit: (() -> Void)?
    var onIgnore: (() -> Void)?
    private let preset: String
    private let current: String
    init(preset: String, current: String) {
        self.preset = preset; self.current = current
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        let card = UIView()
        card.backgroundColor = UIColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1)
        card.layer.cornerRadius = 28; card.layer.cornerCurve = .continuous
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)

        let close = UIButton(type: .system)
        close.setImage(UIImage(systemName: "xmark"), for: .normal)
        close.tintColor = .white
        close.backgroundColor = UIColor.white.withAlphaComponent(0.12)
        close.layer.cornerRadius = 17
        close.addAction(UIAction { [weak self] _ in self?.dismiss(animated: true) }, for: .touchUpInside)
        close.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(close)

        let iconBox = UIView()
        iconBox.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.18)
        iconBox.layer.cornerRadius = 18; iconBox.layer.cornerCurve = .continuous
        let icon = UIImageView(image: UIImage(systemName: "wifi.exclamationmark"))
        icon.tintColor = .systemOrange; icon.contentMode = .scaleAspectFit
        icon.translatesAutoresizingMaskIntoConstraints = false
        iconBox.addSubview(icon)
        iconBox.translatesAutoresizingMaskIntoConstraints = false

        let title = UILabel(); title.text = CWL("Wi-Fi 不一致")
        title.font = .systemFont(ofSize: 26, weight: .bold); title.textColor = .white
        title.textAlignment = .center

        func pair(_ caption: String, _ value: String) -> UIStackView {
            let c = UILabel(); c.text = caption
            c.font = .preferredFont(forTextStyle: .subheadline); c.textColor = .secondaryLabel
            let v = UILabel(); v.text = value
            v.font = .systemFont(ofSize: 19, weight: .semibold); v.textColor = .white
            v.adjustsFontSizeToFitWidth = true; v.minimumScaleFactor = 0.7
            let stack = UIStackView(arrangedSubviews: [c, v])
            stack.axis = .vertical; stack.spacing = 4
            return stack
        }
        let arrow = UIImageView(image: UIImage(systemName: "arrow.right"))
        arrow.tintColor = .secondaryLabel; arrow.contentMode = .scaleAspectFit
        let compare = UIStackView(arrangedSubviews: [pair(CWL("已选网络"), preset), arrow, pair(CWL("当前连接"), current)])
        compare.axis = .horizontal; compare.alignment = .center; compare.spacing = 14
        compare.isLayoutMarginsRelativeArrangement = true
        compare.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 14, leading: 18, bottom: 14, trailing: 18)
        compare.backgroundColor = UIColor.white.withAlphaComponent(0.05)
        compare.layer.cornerRadius = 16; compare.layer.cornerCurve = .continuous

        let body = UILabel()
        body.text = CWL("请连接已选的 Wi-Fi，或修改已保存的网络后再启动。")
        body.font = .systemFont(ofSize: 18); body.textColor = .white; body.numberOfLines = 0
        let note = UILabel()
        note.text = CWL("iOS 不提供 Wi-Fi 密码和信道，请对照路由器或热点核对密码、频段和信道。")
        note.font = .preferredFont(forTextStyle: .subheadline); note.textColor = .secondaryLabel
        note.numberOfLines = 0

        let edit = UIButton(type: .system)
        edit.configuration = .filled()
        edit.configuration?.cornerStyle = .capsule
        edit.configuration?.baseBackgroundColor = UIColor(red: 0.62, green: 0.92, blue: 0.72, alpha: 1)
        edit.configuration?.baseForegroundColor = UIColor(red: 0.02, green: 0.08, blue: 0.06, alpha: 1)
        edit.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 18, leading: 24, bottom: 18, trailing: 24)
        edit.setTitle(CWL("编辑 Wi-Fi"), for: .normal)
        edit.titleLabel?.font = .systemFont(ofSize: 20, weight: .semibold)
        edit.addAction(UIAction { [weak self] _ in
            self?.dismiss(animated: true) { self?.onEdit?() }
        }, for: .touchUpInside)

        let ignore = UIButton(type: .system)
        ignore.setTitle(CWL("忽略"), for: .normal)
        ignore.setTitleColor(.secondaryLabel, for: .normal)
        ignore.titleLabel?.font = .systemFont(ofSize: 17)
        ignore.addAction(UIAction { [weak self] _ in
            self?.dismiss(animated: true) { self?.onIgnore?() }
        }, for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [iconBox, title, compare, body, note, edit, ignore])
        stack.axis = .vertical; stack.spacing = 18
        stack.setCustomSpacing(24, after: note)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            card.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            card.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            close.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            close.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            close.widthAnchor.constraint(equalToConstant: 34),
            close.heightAnchor.constraint(equalToConstant: 34),
            iconBox.widthAnchor.constraint(equalToConstant: 72),
            iconBox.heightAnchor.constraint(equalToConstant: 72),
            iconBox.centerXAnchor.constraint(equalTo: card.centerXAnchor),
            icon.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 38),
            icon.heightAnchor.constraint(equalToConstant: 38),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 36),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -28),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -24)
        ])
    }
}
