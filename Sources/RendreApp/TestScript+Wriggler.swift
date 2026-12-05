import AppKit
import WebKit

/// The script's hold on the Wriggler link: the window a link opened is driven through its own page.
///   wriggler {do: "open", parts?: [index]} — Send to Wriggler on those parts (the selection when absent); records `link`
///   (`link` "last", or absent: the link opened last)
///   wriggler {do: "wait", link, js, seconds?} — evaluates `js` in the link's page until it is truthy; records `value`
///   wriggler {do: "eval", link, js} — one evaluation (a promise is awaited); records `value`
///   wriggler {do: "close", link} — the window's close button
///   wriggler {do: "state"} — the links (open, closed, window), the acks Rendre sent, and what each `part` carried
extension TestScript {
    func wrigglerStep(_ a: [String: Any], _ rec: inout [String: Any], _ d: Document) async throws {
        func win(_ a: [String: Any]) throws -> WrigglerWindow {
            var l = a["link"] as? String ?? "last"
            if l == "last" { l = d.wrig.order.last ?? "" }
            guard let L = d.wrig.links[l], let w = L.window else { throw TestError("no Wriggler window for \(a["link"] ?? "?")") }
            return w
        }
        switch a["do"] as? String ?? "" {
        case "open":
            let parts = a["parts"] as? [Int] ?? []
            guard let l = d.wrigOpen(parts) else { throw TestError("Wriggler did not open") }
            rec["link"] = l
        case "wait":
            let w = try win(a), js = a["js"] as? String ?? "false"
            let end = Date().addingTimeInterval(a["seconds"] as? Double ?? 60)
            var last: Any = NSNull()
            while Date() < end {
                last = await Self.wrigEval(w.webView, js)
                if Self.truthy(last) { rec["value"] = last; return }
                try await Task.sleep(nanoseconds: 150_000_000)
            }
            rec["value"] = last
            throw TestError("Wriggler never answered \(js)")
        case "eval":
            rec["value"] = await Self.wrigEval(try win(a).webView, a["js"] as? String ?? "null")
        case "close":
            try win(a).window?.performClose(nil)
            try await Task.sleep(nanoseconds: 300_000_000)
        case "state":
            rec["links"] = d.wrig.links.values.map { ["link": $0.link, "ids": $0.partIds, "closed": $0.closed, "window": $0.window != nil] as [String: Any] }
            rec["acks"] = d.wrig.acks
            rec["sent"] = d.wrig.sent
            rec["received"] = d.wrig.received
            rec["order"] = d.wrig.order
            rec["available"] = d.wrigAvailable
        default: throw TestError("wriggler: no step \(a["do"] ?? "?")")
        }
    }

    /// The page's value of `js` as JSON (null when it threw).
    static func wrigEval(_ wv: WKWebView, _ js: String) async -> Any {
        let body = "try { const v = await (\(js)); return JSON.stringify(v === undefined ? null : v); } catch (e) { return JSON.stringify({ __error: String(e && e.message || e) }); }"
        let s: String? = await withCheckedContinuation { c in
            wv.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { r in
                if case .success(let v) = r { c.resume(returning: v as? String) } else { c.resume(returning: nil) }
            }
        }
        guard let s, let d = s.data(using: .utf8), let v = try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed]) else { return NSNull() }
        if let o = v as? [String: Any], o["__error"] != nil { return NSNull() }
        return v
    }

    static func truthy(_ v: Any) -> Bool {
        if v is NSNull { return false }
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.doubleValue != 0 }
        if let s = v as? String { return !s.isEmpty }
        return true
    }
}
