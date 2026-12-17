import SwiftUI
import WebKit
import CryptoKit

@main
struct RabaiSeeApp: App {
    var body: some Scene {
        WindowGroup {
            GameView()
                .ignoresSafeArea()
                .statusBarHidden(true)
                .persistentSystemOverlays(.hidden)
                .defersSystemGestures(on: .all)
        }
    }
}

struct GameView: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(context.coordinator.files, forURLScheme: "game")
        config.userContentController.add(context.coordinator, name: "pitch")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.scrollView.isScrollEnabled = false
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.allowsLinkPreview = false
        context.coordinator.view = view
        context.coordinator.start()
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let files = GameFiles()
        weak var view: WKWebView?

        override init() {
            super.init()
            NotificationCenter.default.addObserver(self, selector: #selector(becameActive),
                                                   name: UIApplication.didBecomeActiveNotification, object: nil)
        }

        func start() {
            files.version = GameStore.activeVersion
            // Same address every time, so saved drawings are kept between versions.
            view?.load(URLRequest(url: URL(string: "game://local/index.html")!,
                                  cachePolicy: .reloadIgnoringLocalCacheData))
        }

        @objc func becameActive() {
            if view != nil, GameStore.activeVersion != files.version { start() }
            Task { await GameStore.checkForUpdate() }
        }

        // The "Check for updates" button in the picture menu.
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "pitch", message.body as? String == "check" else { return }
            Task { @MainActor in
                switch await GameStore.checkForUpdate() {
                case .updated: self.start()
                case .current: self.tell("Up to date")
                case .failed: self.tell("Could not check. Try again")
                }
            }
        }

        private func tell(_ text: String) {
            view?.evaluateJavaScript("window.pitchStatus && window.pitchStatus('\(text)')", completionHandler: nil)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { start() }

        // If a downloaded version does not start, go back to the one built into the app.
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let version = files.version
            guard version != GameStore.bundledVersion else {
                GameStore.removeOldVersions(keeping: GameStore.activeVersion)
                return
            }
            webView.evaluateJavaScript("document.querySelectorAll('#grid button').length") { result, _ in
                if ((result as? Int) ?? 0) == 0 {
                    GameStore.reject(version)
                    self.start()
                } else {
                    GameStore.removeOldVersions(keeping: version)
                }
            }
        }
    }
}

/// Keeps downloaded versions of the game. Drawings are never sent anywhere.
enum GameStore {
    static let bundledVersion = 14
    static let source = URL(string: "https://raw.githubusercontent.com/brry44by8m-hub/pitch/main/")!
    static let allowed: Set<String> = ["index.html", "hard.js"]
    private static var busy = false

    enum Outcome { case updated, current, failed }

    struct Manifest: Decodable {
        let version: Int
        let files: [String: String]
    }

    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("game", isDirectory: true)
    }

    static func folder(_ version: Int) -> URL { folder.appendingPathComponent("v\(version)", isDirectory: true) }

    static var activeVersion: Int {
        let v = UserDefaults.standard.integer(forKey: "installedVersion")
        let ready = allowed.allSatisfy { FileManager.default.fileExists(atPath: folder(v).appendingPathComponent($0).path) }
        return v > bundledVersion && ready ? v : bundledVersion
    }

    static func file(_ name: String, version: Int) -> URL? {
        guard allowed.contains(name) else { return nil }
        return version == bundledVersion
            ? Bundle.main.url(forResource: name, withExtension: nil)
            : folder(version).appendingPathComponent(name)
    }

    static func reject(_ version: Int) {
        UserDefaults.standard.set(version, forKey: "rejectedVersion")
        UserDefaults.standard.removeObject(forKey: "installedVersion")
    }

    /// Deletes downloaded versions that are no longer used. Drawings live elsewhere and are not touched.
    static func removeOldVersions(keeping version: Int) {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for item in items where item.lastPathComponent.hasPrefix("v") && item.lastPathComponent != "v\(version)" {
            if let n = Int(item.lastPathComponent.dropFirst()), n < version { try? FileManager.default.removeItem(at: item) }
        }
    }

    private static func fetch(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    private static func download(_ path: String) async throws -> Data {
        try await fetch(URLRequest(url: source.appendingPathComponent(path),
                                   cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30))
    }

    /// GitHub's API sees a new version within about a minute; the plain file address can lag by five.
    private static func latest() async throws -> Manifest {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/brry44by8m-hub/pitch/contents/version.json?ref=main")!,
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
        if let data = try? await fetch(request), let manifest = try? JSONDecoder().decode(Manifest.self, from: data) {
            return manifest
        }
        return try JSONDecoder().decode(Manifest.self, from: try await download("version.json"))
    }

    @MainActor
    @discardableResult
    static func checkForUpdate() async -> Outcome {
        guard !busy else { return .failed }
        busy = true
        defer { busy = false }
        do {
            let manifest = try await latest()
            guard manifest.version > activeVersion,
                  manifest.version != UserDefaults.standard.integer(forKey: "rejectedVersion"),
                  Set(manifest.files.keys) == allowed else { return .current }
            var ready: [String: Data] = [:]
            for (name, expected) in manifest.files {
                let data = try await download("v\(manifest.version)/\(name)")
                let sum = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                guard sum == expected else { return .failed }
                ready[name] = data
            }
            let target = folder(manifest.version)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            for (name, data) in ready { try data.write(to: target.appendingPathComponent(name), options: .atomic) }
            UserDefaults.standard.set(manifest.version, forKey: "installedVersion")
            return .updated
        } catch {
            // No internet or a partial download: keep playing the version already here.
            return .failed
        }
    }
}

/// Serves the game's files from inside the iPad.
final class GameFiles: NSObject, WKURLSchemeHandler {
    var version = GameStore.bundledVersion

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url,
              let file = GameStore.file(url.lastPathComponent, version: version),
              let data = try? Data(contentsOf: file) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let type = url.pathExtension == "js" ? "text/javascript" : "text/html"
        let headers = ["Content-Type": "\(type); charset=utf-8", "Cache-Control": "no-store"]
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}
