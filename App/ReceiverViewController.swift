#if os(iOS) && !targetEnvironment(macCatalyst)
import ActivityKit
#endif
import UIKit
import MediaPlayer
import SwiftUI
import Combine
import AVKit
import Network
import NetworkExtension
import CoreLocation
import PhotosUI
import ImageIO
import UniformTypeIdentifiers
import Security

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
    private var soundOutput: SoundOutput {
        // 1.8.0: CarLife carries no audio; sound stays on the phone
        // (head-unit Bluetooth). Only the iPad-receiver mode plays locally.
        if outputMode == .carLife || outputMode == .carLifeWired { return .phone }
        if selectedSoundOutput == .carWithin && !receivesAudioFromAnotherDevice { return .phone }
        return selectedSoundOutput
    }
    private let portStatus = StatusLabel()
    private let pictureInPictureButton = UIButton(type: .system)
    private let driveControl = ChoiceMenu(items: [CWL("左舵"), CWL("右舵")])
    private let networkSummary = UILabel()
    /// Wi-Fi 预设一致性状态（主页常显；不一致只警告不阻断）。
    private let wifiCheckLabel = UILabel()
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
    // 1.6.2 auto-matrix progress (home): label + bar + detail, hidden until matrix runs.
    private let matrixProgressStack = UIStackView()
    private let matrixProgressTitle = UILabel()
    private let matrixProgressBar = UIProgressView(progressViewStyle: .bar)
    private let matrixProgressDetail = UILabel()
    // 1.6.2 self-stop guard: while the auto-matrix is running (started, not
    // hit/finished/hold-restart), non-manual stop() calls are refused and
    // logged instead of killing the matrix mid-run (1.5.8 stopped itself at
    // combo #31 with no preceding log line). Manual stop stays available:
    // the start/stop button (toggleReceiver) and an explicit restart.
    private var matrixGuardActive = false
    private var matrixAutoRestartScheduled = false
    private var matrixGuardTimer: Timer?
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
    /// 1.8.0 精简诊断：只保留会话层 / type 模式 / 自动矩阵三个入口。
    /// 会话层：0 百度CarLife（默认）/ 1 OpenXPlay / 2 Crelay。
    private let sessionLayerControl = ChoiceMenu(items: [CWL("百度CarLife"), CWL("OpenXPlay"), CWL("Crelay")])
    /// type 模式（duylDiagBaiduMode）：0 关闭(stamp=0) / 1 百度完整（默认）/
    /// 2 百度无模块 / 3 百度仅MATCH / 4 全type3 / 5 type表+旧批序 / 6 旧基准。
    private let diagTypeModeControl = ChoiceMenu(items: [CWL("关闭(stamp=0)"), CWL("百度完整(默认)"), CWL("百度无模块"), CWL("百度仅MATCH"), CWL("全type3"), CWL("type表+旧批序"), CWL("旧基准")])
    private let diagAutoMatrixSwitch = UISwitch()
    private let carLifeAddressField = UITextField()
    private let carLifeStatus = StatusLabel()
    private func updateCarLifeStatus(_ message: String) {
        carLifeStatus.text = message
        carLifeCardStatus.text = message
    }
    /// Home auto-matrix progress: current/total, bar, percent, ETA; hit highlighted.
    private func updateMatrixProgress(_ p: MatrixProgress) {
        matrixProgressStack.isHidden = false
        if p.hit || p.finished || p.holdRestart {
            disarmMatrixGuard(reason: p.hit ? "矩阵命中" : p.finished ? "矩阵跑完" : "实验组需重启")
        } else {
            armMatrixGuard()
        }
        let green = UIColor(red: 0.25, green: 0.95, blue: 0.75, alpha: 1)
        if p.hit {
            matrixProgressTitle.text = CWL("★★★ 自动矩阵命中组合 #{1} ★★★", [String(p.current)])
            matrixProgressTitle.textColor = green
            matrixProgressBar.progressTintColor = green
            matrixProgressBar.setProgress(1, animated: true)
            matrixProgressStack.backgroundColor = green.withAlphaComponent(0.22)
            matrixProgressDetail.text = CWL("车机已发新命令，握手推进中（第 {1}/{2} 组）", [String(p.current + 1), String(p.total)])
        } else if p.finished {
            matrixProgressTitle.text = CWL("自动矩阵 {1} 组全部跑完，未命中", [String(p.total)])
            matrixProgressTitle.textColor = .systemOrange
            matrixProgressBar.progressTintColor = .systemOrange
            matrixProgressBar.setProgress(1, animated: true)
            matrixProgressStack.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.18)
            matrixProgressDetail.text = p.skipped >= 0
                ? CWL("组合 #{1} 无首包跳过（未测），导出日志发给臣判读", [String(p.skipped)])
                : CWL("导出日志发给臣判读")
        } else if p.holdRestart {
            matrixProgressTitle.text = CWL("自动矩阵组合 #{1}/{2}（{3}%）", [String(p.current), String(p.total - 1), String(p.percent)])
            matrixProgressTitle.textColor = .systemOrange
            matrixProgressBar.progressTintColor = .systemOrange
            matrixProgressBar.setProgress(p.fraction, animated: true)
            matrixProgressStack.backgroundColor = UIColor.systemOrange.withAlphaComponent(0.18)
            matrixProgressDetail.text = p.skipped >= 0
                ? CWL("组合 #{1} 无首包跳过（未测）：App 内自动停启，自动从组合 #{2} 继续，请勿退出",
                      [String(p.skipped), String(p.current)])
                : CWL("实验组需重启会话：App 内自动停启，自动从本组继续，请勿退出")
            scheduleMatrixAutoRestart(combo: p.current)
        } else {
            matrixProgressTitle.text = CWL("自动矩阵测试中 组合 #{1}/{2}（{3}%）", [String(p.current), String(p.total - 1), String(p.percent)])
            matrixProgressTitle.textColor = .white
            matrixProgressBar.progressTintColor = green
            matrixProgressBar.setProgress(p.fraction, animated: true)
            matrixProgressStack.backgroundColor = UIColor.white.withAlphaComponent(0.08)
            let eta = p.etaSeconds >= 60 ? CWL("约 {1} 分 {2} 秒", [String(p.etaSeconds / 60), String(p.etaSeconds % 60)])
                                         : CWL("约 {1} 秒", [String(p.etaSeconds)])
            matrixProgressDetail.text = CWL("第 {1}/{2} 组，预计剩余 {3}，请勿拔线", [String(p.current + 1), String(p.total), eta])
        }
    }
    /// 1.6.7: matrix session-factor combos restart in-app. Previously
    /// the user had to stop/start manually (and in practice quit and
    /// reopen the app when it stuck). Now: stop, wait for EA release,
    /// start again; resume index already persisted by the session.
    private func scheduleMatrixAutoRestart(combo: Int) {
        guard running, !matrixAutoRestartScheduled else { return }
        matrixAutoRestartScheduled = true
        log(CWL("自动矩阵实验组 #{1}：App 内自动停启续跑（无需退出重开）", [String(combo)]))
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.stop(reason: "自动矩阵实验组自动停启", allowMatrixRestart: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self else { return }
                self.matrixAutoRestartScheduled = false
                guard !self.running else { return }
                self.log(CWL("自动矩阵实验组：自动重新启动，续跑组合 #{1}", [String(combo)]))
                self.startReceiverAfterWiFiCheck()
            }
        }
    }
    /// Matrix keep-alive: idle timer off, silent-audio keep-alive held, and a
    /// 5 s watchdog that re-asserts both (a route change / session reset can
    /// silently drop either; BackgroundKeepAlive has its own 2 s watchdog,
    /// this one covers the switch being off and the idle timer).
    private func armMatrixGuard() {
        guard running else { return }
        if !matrixGuardActive {
            matrixGuardActive = true
            log(CWL("自动矩阵保活已开启：非手动停止将被拦截并记录来源"))
        }
        UIApplication.shared.isIdleTimerDisabled = true
        if !keepAlive.isRunning { keepAlive.start() }
        guard matrixGuardTimer == nil else { return }
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, self.matrixGuardActive, self.running else { return }
            UIApplication.shared.isIdleTimerDisabled = true
            if !self.keepAlive.isRunning {
                self.log(CWL("自动矩阵保活：后台保持已掉线，正在恢复"))
                self.keepAlive.start()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        matrixGuardTimer = timer
    }
    private func disarmMatrixGuard(reason: String) {
        guard matrixGuardActive || matrixGuardTimer != nil else { return }
        matrixGuardActive = false
        matrixGuardTimer?.invalidate(); matrixGuardTimer = nil
        log(CWL("自动矩阵保活已解除（{1}）", [reason]))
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

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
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
        // 1.8.0 默认可连接：自动矩阵关、调试关、百度会话层默认、
        // Wi-Fi 预设默认（WiFiPresetStore 种子 DuylCar-DVR）。
        // 一次性迁移清掉旧版残留的诊断开关（手动开关已删，只保留
        // 会话层/自动矩阵/type 模式），避免旧实验值影响默认连接；
        // 之后用户在设置里改的值不再被覆盖。
        UserDefaults.standard.register(defaults: ["duylDiagAutoMatrix": false,
                                                  "debugModeEnabled": false,
                                                  "duylDiagBaiduMode": 1,
                                                  "duylSessionLayer": 0])
        if !UserDefaults.standard.bool(forKey: "duylV180DefaultsReset") {
            let d = UserDefaults.standard
            d.set(true, forKey: "duylV180DefaultsReset")
            d.set(false, forKey: "duylDiagAutoMatrix")
            d.set(0, forKey: "duylDiagMatrixResumeIndex")
            let layer = min(2, max(0, d.integer(forKey: "duylSessionLayer")))
            d.set(layer, forKey: "duylSessionLayer")
            d.set(layer == 0 ? 1 : 5, forKey: "duylDiagBaiduMode")
            // Session-layer underlying factors (mirrors applySessionLayer).
            d.set(layer == 1, forKey: "duylDiagOXOrder")
            d.set(layer == 1, forKey: "duylDiagOXIdent")
            d.set(layer == 1, forKey: "duylDiagOXMainLoop")
            d.set(layer == 1, forKey: "duylDiagOXTrigger")
            d.set(layer == 2, forKey: "duylDiagSplitWrite")
            d.set(layer == 2, forKey: "duylDiagWaitStream")
            d.set(layer == 2, forKey: "duylDiagRunLoopCommon")
            for key in ["duylDiagStampEcho", "duylDiagMDInfoFull", "duylDiagOrderVariant",
                        "duylDiagMatchDouble", "duylDiagMatchOnly", "duylDiagNoOuter",
                        "duylDiagOuterLenPlus8", "duylDiagInner12", "duylDiagPacedSend",
                        "duylDiagIdempotentMatch", "duylDiagBluetoothIdentity", "duylDiagEATiming",
                        "duylDiagPublishMode", "duylDiagPreHandshake", "duylDiagModuleTiming",
                        "duylDiagMDVersion", "duylDiagEarlyExtras", "duylDiagBTPeripheral",
                        "duylDiagModulePeriodic", "duylDiagReopenEA", "duylDiagPreAfterOpen",
                        "duylDiagOXPlugin", "duylDiagVideoBootstrap", "duylDiagHeartbeatMode",
                        "duylDiagRebuildSession", "duylDiagDualOuter"] {
                d.removeObject(forKey: key)
            }
            LocalDiagnosticLog.isDebugModeEnabled = false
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
        [heading, explanation, statusLabel, connectionHelp, networkSummary, wifiCheckLabel, wifiCheckSettingsLabel].forEach { $0.adjustsFontForContentSizeCategory = true; $0.lineBreakMode = .byWordWrapping }
        wifiCheckLabel.font = .preferredFont(forTextStyle: .subheadline); wifiCheckLabel.numberOfLines = 0
        wifiCheckLabel.textColor = .secondaryLabel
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
        matrixProgressTitle.font = .systemFont(ofSize: 17, weight: .semibold); matrixProgressTitle.textColor = .white
        matrixProgressTitle.numberOfLines = 0
        matrixProgressBar.progressTintColor = UIColor(red: 0.25, green: 0.95, blue: 0.75, alpha: 1)
        matrixProgressBar.trackTintColor = UIColor.white.withAlphaComponent(0.15)
        matrixProgressBar.layer.cornerRadius = 3; matrixProgressBar.clipsToBounds = true
        matrixProgressBar.heightAnchor.constraint(equalToConstant: 8).isActive = true
        matrixProgressDetail.font = .preferredFont(forTextStyle: .footnote)
        matrixProgressDetail.textColor = .secondaryLabel; matrixProgressDetail.numberOfLines = 0
        matrixProgressStack.axis = .vertical; matrixProgressStack.spacing = 8
        matrixProgressStack.isLayoutMarginsRelativeArrangement = true
        matrixProgressStack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14)
        matrixProgressStack.backgroundColor = UIColor.white.withAlphaComponent(0.08)
        matrixProgressStack.layer.cornerRadius = 16; matrixProgressStack.layer.cornerCurve = .continuous
        [matrixProgressTitle, matrixProgressBar, matrixProgressDetail].forEach { matrixProgressStack.addArrangedSubview($0) }
        matrixProgressStack.isHidden = true
        let heroStack = UIStackView(arrangedSubviews: [titleStack, explanation, statusRow, matrixProgressStack, startupHint, connectionHelp, receiverPicker, wifiPresetRow, networkSummary, wifiCheckLabel])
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
        receiver.onMatrixProgress = { [weak self] progress in
            guard let self else { return }
            self.updateMatrixProgress(progress)
        }
        // 1.8.0 连接成功提示：首帧已发往车机（车机请求画面后）时触发一次。
        receiver.onCarLifeConnected = { [weak self] in
            guard let self, self.running else { return }
            self.showConnectedBanner()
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
                self.statusLabel.text = CWL("正在连接 CarPlay…")
                self.scheduleStartupHint()
            }
        }
        sameDevice.onLog = { [weak self] in self?.log($0) }
        sameDevice.onFinished = { [weak self] message in
            self?.stop(reason: "本机配件会话结束 onFinished")
            self?.statusLabel.text = message
        }
        wifiPathMonitor.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.refreshNetworkAddresses() }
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
    }
    deinit {
        wifiPathMonitor.cancel()
        networkStartupTask?.cancel()
    }

    /// 1.8.0: 连接成功提示。首帧发往车机时主页状态 + 绿色横幅 + 震动，
    /// 横幅 4 秒自动消失；日志同步记录（CarLifeSession 首帧处）。
    private var connectedBanner: UILabel?
    private func showConnectedBanner() {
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
            stop(reason: manual ? "手动点按停止按钮" : "程序化 toggleReceiver 停止", manual: manual)
            return
        }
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
            view.endEditing(true); running = true; modeControl.isEnabled = false; setEditing(false)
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
            running = true; modeControl.isEnabled = false; setEditing(false)
            startButton.setTitle(CWL("停止 CarPlay"), for: .normal)
            startButton.configuration?.image = UIImage(systemName: "stop.fill")
            statusLabel.text = CWL("正在启动本机 CarPlay…")
            UIApplication.shared.isIdleTimerDisabled = true
            let startupID = UUID()
            localStartupID = startupID
            receiver.onProjectionVideoReady = { [weak self] in
                guard let self, self.running, self.localStartupID == startupID else { return }
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - startupAt) * 1000)
                self.log("本机 CarPlay 启动计时：收到首个视频关键帧，累计 \(elapsed) ms")
                self.sameDevice.didReceiveVideo()
                self.updateProjectionActivity("video")
            }
            // EA open timing (matrix session factor): 0 after pairing
            // (default), 1 before pairing, 2 after first video frame.
            let eaTiming = UserDefaults.standard.integer(forKey: "duylDiagEATiming")
            let dflt = UserDefaults.standard
            dflt.set(dflt.bool(forKey: "duylDiagBluetoothIdentity") ? 1 : 0, forKey: "duylDiagAppliedBT")
            dflt.set(eaTiming, forKey: "duylDiagAppliedEA")
            dflt.set(dflt.integer(forKey: "duylDiagPublishMode"), forKey: "duylDiagAppliedPublish")
            dflt.set(dflt.bool(forKey: "duylDiagRunLoopCommon") ? 1 : 0, forKey: "duylDiagAppliedRunLoop")
            dflt.set(dflt.integer(forKey: "duylDiagPreHandshake"), forKey: "duylDiagAppliedPreHandshake")
            dflt.set(false, forKey: "duylDiagBTPeripheral") // permanently disabled (crash)
            dflt.set(0, forKey: "duylDiagAppliedBTPeripheral")
            dflt.set(dflt.bool(forKey: "duylDiagPreAfterOpen") ? 1 : 0, forKey: "duylDiagAppliedPreAfterOpen")
            dflt.set(dflt.bool(forKey: "duylDiagReopenEA") ? 1 : 0, forKey: "duylDiagAppliedReopenEA")
            dflt.set(dflt.bool(forKey: "duylDiagOXIdent") ? 1 : 0, forKey: "duylDiagAppliedOXIdent")
            dflt.set(dflt.bool(forKey: "duylDiagOXMainLoop") ? 1 : 0, forKey: "duylDiagAppliedOXMainLoop")
            dflt.set(false, forKey: "duylDiagOXPlugin") // permanently disabled (crash)
            dflt.set(0, forKey: "duylDiagAppliedOXPlugin")
            receiver.deferWiredStart = config.carLifeWiredEnabled && eaTiming != 1
            sameDevice.onIdentified = { [weak self] in
                guard let self, self.running, self.localStartupID == startupID else { return }
                if eaTiming == 0 {
                    self.receiver.openWiredSession(reason: CWL("iAP2 配对完成，现在打开车机会话"))
                }
            }
            if eaTiming == 2 {
                let priorReady = receiver.onProjectionVideoReady
                receiver.onProjectionVideoReady = { [weak self] in
                    priorReady?()
                    guard let self, self.running, self.localStartupID == startupID else { return }
                    self.receiver.openWiredSession(reason: CWL("实验组：CarPlay 推流后打开车机会话"))
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                    guard let self, self.running, self.localStartupID == startupID else { return }
                    self.receiver.openWiredSession(reason: CWL("实验组：推流后打开超时 15 秒兜底打开车机会话"))
                }
            }
            receiver.onListening = { [weak self] port in
                guard let self, self.running, self.localStartupID == startupID else { return }
                let elapsed = Int((ProcessInfo.processInfo.systemUptime - startupAt) * 1000)
                self.log("本机 CarPlay 启动计时：控制监听就绪，累计 \(elapsed) ms")
                var live = config; live.port = port
                self.controlBrowser.start()
                self.sameDevice.start(configuration: live, identity: identity)
                if config.carLifeWiredEnabled, eaTiming == 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                        guard let self, self.running, self.localStartupID == startupID else { return }
                        self.receiver.openWiredSession(reason: CWL("iAP2 未在 2 秒内完成配对，先打开车机会话"))
                    }
                }
            }
            receiver.start(configuration: config, identity: identity)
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
        running = true; modeControl.isEnabled = false; setEditing(false)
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
                      preservingProjectionActivity: Bool = false, allowMatrixRestart: Bool = false) {
        // 1.6.2: record every stop source. 1.5.8 stopped at matrix combo
        // #31 with no preceding log line, so the trigger was unidentifiable;
        // from now on the log always names it. While the matrix guard is
        // armed, a non-manual stop is refused (session + matrix keep
        // running) unless it is an explicit restart / instrument recovery.
        if matrixGuardActive, running, !manual, !preservingProjectionActivity, !allowMatrixRestart {
            log(CWL("自动矩阵保活：已拦截非手动停止（来源={1}），矩阵继续运行", [reason]))
            armMatrixGuard()
            return
        }
        log(CWL("停止 CarPlay 接收：来源={1}", [reason]))
        disarmMatrixGuard(reason: "停止：" + reason)
        if !preservingProjectionActivity { endProjectionActivity() }
        if !keepVehicleNavigation {
        }
        localStartupID = nil
        receiver.onProjectionVideoReady = nil
        networkStartupTask?.cancel()
        networkStartupTask = nil
        waitingForNetwork = false
        clearStartupHint()
        updateCarLifeStatus(CWL("等待启动 CarPlay。"))
        running = false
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
        statusLabel.text = identity == nil ? CWL("需要导入 MFi 身份") : CWL("已停止")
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
            : local ? CWL("无需外接盒子，直接在这台 iPhone 上启动并显示 CarPlay。") : CWL("接收另一台 iPhone 的导航、音乐和触控画面。")
        connectionHelp.text = remote
            ? CWL("让 iPhone 和 iPad 连接同一个 Wi-Fi。")
            : local ? CWL("先在系统设置连接 Wi-Fi，再在 DuylCarPlay 选择对应预设。")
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
        refreshNetworkAddresses()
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
        if matrixGuardActive { armMatrixGuard() }
        if canRunInBackground || matrixGuardActive {
            log(keepAlive.isRunning ? CWL("App 已进入后台，CarPlay 继续运行") : CWL("App 已进入后台，由画中画保持运行"))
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
        diagAutoMatrixSwitch.isOn = defaults.bool(forKey: "duylDiagAutoMatrix")
        diagAutoMatrixSwitch.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            UserDefaults.standard.set(self.diagAutoMatrixSwitch.isOn, forKey: "duylDiagAutoMatrix")
            if self.diagAutoMatrixSwitch.isOn {
                self.log(CWL("自动矩阵已开：手动会话层预设本轮不生效"))
            }
        }, for: .valueChanged)
        // 1.8.0: only session-layer / type-mode / auto-matrix stay exposed;
        // the underlying experiment keys are still written by presets/matrix.
        diagTypeModeControl.selectedSegmentIndex = min(6, max(0, defaults.integer(forKey: "duylDiagBaiduMode")))
        diagTypeModeControl.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            let mode = self.diagTypeModeControl.selectedSegmentIndex
            UserDefaults.standard.set(mode, forKey: "duylDiagBaiduMode")
            UserDefaults.standard.set(false, forKey: "duylDiagAutoMatrix")
            self.diagAutoMatrixSwitch.isOn = false
            self.log(CWL("type 模式已切到 {1}（自动矩阵已关）", [String(describing: mode)]))
        }, for: .valueChanged)
        // 1.7.1 manual session-layer preset (see applySessionLayer).
        sessionLayerControl.selectedSegmentIndex = min(2, max(0, defaults.integer(forKey: "duylSessionLayer")))
        sessionLayerControl.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.applySessionLayer(self.sessionLayerControl.selectedSegmentIndex)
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
            var connection: [SettingsRow] = [
                .page(CWL("使用说明"), icon: ("book.fill", .systemOrange)) { [unowned self] in self.usagePage() }
            ]
            connection.append(.page(CWL("Wi-Fi 预设"), icon: ("wifi", .systemBlue), detail: { WiFiPresetStore.selected()?.ssid ?? CWL("未选择") }) { [unowned self] in self.presetsPage() })
            connection.append(.control(CWL("当前输出"), icon: ("point.3.connected.trianglepath.dotted", .systemIndigo), headUnitOutput))
            connection.append(.page(CWL("输出设置"), icon: ("slider.horizontal.3", .systemGray)) { [unowned self] in self.headUnitPage() })
            return [
                SettingsSection(CWL("连接与输出"), connection),
                SettingsSection("CarPlay", [
                    .page(CWL("画面"), icon: ("rectangle.on.rectangle", .systemGreen), detail: { [unowned self] in
                        self.followsCarScreen ? CWL("跟随车机") : self.resolutionControl.selectedTitle.components(separatedBy: "（").first
                    }) { [unowned self] in self.displayPage() },
                    .control(CWL("CarPlay 外观"), icon: ("circle.lefthalf.filled", .systemBlue), appearanceControl),
                    .page(CWL("声音"), icon: ("speaker.wave.2.fill", .systemOrange), detail: { [unowned self] in
                        self.soundOutput == .carWithin ? CWL("接收设备播放") : CWL("iPhone 输出")
                    }) { [unowned self] in self.soundPage() },
                    .control(CWL("驾驶位"), icon: ("steeringwheel", .systemTeal), driveControl),
                    .page(CWL("方向盘按键"), icon: ("steeringwheel", .systemTeal)) { [unowned self] in self.steeringPage() },
                    .page(CWL("个性化"), icon: ("paintpalette.fill", .systemPink)) { [unowned self] in self.personalizationPage() },
                    .page(CWL("车辆名称与按钮"), icon: ("car.fill", .systemTeal)) { [unowned self] in self.vehiclePage() },
                ]),
                SettingsSection(CWL("后台与画中画"), footer: CWL("锁屏前，请在 iPhone「设置 › 通用 › CarPlay › DuylCarPlay」中打开「锁定时允许 CarPlay」。后台运行会增加耗电。画中画仅显示实时画面。离开 App 时自动开启需打开 iPhone「设置 › 通用 › 画中画」中的自动选项。"), [
                    .control(CWL("锁屏与后台继续运行"), icon: ("lock.fill", .systemPurple), keepAliveSwitch),
                    .control(CWL("画中画开启时机"), icon: ("pip.fill", .systemIndigo), pictureInPictureTiming)
                ]),
                SettingsSection(CWL("支持"), [
                    .page(CWL("诊断与实验"), icon: ("stethoscope", .systemTeal), detail: {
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
            log(CWL("声音出口已选择 MyLife（有线）：底座暂无 CarLife 音频通道，待协议接入，当前按自动走系统路由"))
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
                SettingsSection(footer: CWL("自动：系统决定路由，没声音或反复切换时再改。车机蓝牙需先配对并选中车机蓝牙。MyLife（有线）底座暂无 CarLife 音频通道，待协议接入，当前按自动走系统路由。"), [
                    .control(CWL("声音出口"), icon: ("speaker.wave.2.fill", .systemOrange), audioRouteControl),
                    .info("当前声音路由", audioRouteDescription),
                    .control("选择耳机或扬声器", icon: ("headphones", .systemOrange), audioRoutePicker)
                ]),
                SettingsSection(CWL("按声音类型"), footer: CWL("设置已保存，待接入：底座目前是单路混合音频，暂不能按类型分发；总出口立即生效。"), [
                    .control(CWL("音乐"), icon: ("music.note", .systemPink), audioRouteMusicControl),
                    .control(CWL("导航播报"), icon: ("location.fill", .systemBlue), audioRouteNavControl),
                    .control("Siri", icon: ("mic.fill", .systemPurple), audioRouteSiriControl),
                    .control(CWL("通话"), icon: ("phone.fill", .systemGreen), audioRouteCallControl)
                ])
            ]
        }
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
            return [.page(CWL("灵动岛与实时活动"), icon: ("capsule.fill", .systemIndigo)) { [unowned self] in
                self.projectionActivitySettingsPage()
            }]
        }
        #endif
        return []
    }

    private func projectionActivitySettingsPage() -> SettingsPageController {
        page(CWL("灵动岛与实时活动")) { [unowned self] in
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
        statusLabel.textColor = accent
        heroIconView?.tintColor = accent
        statusIconView?.tintColor = accent
        statusRowView?.backgroundColor = accent.withAlphaComponent(0.12)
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
        // 1.7.2 matrix/manual mutual exclusion: choosing a session
        // layer manually turns the auto matrix off so combo #0
        // cannot overwrite the manual preset (v171-log.md).
        d.set(false, forKey: "duylDiagAutoMatrix")
        diagAutoMatrixSwitch.isOn = false
        d.set(layer, forKey: "duylSessionLayer")
        let ox = layer == 1, crelay = layer == 2
        d.set(layer == 0 ? 1 : 5, forKey: "duylDiagBaiduMode")
        d.set(ox, forKey: "duylDiagOXOrder")
        d.set(ox, forKey: "duylDiagOXIdent")
        d.set(ox, forKey: "duylDiagOXMainLoop")
        d.set(ox, forKey: "duylDiagOXTrigger")
        d.set(crelay, forKey: "duylDiagSplitWrite")
        d.set(crelay, forKey: "duylDiagWaitStream")
        d.set(crelay, forKey: "duylDiagRunLoopCommon")
        diagTypeModeControl.selectedSegmentIndex = layer == 0 ? 1 : 5
        log(CWL("会话层已切换：{1}（关自动矩阵后手动测，识别/调度重启生效）",
                [layer == 1 ? "OpenXPlay" : layer == 2 ? "Crelay" : CWL("百度CarLife")]))
    }

    private func carLifeOutputSections() -> [SettingsSection] {
        if outputMode == .carLifeWired {
            return [
                SettingsSection(CWL("CarLife 有线（USB）"), footer: CWL("思域默认：手机连行车记录仪 Wi-Fi 开 CarPlay 会话，数据走 USB 直连车机左前口，车机打开百度 CarLife。声音走 iPhone 与车机的蓝牙。车机协议自动=跟随车机声明；连不上时试 MyLife 4.x。默认百度会话层、type 百度完整、自动矩阵关，可直接连接；下面三项只在连不上时才需要改。"), [
                    .control(CWL("车机协议"), icon: ("car.rear.fill", .systemGreen), carLifeProtocolControl),
                    .field(CWL("自定义 MyLife 版本"), carLifeCustomVersionField, placeholder: "4.0.0"),
                    .control(CWL("会话层（手动切换自动关矩阵，重启生效）"), icon: ("person.3.fill", .systemTeal), sessionLayerControl),
                    .control(CWL("type 模式（内帧第二字段）"), icon: ("stethoscope", .systemOrange), diagTypeModeControl),
                    .control(CWL("诊断：自动矩阵（全因素轮换，默认关）"), icon: ("stethoscope", .systemOrange), diagAutoMatrixSwitch),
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
                : CWL("最近 200 条。调试模式已关闭，诊断日志仍可导出。")
            return [
                SettingsSection(footer: footer, [.view(logView)]),
                SettingsSection([
                    .action(CWL("复制日志"), icon: ("doc.on.doc.fill", .systemBlue)) { [unowned self] in
                        self.copyLog(); self.alert(CWL("已复制"), CWL("日志已复制到剪贴板。"))
                    },
                    .action(CWL("导出诊断日志"), icon: ("square.and.arrow.up", .systemBlue)) { [unowned self] in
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
                    footer: CWL("开启后最多保留 4 天的日志，每天最多 4 MB，达到上限时保留较新的记录。关闭后继续保留简短的诊断日志。"),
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
            log(CWL("调试模式已开启，正在保留更多诊断日志")) { [weak self] in
                (self?.settingsNavigation?.topViewController as? SettingsPageController)?.refreshDetails()
            }
        } else {
            log(CWL("调试模式已关闭，继续保留简短的诊断日志"))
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
            .info(CWL("设备"), "\(model) · iOS \(UIDevice.current.systemVersion)"),
        ]
        return SettingsSection(CWL("诊断信息"), rows)
    }

    private func diagnosticsPage() -> SettingsPageController {
        page(CWL("诊断与实验")) { [unowned self] in
            experimentSections() + [diagnosticsSection()]
        }
    }

    fileprivate func aboutPage() -> SettingsPageController {
        page(CWL("关于")) { [unowned self] in
            [
                SettingsSection([.view(self.aboutIdentityCard())]),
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
