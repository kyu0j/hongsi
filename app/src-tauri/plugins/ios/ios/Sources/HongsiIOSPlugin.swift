import Foundation
import ObjectiveC
import Tauri
import UIKit
import WebKit
import WidgetKit
import QuickLook
import UniformTypeIdentifiers

private struct ValueArgs: Decodable { let value: String }
private struct MapTrackingArgs: Decodable { let action: String; let events: Channel? }

@_cdecl("hongsi_install_widget_launch")
func installWidgetLaunch() {
    guard let delegate = NSClassFromString("AppDelegate") else { return }
    let launchSelector = #selector(UIApplicationDelegate.application(_:didFinishLaunchingWithOptions:))
    if let method = class_getInstanceMethod(delegate, launchSelector) {
        typealias Launch = @convention(c) (AnyObject, Selector, UIApplication, NSDictionary?) -> Bool
        let original = unsafeBitCast(method_getImplementation(method), to: Launch.self)
        let replacement: @convention(block) (AnyObject, UIApplication, NSDictionary?) -> Bool = { delegate, application, options in
            if let url = options?[UIApplication.LaunchOptionsKey.url.rawValue] as? URL { try? WidgetStore.accept(url) }
            return original(delegate, launchSelector, application, options)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }
    guard let sceneDelegate = NSClassFromString("TaoSceneDelegate") else { return }
    let sceneSelector = #selector(UISceneDelegate.scene(_:willConnectTo:options:))
    if let method = class_getInstanceMethod(sceneDelegate, sceneSelector) {
        typealias Connect = @convention(c) (AnyObject, Selector, UIScene, UISceneSession, UIScene.ConnectionOptions) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Connect.self)
        let replacement: @convention(block) (AnyObject, UIScene, UISceneSession, UIScene.ConnectionOptions) -> Void = { delegate, scene, session, options in
            for context in options.urlContexts { try? WidgetStore.accept(context.url) }
            original(delegate, sceneSelector, scene, session, options)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }
}

final class HongsiIOSPlugin: Plugin, QLPreviewControllerDataSource, QLPreviewControllerDelegate, UIDocumentPickerDelegate {
    private var previewURL: URL?
    private var scopedPreviewURL: URL?
    @MainActor private lazy var location = HongsiLocation(useLastKnown: true)
    private var mapTracking: MapTracking?
    private var updater: HongsiAppUpdate?
    private weak var studentCardWebView: WKWebView?
    private var previousBrightness: (screen: UIScreen, level: CGFloat)?

    @objc override func load(webview: WKWebView) {
        studentCardWebView = webview
        Task { @MainActor in if UIApplication.shared.applicationState == .active { location.prepare() } }
        NotificationCenter.default.addObserver(self, selector: #selector(attendanceBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(studentCardPause), name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(studentCardResume), name: UIApplication.didBecomeActiveNotification, object: nil)
    }
    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func attendanceBackground() {
        Task { @MainActor in location.cancel() }
    }
    @objc private func studentCardPause() {
        restoreBrightness()
        Task { @MainActor in mapTracking?.pause() }
        studentCardWebView?.evaluateJavaScript("window.dispatchEvent(new Event('hongsi-pause'))", completionHandler: nil)
    }
    @objc private func studentCardResume() {
        Task { @MainActor in mapTracking?.resume(); location.prepare() }
        studentCardWebView?.evaluateJavaScript("window.dispatchEvent(new Event('hongsi-resume'))", completionHandler: nil)
    }
    private func restoreBrightness() {
        guard let previous = previousBrightness else { return }
        previous.screen.brightness = previous.level
        previousBrightness = nil
    }

    @objc func setStudentCardBrightness(_ invoke: Invoke) {
        DispatchQueue.main.async { [self] in
            operation(invoke) {
                let value = try invoke.parseArgs(ValueArgs.self).value
                guard let level = Double(value) else { restoreBrightness(); return }
                guard UIApplication.shared.applicationState == .active,
                      let screen = studentCardWebView?.window?.windowScene?.screen else { return }
                if previousBrightness == nil { previousBrightness = (screen, screen.brightness) }
                screen.brightness = CGFloat(level)
            }
        }
    }

    @objc func studentCardContext(_ invoke: Invoke) {
        DispatchQueue.main.async { [self] in
            guard let webview = studentCardWebView else { invoke.reject("학생증 QR을 준비하지 못했어요."); return }
            webview.evaluateJavaScript("navigator.userAgent") { agent, error in
                guard error == nil, let agent = agent as? String else { invoke.reject("학생증 QR을 준비하지 못했어요."); return }
                let preferences = UserDefaults.standard
                let key = "hongsi.student-card.device-id"
                let deviceId = preferences.string(forKey: key) ?? UUID().uuidString
                preferences.set(deviceId, forKey: key)
                invoke.resolve([
                    "platform": "ios", "deviceId": deviceId,
                    "userAgent": agent + " Heyoung/1.6.2",
                    "localeVersion": preferences.string(forKey: "hongsi.student-card.locale-version") ?? "",
                    "active": UIApplication.shared.applicationState == .active
                ])
            }
        }
    }
    @objc func saveStudentCardLocale(_ invoke: Invoke) {
        operation(invoke) {
            let value = try invoke.parseArgs(ValueArgs.self).value
            if !value.isEmpty && value.count <= 128 { UserDefaults.standard.set(value, forKey: "hongsi.student-card.locale-version") }
        }
    }

    private func operation(_ invoke: Invoke, _ block: () throws -> Void) {
        do { try block(); invoke.resolve() }
        catch { invoke.reject(error.localizedDescription) }
    }
    @objc func syncWidget(_ invoke: Invoke) {
        operation(invoke) { try WidgetStore.replace(invoke.parseArgs(ValueArgs.self).value); WidgetCenter.shared.reloadAllTimelines() }
    }
    @objc func setWidgetTheme(_ invoke: Invoke) {
        operation(invoke) { try WidgetStore.setTheme(invoke.parseArgs(ValueArgs.self).value); WidgetCenter.shared.reloadAllTimelines() }
    }
    @objc func takeWidgetIntent(_ invoke: Invoke) {
        do { invoke.resolve(try WidgetStore.takeIntent()) } catch { invoke.reject(error.localizedDescription) }
    }
    @objc func acceptWidgetUrl(_ invoke: Invoke) {
        operation(invoke) {
            guard let url = URL(string: try invoke.parseArgs(ValueArgs.self).value) else { return }
            try WidgetStore.accept(url)
        }
    }
    @objc func loadCredentials(_ invoke: Invoke) {
        do { invoke.resolve(["secret": try Credentials.read() as Any? ?? NSNull()]) }
        catch { invoke.reject(error.localizedDescription) }
    }
    @objc func saveCredentials(_ invoke: Invoke) {
        operation(invoke) { try Credentials.write(invoke.parseArgs(ValueArgs.self).value) }
    }
    @objc func clearCredentials(_ invoke: Invoke) {
        operation(invoke) {
            try Credentials.write(nil); try WidgetStore.replace(""); WidgetCenter.shared.reloadAllTimelines()
        }
    }
    @objc func locationPermission(_ invoke: Invoke) {
        Task { @MainActor in
            do {
                let action = try invoke.parseArgs(ValueArgs.self).value
                if action == "settings" {
                    guard let url = URL(string: UIApplication.openSettingsURLString), await UIApplication.shared.open(url) else {
                        invoke.reject("기기 설정을 열지 못했어요."); return
                    }
                }
                let permission = action == "request" || action == "precise" ? try await location.requestPermission() : location.permission
                invoke.resolve(["permission": permission, "precise": location.precise])
            } catch { invoke.reject(error.localizedDescription) }
        }
    }
    @objc func currentLocation(_ invoke: Invoke) {
        Task { @MainActor in
            do {
                let result = try await location.locate(requestPermission: true)
                invoke.resolve(["latitude": result.coordinate.latitude, "longitude": result.coordinate.longitude, "accuracy": result.horizontalAccuracy])
            } catch { invoke.reject(error.localizedDescription) }
        }
    }
    @objc func mapTracking(_ invoke: Invoke) {
        Task { @MainActor in
            do {
                let args = try invoke.parseArgs(MapTrackingArgs.self)
                if mapTracking == nil { mapTracking = MapTracking() }
                var available = true
                switch args.action {
                case "start":
                    guard let events = args.events else { invoke.reject("위치 요청을 확인해 주세요."); return }
                    mapTracking!.start(events)
                case "stop": mapTracking!.stop()
                case "heading-on": available = mapTracking!.setHeading(true)
                case "heading-off": available = mapTracking!.setHeading(false)
                default: invoke.reject("위치 요청을 확인해 주세요."); return
                }
                invoke.resolve(["headingAvailable": available])
            } catch { invoke.reject(error.localizedDescription) }
        }
    }
    @objc func appUpdate(_ invoke: Invoke) {
        Task { @MainActor in
            do {
                let action = try invoke.parseArgs(ValueArgs.self).value
                if updater == nil { updater = HongsiAppUpdate() }
                invoke.resolve(try await updater!.perform(action))
            } catch { invoke.reject((error as? WidgetFailure)?.localizedDescription ?? "업데이트 정보를 확인하지 못했어요.") }
        }
    }
    private func checkedFile(_ path: String) throws -> URL {
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("홍시", isDirectory: true).resolvingSymlinksInPath()
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard file.path.hasPrefix(directory.path + "/"), FileManager.default.fileExists(atPath: file.path),
              (try file.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else { throw WidgetFailure("파일이 없어요.") }
        return file
    }
    private func presenter() throws -> UIViewController {
        guard var controller = manager.viewController else { throw WidgetFailure("파일이나 링크를 열지 못했어요.") }
        while let presented = controller.presentedViewController { controller = presented }
        return controller
    }
    @objc func openFile(_ invoke: Invoke) {
        DispatchQueue.main.async { [self] in
            operation(invoke) {
                previewURL = try checkedFile(invoke.parseArgs(ValueArgs.self).value)
                let preview = QLPreviewController(); preview.dataSource = self; preview.delegate = self
                try presenter().present(preview, animated: true)
            }
        }
    }
    @objc func revealFile(_ invoke: Invoke) {
        DispatchQueue.main.async { [self] in
            operation(invoke) {
                let file = try checkedFile(invoke.parseArgs(ValueArgs.self).value)
                let controller = try presenter()
                let browser = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
                browser.directoryURL = file.deletingLastPathComponent()
                browser.shouldShowFileExtensions = true
                browser.delegate = self
                controller.present(browser, animated: true)
            }
        }
    }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        scopedPreviewURL?.stopAccessingSecurityScopedResource()
        scopedPreviewURL = url.startAccessingSecurityScopedResource() ? url : nil
        previewURL = url
        controller.dismiss(animated: true) { [self] in
            guard let presenter = try? presenter() else {
                scopedPreviewURL?.stopAccessingSecurityScopedResource(); scopedPreviewURL = nil; return
            }
            let preview = QLPreviewController(); preview.dataSource = self; preview.delegate = self
            presenter.present(preview, animated: true)
        }
    }
    func previewControllerDidDismiss(_ controller: QLPreviewController) {
        scopedPreviewURL?.stopAccessingSecurityScopedResource(); scopedPreviewURL = nil; previewURL = nil
    }
    @objc func openUrl(_ invoke: Invoke) {
        do {
            let value = try invoke.parseArgs(ValueArgs.self).value
            guard value.count < 16384, let url = URL(string: value), ["https", "http"].contains(url.scheme), url.host != nil else {
                throw WidgetFailure("열 수 없는 주소예요.")
            }
            DispatchQueue.main.async {
                UIApplication.shared.open(url, options: [:]) { opened in
                    if opened { invoke.resolve() } else { invoke.reject("파일이나 링크를 열지 못했어요.") }
                }
            }
        } catch { invoke.reject(error.localizedDescription) }
    }
    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { previewURL == nil ? 0 : 1 }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { previewURL! as NSURL }
}

@_cdecl("init_plugin_hongsi_ios")
func initPlugin() -> Plugin { HongsiIOSPlugin() }
