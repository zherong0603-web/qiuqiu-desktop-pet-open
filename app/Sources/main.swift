import AppKit
import Foundation
import ServiceManagement

private func argumentValue(after flag: String) -> String? {
    guard let index = CommandLine.arguments.firstIndex(of: flag),
          CommandLine.arguments.indices.contains(index + 1) else { return nil }
    return CommandLine.arguments[index + 1]
}

if CommandLine.arguments.contains("--self-test") {
    let explicit = argumentValue(after: "--atlas").map { URL(fileURLWithPath: $0) }
    let bundled = Bundle.main.url(forResource: "qiuqiu-v2", withExtension: "webp")
    exit(SelfTestRunner.run(atlasURL: explicit ?? bundled))
}

if CommandLine.arguments.contains("--unregister-login-item") {
    do {
        if SMAppService.mainApp.status != .notRegistered {
            try SMAppService.mainApp.unregister()
        }
        if SMAppService.mainApp.status == .notRegistered {
            print("LOGIN_ITEM_UNREGISTERED")
            exit(0)
        }
        print("LOGIN_ITEM_UNREGISTER_FAILED status_not_registered")
        exit(1)
    } catch {
        print("LOGIN_ITEM_UNREGISTER_FAILED \(error.localizedDescription)")
        exit(1)
    }
}

if let outputPath = argumentValue(after: "--render-qa") {
    let explicit = argumentValue(after: "--atlas").map { URL(fileURLWithPath: $0) }
    let bundled = Bundle.main.url(forResource: "qiuqiu-v2", withExtension: "webp")
    do {
        guard let atlasURL = explicit ?? bundled else { throw SpriteAtlasError.missingResource }
        let atlas = try SpriteAtlas(url: atlasURL)
        try atlas.writeQASheet(to: URL(fileURLWithPath: outputPath))
        print("QA_SHEET_OK \(outputPath)")
        exit(0)
    } catch {
        print("QA_SHEET_FAILED \(error.localizedDescription)")
        exit(1)
    }
}

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
if let seconds = argumentValue(after: "--smoke-seconds").flatMap(Double.init), seconds > 0 {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { NSApp.terminate(nil) }
}
application.run()
