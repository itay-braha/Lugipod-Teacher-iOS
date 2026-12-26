import Combine
import SafariServices
import SwiftUI
import WebKit

/// A Lugipod website page inside the app, for the screens that are not native yet (the lesson room,
/// SOS, vault, ...). The user agent tells the page it is in the app, so the lesson room hands the
/// voice and the screen share to the native client.
struct WebShell: UIViewRepresentable {
    /// nil for a page opened on top of another: it neither drives the lesson's call nor takes its events.
    let call: CallManager?
    let request: URLRequest
    /// Which page it is, for loading it again after iOS closed it.
    let path: String
    /// The page is a server error, was refused, or could not be reached at all.
    let onFailure: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(call: call, path: path) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.applicationNameForUserAgent = "LugipodTeacherApp/2"
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(WeakHandler(context.coordinator), name: "lugipod")
        // The native client plays the room's audio (it keeps working in the background).
        // The page's own copy is silenced so students are not heard twice.
        config.userContentController.addUserScript(WKUserScript(
            source: Self.silencePageAudio, injectionTime: .atDocumentEnd, forMainFrameOnly: false))

        let web = WKWebView(frame: .zero, configuration: config)
        web.allowsBackForwardNavigationGestures = true
        web.uiDelegate = context.coordinator
        web.navigationDelegate = context.coordinator
        #if DEBUG
        web.isInspectable = true
        #endif
        context.coordinator.web = web
        context.coordinator.onFailure = onFailure
        web.load(request)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) { context.coordinator.onFailure = onFailure }

    /// Mutes audio and video elements, only inside the Daily frame.
    static let silencePageAudio = """
    (function () {
      if (!/daily\\.co$/.test(location.hostname)) return;
      setInterval(function () {
        document.querySelectorAll('audio,video').forEach(function (m) { m.muted = true; });
      }, 700);
    })();
    """

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKUIDelegate, WKNavigationDelegate {
        private let call: CallManager?
        private let path: String
        var onFailure: () -> Void = {}
        weak var web: WKWebView?
        /// When the page's process was last closed by iOS, so a page that keeps dying ends on "try again" and not in a loop.
        private var deaths: [Date] = []
        private let share = ShareLauncher()
        private var tokenWatch: AnyCancellable?

        init(call: CallManager?, path: String) {
            self.call = call
            self.path = path
            super.init()
            call?.onEvent = { [weak self] detail in self?.dispatch(detail) }
            // After every token refresh, hand the fresh tokens to the page too (cookie only, no navigation): the page and the app share
            // one login, and a copy two refreshes behind would make Supabase revoke it (see /api/native/web-login).
            tokenWatch = AuthStore.shared.$tokenGeneration.dropFirst().sink { [weak self] _ in
                Task { @MainActor in await self?.syncSession() }
            }
        }

        func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let call, let msg = BridgeMessage(body: message.body) else { return }
            Task { @MainActor in
                switch msg {
                case .startCall(let kind, let ref): await call.start(kind: kind, ref: ref)
                case .endCall: call.stop()
                case .startShare: if let web { share.present(in: web) }
                case .stopShare: call.stopShare()
                }
            }
        }

        // Our pages and the lesson's video room open the camera without asking again; anybody else has to ask.
        func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                     initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                     decisionHandler: @escaping (WKPermissionDecision) -> Void) {
            let host = origin.host.lowercased()
            let ours = ["lugipod.com", "daily.co"].contains { host == $0 || host.hasSuffix("." + $0) }
            decisionHandler(ours ? .grant : .prompt)
        }

        // target="_blank" links (a lesson file, a question's solution) open on top of the page, with a way back. Our own pages open
        // signed in; anything else opens in Safari's viewer, which does not know the app's login.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            guard navigationAction.targetFrame == nil, let url = navigationAction.request.url else { return nil }
            var top = webView.window?.rootViewController
            while let presented = top?.presentedViewController { top = presented }
            if let path = WebLogin.ownPath(url) {
                let page = UIHostingController(rootView: WebScreen(path: path, onTop: true)
                    .environmentObject(CallManager()).environment(\.layoutDirection, .rightToLeft))
                page.modalPresentationStyle = .pageSheet
                top?.present(page, animated: true)
            } else if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                let viewer = SFSafariViewController(url: url)
                viewer.dismissButtonStyle = .done
                top?.present(viewer, animated: true)
            } else {
                UIApplication.shared.open(url)      // a phone number, WhatsApp
            }
            return nil
        }

        // A server error page (or a refused sign-in) is not a page: show "try again" instead.
        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
            guard navigationResponse.isForMainFrame, let response = navigationResponse.response as? HTTPURLResponse else { return .allow }
            let signInRefused = response.statusCode >= 400 && response.url?.path == "/api/native/web-login"
            guard response.statusCode >= 500 || signInRefused else { return .allow }
            onFailure()
            return .cancel
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            // Not failures: a navigation replaced by another one, or one turned away on purpose. A later link that did not open leaves
            // the page that is already there.
            let e = error as NSError
            if e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled { return }
            if e.domain == "WebKitErrorDomain" && e.code == 102 { return }
            if webView.url == nil || webView.url?.path.hasPrefix("/api/") == true { onFailure() }
        }

        // iOS may close the page of an app that waits in the background; without this it comes back blank. It is loaded again through a
        // fresh sign-in, on the page it was on.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            let now = Date()
            deaths = deaths.filter { now.timeIntervalSince($0) < 60 } + [now]
            guard deaths.count <= 3 else { onFailure(); return }
            let next = webView.url.flatMap(WebLogin.ownPath) ?? path
            Task { @MainActor [weak self, weak webView] in
                do { webView?.load(try await WebLogin.request(next: next)) } catch { self?.onFailure() }
            }
        }

        /// Rewrites the page's session cookie with the app's fresh tokens (POST /api/native/web-login with sync=1 → 204, no navigation).
        private func syncSession() async {
            guard let web, web.url?.host == API.baseURL.host,
                  let tokens = try? await AuthStore.shared.sessionTokens(),
                  let args = try? JSONSerialization.data(withJSONObject: [tokens.access, tokens.refresh]),
                  let json = String(data: args, encoding: .utf8) else { return }
            web.evaluateJavaScript(WebLogin.syncScript(json), completionHandler: nil)
        }

        private func dispatch(_ detail: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: detail),
                  let json = String(data: data, encoding: .utf8) else { return }
            DispatchQueue.main.async {
                self.web?.evaluateJavaScript(
                    "window.dispatchEvent(new CustomEvent('lugipod-native',{detail:\(json)}))")
            }
        }
    }

    /// WKUserContentController retains its handlers; this breaks the cycle.
    private final class WeakHandler: NSObject, WKScriptMessageHandler {
        weak var target: WKScriptMessageHandler?
        init(_ target: WKScriptMessageHandler) { self.target = target }
        func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
            target?.userContentController(ucc, didReceive: message)
        }
    }
}

