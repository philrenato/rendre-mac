import AppKit
import UniformTypeIdentifiers
import WebKit

/// The Wriggler app (Contents/Resources/wriggler, vendor/wriggler/web) in a window of its own: a WKWebView on
/// wriggler://app/index.html#link=<id>, served from the bundled folder by a scheme handler (module scripts need an
/// origin). Wriggler's link code runs unmodified: a script put in before the page's own gives it a BroadcastChannel
/// named 'rendre-wriggler-link' whose messages travel to the app through the `rendreLink` message handler (one JSON
/// string, ArrayBuffers as {"__b64": ...}), and the app's answers come back through window.__rendreLinkDeliver.
/// Every other channel name is the browser's own.
@MainActor
final class WrigglerWindow: NSWindowController, NSWindowDelegate, WKScriptMessageHandler, WKUIDelegate, WKNavigationDelegate, WKDownloadDelegate {
    static let scheme = "wriggler"
    static let channel = "rendre-wriggler-link"

    let link: String
    let webView: WKWebView
    /// A message from the page (its JSON text); the window's own close.
    var onMessage: ((String) -> Void)?
    var onClose: (() -> Void)?
    private var closing = false
    /// Held while on screen: the document may close first, and the window stays with the result Wriggler holds (its downloads still save).
    private static var open: Set<WrigglerWindow> = []

    static var available: Bool { FileManager.default.fileExists(atPath: AppPaths.wriggler.appendingPathComponent("index.html").path) }

    init(link: String, title: String) {
        self.link = link
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(WrigglerFiles(root: AppPaths.wriggler), forURLScheme: Self.scheme)
        cfg.websiteDataStore = .nonPersistent()
        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(source: Self.bridge, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        cfg.userContentController = ucc
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: cfg)
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800), styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = title
        w.contentView = webView
        w.minSize = NSSize(width: 720, height: 480)
        w.isReleasedWhenClosed = false
        w.center()
        super.init(window: w)
        w.delegate = self
        ucc.add(WeakHandler(self), name: "rendreLink")
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.setAccessibilityLabel("Wriggler")
        Self.open.insert(self)
        var c = URLComponents()
        c.scheme = Self.scheme; c.host = "app"; c.path = "/index.html"; c.fragment = "link=" + link
        webView.load(URLRequest(url: c.url!))
    }
    required init?(coder: NSCoder) { fatalError() }

    /// A message to the page, as its channel delivers one.
    func deliver(_ json: String) {
        guard !closing else { return }
        webView.callAsyncJavaScript("window.__rendreLinkDeliver && window.__rendreLinkDeliver(s); return true;", arguments: ["s": json], in: nil, in: .page) { _ in }
    }

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        // only the bundled page's own main frame speaks for the link
        guard message.webView === webView, message.frameInfo.isMainFrame, message.frameInfo.securityOrigin.protocol == Self.scheme,
              let s = message.body as? String else { return }
        onMessage?(s)
    }

    func shutdown() {
        guard !closing else { return }
        closing = true
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "rendreLink")
        webView.stopLoading()
        close()
        Self.open.remove(self)
        onClose?()
        onClose = nil; onMessage = nil
    }

    func windowWillClose(_ notification: Notification) {
        guard !closing else { return }
        closing = true
        Self.open.remove(self)
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "rendreLink")
        onClose?()
        onClose = nil; onMessage = nil
    }

    // window.close() from the page
    func webViewDidClose(_ webView: WKWebView) { shutdown() }

    // links out of the app open in the person's browser; the app's own files stay here
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        if action.shouldPerformDownload { decisionHandler(.download); return }
        guard let u = action.request.url else { decisionHandler(.cancel); return }
        if u.scheme == Self.scheme || u.scheme == "blob" || u.scheme == "data" || u.scheme == "about" { decisionHandler(.allow); return }
        if action.navigationType == .linkActivated, ["http", "https"].contains(u.scheme ?? "") { NSWorkspace.shared.open(u) }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }

    /// Wriggler's Download buttons: a save panel names the file (a script run saves nothing).
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping @MainActor (URL?) -> Void) {
        guard TestScript.path == nil, let w = window else { completionHandler(nil); return }
        let p = NSSavePanel()
        p.nameFieldStringValue = suggestedFilename
        if let t = UTType(filenameExtension: (suggestedFilename as NSString).pathExtension) { p.allowedContentTypes = [t] }
        p.beginSheetModal(for: w) { r in
            MainActor.assumeIsolated {
                guard r == .OK, let u = p.url else { completionHandler(nil); return }
                try? FileManager.default.removeItem(at: u)
                completionHandler(u)
            }
        }
    }

    /// The channel the page's link code opens, ahead of the page's own scripts.
    static let bridge = """
    (() => {
      const NAME = 'rendre-wriggler-link', Native = window.BroadcastChannel, open = new Set();
      const toB64 = (buf) => { const u = new Uint8Array(buf); let s = ''; for (let i = 0; i < u.length; i += 32768) s += String.fromCharCode.apply(null, u.subarray(i, i + 32768)); return btoa(s); };
      const fromB64 = (s) => { const b = atob(s), u = new Uint8Array(b.length); for (let i = 0; i < b.length; i++) u[i] = b.charCodeAt(i); return u.buffer; };
      const enc = (m) => JSON.stringify(m, (k, v) => {
        if (v instanceof ArrayBuffer) return { __b64: toB64(v) };
        if (ArrayBuffer.isView(v)) return { __b64: toB64(v.buffer.slice(v.byteOffset, v.byteOffset + v.byteLength)) };
        return v;
      });
      const dec = (s) => { const m = JSON.parse(s); if (m && typeof m === 'object') for (const k of Object.keys(m)) { const v = m[k]; if (v && typeof v === 'object' && typeof v.__b64 === 'string' && Object.keys(v).length === 1) m[k] = fromB64(v.__b64); } return m; };
      class LinkChannel extends EventTarget {
        constructor(name) { super(); this.name = NAME; this.onmessage = null; this.closed = false; open.add(this); }
        postMessage(m) {
          if (this.closed) throw new DOMException('the channel is closed', 'InvalidStateError');
          const s = enc(m);
          window.webkit.messageHandlers.rendreLink.postMessage(s);
          // as a BroadcastChannel does: the page's other channels on the name hear it too
          const copy = dec(s);
          for (const c of [...open]) if (c !== this) setTimeout(() => c._hear(copy), 0);
        }
        close() { this.closed = true; open.delete(this); }
        _hear(data) { if (this.closed) return; const e = new MessageEvent('message', { data }); if (typeof this.onmessage === 'function') this.onmessage(e); this.dispatchEvent(e); }
      }
      window.BroadcastChannel = function BroadcastChannel(name) {
        if (String(name) === NAME) return new LinkChannel(name);
        if (!Native) throw new TypeError('BroadcastChannel is not available');
        return new Native(name);
      };
      Object.defineProperty(window, '__rendreLinkDeliver', { value: (s) => { const m = dec(s); for (const c of [...open]) c._hear(m); }, writable: false });
    })();
    """
}

