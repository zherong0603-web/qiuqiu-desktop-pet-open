import AppKit
import Foundation

private let appVersion = "2.0.0"
private let appBuild = "203"

private func resourceRoot(for bundleURL: URL = Bundle.main.bundleURL) -> URL {
    bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
}

private func runSelfTest() -> Never {
    let resources = resourceRoot()
    let installer = resources.appendingPathComponent("安装球球2.0.command")
    let payload = resources.appendingPathComponent("Payload/球球陪伴.app", isDirectory: true)
    let executable = payload.appendingPathComponent("Contents/MacOS/QiuqiuCompanion")
    let cli = resources.appendingPathComponent("Tools/qiuqiu-companionctl")
    let info = Bundle.main.infoDictionary ?? [:]
    let valid = info["CFBundleShortVersionString"] as? String == appVersion &&
        info["CFBundleVersion"] as? String == appBuild &&
        FileManager.default.isExecutableFile(atPath: installer.path) &&
        FileManager.default.fileExists(atPath: executable.path) &&
        FileManager.default.isExecutableFile(atPath: cli.path)
    if valid {
        print("INSTALLER_SELF_TEST_OK version=\(appVersion) build=\(appBuild)")
        exit(0)
    }
    fputs("INSTALLER_SELF_TEST_FAILED missing_or_invalid_resources\n", stderr)
    exit(1)
}

private final class ProgressWindow {
    private let window: NSWindow

    init() {
        let frame = NSRect(x: 0, y: 0, width: 390, height: 128)
        window = NSWindow(
            contentRect: frame,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.title = "球球安装器"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.center()

        let label = NSTextField(labelWithString: "正在安装球球，请稍候……")
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false

        let detail = NSTextField(labelWithString: "安装完成后会自动提示，不需要管理员密码。")
        detail.textColor = .secondaryLabelColor
        detail.alignment = .center
        detail.translatesAutoresizingMaskIntoConstraints = false

        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.isIndeterminate = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.startAnimation(nil)

        let stack = NSStackView(views: [spinner, label, detail])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        window.contentView = NSView(frame: frame)
        window.contentView?.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: window.contentView!.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: window.contentView!.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: window.contentView!.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: window.contentView!.trailingAnchor, constant: -20)
        ])
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        window.close()
    }
}

private final class InstallerDelegate: NSObject, NSApplicationDelegate {
    private var process: Process?
    private var logURL: URL?
    private var logHandle: FileHandle?
    private var progressWindow: ProgressWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        guard confirmInstall() else {
            NSApp.terminate(nil)
            return
        }
        startInstall()
    }

    private var resources: URL { resourceRoot() }

    private func confirmInstall() -> Bool {
        let installer = resources.appendingPathComponent("安装球球2.0.command")
        guard FileManager.default.fileExists(atPath: installer.path) else {
            showAlert(
                title: "安装包不完整",
                message: "找不到安装文件，请重新下载并解压完整的球球安装包。",
                style: .critical
            )
            return false
        }

        let alert = NSAlert()
        alert.messageText = "安装球球桌面宠物 2.0？"
        alert.informativeText = "球球会安装到你自己的 Applications 文件夹。整个过程不需要管理员密码、Xcode、Python 或网络。"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "开始安装")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func startInstall() {
        let installer = resources.appendingPathComponent("安装球球2.0.command")
        let log = FileManager.default.temporaryDirectory
            .appendingPathComponent("qiuqiu-installer-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        logURL = log

        do {
            let handle = try FileHandle(forWritingTo: log)
            logHandle = handle
            progressWindow = ProgressWindow()
            progressWindow?.show()
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/zsh")
            task.arguments = [installer.path]
            task.standardOutput = handle
            task.standardError = handle
            task.terminationHandler = { [weak self] process in
                DispatchQueue.main.async {
                    self?.finish(exitCode: process.terminationStatus)
                }
            }
            process = task
            try task.run()
        } catch {
            finish(exitCode: 127, launchError: error.localizedDescription)
        }
    }

    private func finish(exitCode: Int32, launchError: String? = nil) {
        guard process != nil || launchError != nil else { return }
        process = nil
        progressWindow?.close()
        progressWindow = nil
        try? logHandle?.close()
        logHandle = nil

        if exitCode == 0 {
            if let logURL { try? FileManager.default.removeItem(at: logURL) }
            showAlert(
                title: "球球安装完成",
                message: "几秒后桌面会出现球球。单击球球即可打开“摸摸、喝水、站立、更多”。",
                style: .informational
            )
        } else {
            var message: String
            switch exitCode {
            case 2:
                message = "请先在 Codex 中关闭原桌宠浮层，然后重新双击球球安装器。"
            case 3:
                message = "球球 2.0 已经安装，无需重复安装。"
            case 4:
                message = "检测到上次迁移没有完成。请先使用安装包内的回滚器，再重试。"
            default:
                // Keep shell paths and implementation details out of the
                // novice-facing dialog. The full output remains in the
                // temporary log for a maintainer to inspect if needed.
                if launchError != nil {
                    message = "安装器无法启动安装程序。请重新下载并完整解压安装包后再试。"
                } else {
                    message = "安装没有完成（错误编号 \(exitCode)）。请确认已关闭 Codex 中的原桌宠浮层，然后重新双击球球安装器。若仍失败，请把这个错误编号发给维护者。"
                }
            }
            showAlert(title: "球球安装失败", message: message, style: .critical)
        }
        NSApp.terminate(nil)
    }

    private func showAlert(title: String, message: String, style: NSAlert.Style) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = style
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}

if CommandLine.arguments.contains("--self-test") {
    runSelfTest()
}

let application = NSApplication.shared
private let delegate = InstallerDelegate()
application.delegate = delegate
application.run()
