import EventKit
import UIKit
import UserNotifications
import WebKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ app: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let c = UISceneConfiguration(name: nil, sessionRole: session.role)
        c.delegateClass = SceneDelegate.self
        return c
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let w = UIWindow(windowScene: scene)
        w.rootViewController = WebController()
        w.makeKeyAndVisible()
        window = w
    }
}

/// Serves the bundled page from a fixed address, so what it saves stays under the same origin.
final class Files: NSObject, WKURLSchemeHandler {
    func webView(_ v: WKWebView, start task: WKURLSchemeTask) {
        let url = task.request.url!
        let name = url.lastPathComponent.isEmpty || url.path == "/" ? "index.html" : url.lastPathComponent
        let file = Bundle.main.bundleURL.appendingPathComponent("Web").appendingPathComponent(name)
        let types = ["html": "text/html; charset=utf-8", "png": "image/png"]
        guard let data = try? Data(contentsOf: file) else {
            task.didReceive(HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
            return task.didFinish()
        }
        let head = ["Content-Type": types[file.pathExtension] ?? "application/octet-stream", "Content-Length": "\(data.count)"]
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: head)!)
        task.didReceive(data)
        task.didFinish()
    }
    func webView(_ v: WKWebView, stop task: WKURLSchemeTask) {}
}

final class WebController: UIViewController, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
    private var web: WKWebView!
    private let store = EKEventStore()

    override func loadView() {
        let c = WKWebViewConfiguration()
        c.setURLSchemeHandler(Files(), forURLScheme: "shiurim")
        c.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "native")
        web = WKWebView(frame: .zero, configuration: c)
        web.uiDelegate = self
        web.navigationDelegate = self
        web.isOpaque = false
        web.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? .black : UIColor(red: 0.99, green: 0.95, blue: 0.965, alpha: 1) }
        web.scrollView.contentInsetAdjustmentBehavior = .never
        view = web
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        web.load(URLRequest(url: URL(string: "shiurim://app/index.html")!))
    }

    // MARK: messages from the page

    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage,
                               replyHandler reply: @escaping (Any?, String?) -> Void) {
        guard let b = message.body as? [String: Any], let t = b["t"] as? String else { return reply(nil, "bad message") }
        switch t {
        case "event": addEvent(b, reply)
        case "share": share([b["text"] as? String ?? ""], reply)
        case "file":
            let name = (b["name"] as? String ?? "backup.json").replacingOccurrences(of: "/", with: "-")
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            do {
                try (b["text"] as? String ?? "").write(to: url, atomically: true, encoding: .utf8)
                share([url], reply)
            } catch { reply(nil, error.localizedDescription) }
        case "notify": notify(b["list"] as? [[String: Any]] ?? []); reply(true, nil)
        case "look":
            let m = b["m"] as? String
            view.window?.overrideUserInterfaceStyle = m == "dark" ? .dark : m == "light" ? .light : .unspecified
            reply(true, nil)
        default: reply(nil, "unknown message")
        }
    }

    private func date(_ v: Any?) -> Date? { (v as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } }

    private func addEvent(_ b: [String: Any], _ reply: @escaping (Any?, String?) -> Void) {
        guard let start = date(b["start"]), let end = date(b["end"]) else { return reply(nil, "bad dates") }
        let save: (Bool, Error?) -> Void = { ok, _ in
            DispatchQueue.main.async {
                guard ok else { return reply(nil, "denied") }
                let e = EKEvent(eventStore: self.store)
                e.title = b["title"] as? String
                e.startDate = start
                e.endDate = end
                if let n = b["note"] as? String, !n.isEmpty { e.notes = n }
                if b["weekly"] as? Bool == true {
                    e.addRecurrenceRule(EKRecurrenceRule(recurrenceWith: .weekly, interval: 1, end: nil))
                }
                e.addAlarm(EKAlarm(relativeOffset: -1800))
                e.calendar = self.store.defaultCalendarForNewEvents
                do { try self.store.save(e, span: .futureEvents, commit: true); reply(true, nil) }
                catch { reply(nil, error.localizedDescription) }
            }
        }
        if #available(iOS 17.0, *) { store.requestWriteOnlyAccessToEvents(completion: save) }
        else { store.requestAccess(to: .event, completion: save) }
    }

    private func share(_ items: [Any], _ reply: @escaping (Any?, String?) -> Void) {
        let s = UIActivityViewController(activityItems: items, applicationActivities: nil)
        s.completionWithItemsHandler = { _, done, _, _ in reply(done, nil) }
        s.popoverPresentationController?.sourceView = view
        present(s, animated: true)
    }

    private func notify(_ list: [[String: Any]]) {
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        guard !list.isEmpty else { return }
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            guard ok else { return }
            for n in list {
                guard let id = n["id"] as? String, let ms = n["at"] as? NSNumber else { continue }
                let wait = ms.doubleValue / 1000 - Date().timeIntervalSince1970
                guard wait > 1 else { continue }
                let c = UNMutableNotificationContent()
                c.title = n["title"] as? String ?? ""
                c.body = n["body"] as? String ?? ""
                c.sound = .default
                center.add(UNNotificationRequest(identifier: id, content: c,
                    trigger: UNTimeIntervalNotificationTrigger(timeInterval: wait, repeats: false)))
            }
        }
    }

    // MARK: links and dialogs

    func webView(_ v: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let u = a.request.url, u.scheme == "https" else { return decisionHandler(a.request.url?.scheme == "shiurim" ? .allow : .cancel) }
        UIApplication.shared.open(u)
        decisionHandler(.cancel)
    }

    func webView(_ v: WKWebView, runJavaScriptConfirmPanelWithMessage m: String, initiatedByFrame f: WKFrameInfo, completionHandler done: @escaping (Bool) -> Void) {
        let a = UIAlertController(title: nil, message: m, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "ביטול", style: .cancel) { _ in done(false) })
        a.addAction(UIAlertAction(title: "המשך", style: .default) { _ in done(true) })
        present(a, animated: true)
    }
}