/// The page's message handler, held weakly: the user content controller keeps its handlers alive.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ t: WKScriptMessageHandler) { target = t }
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(ucc, didReceive: message)
    }
}

/// wriggler://app/<path>: the bundled Wriggler folder's files, nothing outside it.
final class WrigglerFiles: NSObject, WKURLSchemeHandler {
    let root: URL
    init(root: URL) { self.root = root.standardizedFileURL }

    static func mime(_ ext: String) -> String {
        switch ext.lowercased() {
        case "html": return "text/html"
        case "js", "mjs": return "text/javascript"
        case "css": return "text/css"
        case "json": return "application/json"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "glb": return "model/gltf-binary"
        case "txt": return "text/plain"
        default: return "application/octet-stream"
        }
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, url.host == "app" else { task.didFailWithError(URLError(.badURL)); return }
        let rel = url.path.hasPrefix("/") ? String(url.path.dropFirst()) : url.path
        let file = root.appendingPathComponent(rel.isEmpty ? "index.html" : rel).standardizedFileURL
        guard file.path.hasPrefix(root.path + "/"), let data = FileManager.default.contents(atPath: file.path) else {
            let r = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/plain"])!
            task.didReceive(r); task.didReceive(Data("not found".utf8)); task.didFinish()
            return
        }
        let type = Self.mime(file.pathExtension) + (["html", "js", "mjs", "css", "json", "svg", "txt"].contains(file.pathExtension.lowercased()) ? "; charset=utf-8" : "")
        let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                headerFields: ["Content-Type": type, "Content-Length": String(data.count), "Cache-Control": "no-store"])!
        task.didReceive(r)
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}