/// Builds the request that signs the web view in with the native session, then lands on `path`.
enum WebLogin {
    /// The path and query of a page of our own site; nil for any other site and for the site's API.
    static func ownPath(_ url: URL) -> String? {
        guard url.scheme == "https", url.host == API.baseURL.host, !url.path.hasPrefix("/api/"),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path = parts.percentEncodedPath.isEmpty ? "/" : parts.percentEncodedPath
        return path + (parts.percentEncodedQuery.map { "?\($0)" } ?? "")
    }

    static func request(next path: String) async throws -> URLRequest {
        let tokens = try await AuthStore.shared.sessionTokens()
        var req = URLRequest(url: API.baseURL.appendingPathComponent("api/native/web-login"))
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formBody(["access_token": tokens.access, "refresh_token": tokens.refresh, "next": path])
        return req
    }

    /// JavaScript that re-sends [access, refresh] (a JSON array literal) to /api/native/web-login in sync mode from inside the page.
    static func syncScript(_ tokensJSON: String) -> String {
        """
        (function (t) {
          var f = new URLSearchParams();
          f.set('access_token', t[0]); f.set('refresh_token', t[1]); f.set('sync', '1');
          fetch('/api/native/web-login', { method: 'POST', body: f, credentials: 'same-origin' }).catch(function () {});
        })(\(tokensJSON));
        """
    }

    static func formBody(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let pairs = fields.map { k, v in
            "\(k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")"
        }
        return pairs.sorted().joined(separator: "&").data(using: .utf8) ?? Data()
    }
}
