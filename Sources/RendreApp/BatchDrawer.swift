import AppKit

/// The batch drawer (the web's #batchDrawer): the counts, a reopened batch's sentence and ▶ Finish, + Add still and + Add film, Time budget (hours, slider to 12 h and
/// field to 72 h) with Priority, the estimate, the queue — thumbnail, name, status, W × H and samples editable until
/// the item starts, ▴ ▾ ✕ (and ↻ on a failed one) — then Start (Pause / Resume while running), Clear done and Show in Finder.
@MainActor
final class BatchDrawer: GlassPanel, NSTextFieldDelegate {
    weak var document: Document?
    let counts = NSTextField(labelWithString: "0 queued")
    private(set) var addButton: NSButton!
    private(set) var addFilmButton: NSButton!
    let budgetBox = ChoiceButton(checkboxWithTitle: "Time budget", target: nil, action: nil)
    let budget = SliderRow(title: "Budget", unit: "h", lo: 5.0 / 60, hi: 12, k: 60, digits: 2, tip: "Total render time for every pending item")
    let priority = SliderRow(title: "Priority", unit: "", lo: 0, hi: 100, k: 1, digits: 0, tip: "Left protects resolution, right protects samples")
    let priorityLabel = NSTextField(labelWithString: "Resolution")
    private var budgetRows: NSStackView!
    let estimate = NSTextField(labelWithString: "")
    private let list = NSStackView()
    private let scroll = NSScrollView()
    private let empty = NSTextField(labelWithString: "Nothing queued.")
    private(set) var startButton: NSButton!
    private(set) var clearButton: NSButton!
    private(set) var revealButton: NSButton!
    /// A reopened batch that stopped part way: one sentence and ▶ Finish.
    let resumeText = NSTextField(wrappingLabelWithString: "")
    private(set) var finishButton: NSButton!
    private var resumeBox: NSStackView!
    var resumeShown: Bool { !resumeBox.isHidden }
    /// Row controls by item id, for scripts: W, H, samples fields and the ▴ ▾ ✕ buttons.
    private(set) var rowControls: [Int: (w: NSTextField?, h: NSTextField?, spp: NSTextField?, up: NSButton, down: NSButton, remove: NSButton)] = [:]
    /// A failed row's ↻ by item id.
    private(set) var retryButtons: [Int: NSButton] = [:]

    init(frame: NSRect) {
        super.init(frame: frame, role: .sidebar)
        translatesAutoresizingMaskIntoConstraints = false
        let title = NSTextField(labelWithString: "Batch")
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        counts.font = .systemFont(ofSize: 11); counts.textColor = .quietText
        addButton = StageCard.button("+ Add still", tip: "Queue the current view at the Render Still settings", target: self, action: #selector(add(_:)))
        addFilmButton = StageCard.button("+ Add film", tip: "Queue the Film keys as a video (needs 2+ ◆ keys)", target: self, action: #selector(addFilm(_:)))
        let adds = NSStackView(views: [addButton, addFilmButton]); adds.distribution = .fillEqually; adds.spacing = 8
        budgetBox.font = .systemFont(ofSize: 11)
        budgetBox.target = self; budgetBox.action = #selector(budgetToggled(_:))
        tip(budgetBox, "Cap the queue's total time; samples shrink first")
        budget.fieldHi = 72
        budget.onChange = { [weak self] v, final in if final { self?.document?.applyBudget(hours: v) } }
        priority.onChange = { [weak self] v, final in
            guard let self, let d = self.document else { return }
            d.budgetPriority = v
            self.priorityLabel.stringValue = Self.priorityName(v)
            if final, let h = d.budgetHours { d.applyBudget(hours: h) }
        }
        priorityLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        budgetRows = NSStackView(views: [budget, StageCard.row("Protects", priorityLabel), priority])
        budgetRows.orientation = .vertical; budgetRows.alignment = .leading; budgetRows.spacing = 4
        estimate.font = .systemFont(ofSize: 11); estimate.textColor = .quietText
        estimate.lineBreakMode = .byTruncatingTail
        let queueTitle = NSTextField(labelWithString: "QUEUE")
        queueTitle.font = .systemFont(ofSize: 10, weight: .semibold); queueTitle.textColor = .quietText
        list.orientation = .vertical; list.alignment = .leading; list.spacing = 6
        empty.font = .systemFont(ofSize: 11); empty.textColor = .quietText
        startButton = StageCard.button("▶ Start batch", tip: "Render every pending item in order, one at a time", target: self, action: #selector(start(_:)))
        startButton.bezelColor = .controlAccentColor
        clearButton = StageCard.button("Clear done", tip: "Remove every finished, failed or held item", target: self, action: #selector(clear(_:)))
        revealButton = StageCard.button("Show in Finder", tip: "Show the finished renders", target: self, action: #selector(reveal(_:)))
        let bottom = NSStackView(views: [clearButton, revealButton]); bottom.distribution = .fillEqually; bottom.spacing = 8
        resumeText.font = .systemFont(ofSize: 12)
        resumeText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        finishButton = StageCard.button("▶ Finish", tip: "Render what is left into the same folder; finished renders stay", target: self, action: #selector(finish(_:)))
        finishButton.bezelColor = .controlAccentColor
        finishButton.setContentHuggingPriority(.required, for: .horizontal)
        resumeBox = NSStackView(views: [resumeText, finishButton])
        resumeBox.spacing = 8; resumeBox.alignment = .centerY
        resumeBox.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        resumeBox.wantsLayer = true; resumeBox.layer?.cornerRadius = 8; resumeBox.layer?.borderWidth = 1
        resumeBox.layer?.borderColor = NSColor.controlAccentColor.cgColor
        resumeBox.isHidden = true
        title.translatesAutoresizingMaskIntoConstraints = false
        // One scroll under the title, in the web's order: the queue, then Start, Clear done and Show in Finder below it.
        let content = NSStackView(views: [counts, resumeBox, adds, budgetBox, budgetRows, estimate, queueTitle, list, startButton, bottom])
        content.orientation = .vertical; content.alignment = .leading; content.spacing = 8
        content.setCustomSpacing(12, after: list)
        content.edgeInsets = NSEdgeInsets(top: 2, left: 14, bottom: 14, right: 12)
        content.translatesAutoresizingMaskIntoConstraints = false
        let doc = FlippedView()
        doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(content)
        scroll.documentView = doc
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let edge = NSBox(); edge.boxType = .separator; edge.translatesAutoresizingMaskIntoConstraints = false
        for v in [edge, title, scroll] as [NSView] { addSubview(v) }
        for v in [resumeBox!, adds, budgetRows!, estimate, list, startButton!, bottom] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -26).isActive = true
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: MaterialDrawer.width),
            edge.leadingAnchor.constraint(equalTo: leadingAnchor), edge.topAnchor.constraint(equalTo: topAnchor),
            edge.bottomAnchor.constraint(equalTo: bottomAnchor), edge.widthAnchor.constraint(equalToConstant: 1),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            title.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 8), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            content.leadingAnchor.constraint(equalTo: doc.leadingAnchor), content.trailingAnchor.constraint(equalTo: doc.trailingAnchor),
            content.topAnchor.constraint(equalTo: doc.topAnchor), content.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
        ])
        budget.show(8); priority.show(0)
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    static func priorityName(_ v: Double) -> String { v < 34 ? "Resolution" : v > 66 ? "Samples" : "Balanced" }

    func refresh() {
        guard let d = document else { counts.stringValue = "0 queued"; return }
        let items = d.batchItems
        func n(_ s: BatchItem.Status) -> Int { items.filter { $0.status == s }.count }
        let nq = n(.pending), nr = n(.running), nd = n(.done), nf = n(.error), nh = n(.held)
        counts.stringValue = items.isEmpty ? "0 queued" : "\(nq) queued · \(nr) running · \(nd) done" + (nf > 0 ? " · \(nf) failed" : "") + (nh > 0 ? " · \(nh) held" : "")
        startButton.isEnabled = (nq > 0 || d.batchRunning) && !d.batchStopping && !d.batchStarting
        startButton.title = d.batchStopping ? "■ Stopping…" : d.batchRunning ? (d.batchPaused ? "▶ Resume" : "⏸ Pause") : "▶ Start batch"
        clearButton.isEnabled = nd + nf + nh > 0
        clearButton.title = nh > 0 ? "Clear done · held" : "Clear done"
        revealButton.isEnabled = nd > 0
        addButton.isEnabled = !d.batchRunning && d.viewport?.renderer != nil
        addFilmButton.isEnabled = addButton.isEnabled
        budgetBox.state = d.budgetHours != nil ? .on : .off
        budgetRows.isHidden = d.budgetHours == nil
        if let h = d.budgetHours { budget.show(h) }
        priority.show(d.budgetPriority); priorityLabel.stringValue = Self.priorityName(d.budgetPriority)
        estimate.isHidden = nq + nr == 0
        let resume = d.batchResumeOffer && !d.batchRunning && d.batchLeft > 0
        resumeBox.isHidden = !resume
        if resume { resumeText.stringValue = d.batchResumeSentence }
        finishButton.isEnabled = resume && !d.batchStarting
        finishButton.title = d.batchStarting ? "Starting…" : "▶ Finish"
        showTotal(d)
        rebuildList(d)
    }

    /// The total, and why it is rough when it is.
    private func showTotal(_ d: Document) {
        let total = d.batchPendingSeconds, rough = d.batchEstimateRough
        estimate.stringValue = "~" + batchDuration(total) + " total" + (rough ? ", rough" : "")
            + (d.budgetHours.map { " · budget \(String(format: "%.1f", $0))h " + (total <= $0 * 3600 * 1.1 ? "✓ fits" : "⚠ over — at the floors already") } ?? "")
        Tooltips.set(estimate, rough ? "Rough: nothing rendered on this scene yet. Sharpens after the first item."
                                     : "Timed from this scene's renders on this Mac, updated after each item.")
    }

    /// The running item's time left and the total, once a second while the batch runs.
    func refreshEstimates() {
        guard let d = document, !estimate.isHidden else { return }
        showTotal(d)
        if let (id, f) = runningDetail, let it = d.batchItems.first(where: { $0.id == id }), it.status == .running { f.stringValue = detailLine(d, it) }
    }

    private var runningDetail: (Int, NSTextField)?

    private func detailLine(_ d: Document, _ it: BatchItem) -> String {
        (it.kind == .film ? "film · \(it.frames) frames · " + (it.filmBlur > 0 ? "motion blur \(Int((it.filmBlur * 100).rounded())) % · " : "") : "") + "\(it.W) × \(it.H) · \(it.SPP) samples · "
            + (it.status == .done && it.seconds != nil ? "took \(batchDuration(it.seconds!))" : "~\(batchDuration(d.batchItemSeconds(it)))" + (it.status == .running ? " left" : ""))
    }

    private func rebuildList(_ d: Document) {
        TypedField.drop(in: list)
        for v in list.arrangedSubviews { list.removeArrangedSubview(v); v.removeFromSuperview() }
        rowControls = [:]; retryButtons = [:]
        runningDetail = nil
        if d.batchItems.isEmpty { list.addArrangedSubview(empty); return }
        for (i, it) in d.batchItems.enumerated() {
            let thumb = NSImageView()
            thumb.image = it.thumb; thumb.imageScaling = .scaleProportionallyUpOrDown
            thumb.wantsLayer = true; thumb.layer?.cornerRadius = 3; thumb.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.25).cgColor
            thumb.translatesAutoresizingMaskIntoConstraints = false
            thumb.widthAnchor.constraint(equalToConstant: 56).isActive = true
            thumb.heightAnchor.constraint(equalToConstant: 42).isActive = true
            let tail = String(it.label[nameTailAt(it.label)...]).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
            let name = NSTextField(labelWithString: "↓ " + tail)
            name.font = .systemFont(ofSize: 11, weight: .medium); name.lineBreakMode = .byTruncatingTail
            Tooltips.set(name, it.label)
            let held = it.status == .held ? " — needs \(it.geomKey.name.isEmpty ? "its model" : it.geomKey.name)" : ""
            // the file's words: rendering, failed (with its reason)
            let word = it.status == .running ? "rendering" : it.status == .error ? "failed:" : it.status.rawValue
            let reason = it.status == .error ? " " + String((it.error ?? "unknown").prefix(60)) : it.error.map { " — " + String($0.prefix(60)) } ?? ""
            let status = NSTextField(labelWithString: (BatchItem.icon[it.status] ?? "") + " " + word + held + reason + (it.note.map { " — " + $0 } ?? ""))
            status.font = .systemFont(ofSize: 10); status.textColor = it.status == .error ? .alertText : .quietText
            status.lineBreakMode = .byTruncatingTail
            var w: NSTextField?, h: NSTextField?, spp: NSTextField?
            let detail: NSView
            if it.status == .pending {
                func field(_ v: Int, _ t: String) -> NSTextField {
                    let f = TypedField(string: "\(v)")
                    f.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular); f.controlSize = .mini; f.alignment = .right
                    f.tag = it.id; f.delegate = self; f.target = self; f.action = #selector(fieldCommitted(_:)); f.identifier = NSUserInterfaceItemIdentifier(t)
                    f.translatesAutoresizingMaskIntoConstraints = false
                    f.widthAnchor.constraint(equalToConstant: t == "SPP" ? 40 : 42).isActive = true
                    return f
                }
                w = field(it.W, "W"); h = field(it.H, "H"); spp = field(it.SPP, "SPP")
                let r = NSStackView(views: [StageCard.label("W"), w!, StageCard.label("H"), h!, StageCard.label("SPP"), spp!])
                r.spacing = 3
                if it.kind == .film {
                    let col = NSStackView(views: [r, StageCard.label("film · \(it.frames) frames · ~\(batchDuration(d.batchItemSeconds(it)))")])
                    col.orientation = .vertical; col.alignment = .leading; col.spacing = 2
                    detail = col
                } else { detail = r }
            } else {
                let f = StageCard.label(detailLine(d, it))
                if it.status == .running { runningDetail = (it.id, f) }
                detail = f
            }
            func small(_ s: String, _ t: String, _ a: Selector, _ enabled: Bool) -> NSButton {
                let b = NSButton(image: NSImage(systemSymbolName: s, accessibilityDescription: t)!, target: self, action: a)
                b.isBordered = false; b.tag = it.id; b.isEnabled = enabled
                b.translatesAutoresizingMaskIntoConstraints = false
                b.widthAnchor.constraint(equalToConstant: 18).isActive = true; b.heightAnchor.constraint(equalToConstant: 14).isActive = true
                tip(b, t)
                return b
            }
            let up = small("chevron.up", "Move earlier", #selector(rowUp(_:)), i > 0 && it.status != .running)
            let down = small("chevron.down", "Move later", #selector(rowDown(_:)), i < d.batchItems.count - 1 && it.status != .running)
            let rm = small("xmark", "Remove", #selector(remove(_:)), it.status != .running)
            var ctlViews = [up, down, rm]
            if it.status == .error && !d.batchRunning {
                let rt = small("arrow.clockwise", "Try this render again", #selector(retry(_:)), true)
                retryButtons[it.id] = rt
                ctlViews.insert(rt, at: 0)
            }
            let ctl = NSStackView(views: ctlViews); ctl.orientation = .vertical; ctl.spacing = 1
            let main = NSStackView(views: [name, status, detail]); main.orientation = .vertical; main.alignment = .leading; main.spacing = 2
            main.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let row = NSStackView(views: [thumb, main, ctl]); row.spacing = 6; row.alignment = .centerY
            row.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 4)
            row.wantsLayer = true; row.layer?.cornerRadius = 8
            row.layer?.backgroundColor = (it.status == .running ? NSColor.controlAccentColor.withAlphaComponent(0.15)
                                          : NSColor.quaternaryLabelColor.withAlphaComponent(0.25)).cgColor
            list.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            rowControls[it.id] = (w, h, spp, up, down, rm)
        }
    }

    @objc private func add(_ sender: Any?) { document?.batchAddStill() }
    @objc private func addFilm(_ sender: Any?) { document?.batchAddFilm() }
    /// The Time budget box flipped, as a click on it does.
    func toggleBudget() {
        budgetBox.state = budgetBox.state == .on ? .off : .on
        budgetToggled(nil)
    }
    @objc private func budgetToggled(_ sender: Any?) {
        guard let d = document else { return }
        if budgetBox.state == .on { d.applyBudget(hours: max(5.0 / 60, budget.slider.doubleValue / 60)) } else { d.clearBudget() }
        refresh()
    }
    @objc private func start(_ sender: Any?) { document?.batchStartClicked() }
    @objc private func clear(_ sender: Any?) { document?.batchClearDone() }
    @objc private func finish(_ sender: Any?) { document?.batchFinishClicked() }
    @objc private func retry(_ b: NSButton) { document?.batchRetry(b.tag) }
    @objc private func reveal(_ sender: Any?) { document?.batchRevealFolder() }
    @objc private func rowUp(_ b: NSButton) { document?.batchMove(b.tag, -1) }
    @objc private func rowDown(_ b: NSButton) { document?.batchMove(b.tag, 1) }
    @objc private func remove(_ b: NSButton) { document?.batchRemove(b.tag) }
    @objc func fieldCommitted(_ f: NSTextField) {
        guard let v = Int(f.stringValue.trimmingCharacters(in: .whitespaces)) else { refresh(); return }
        switch f.identifier?.rawValue {
        case "W": document?.batchSet(f.tag, W: v)
        case "H": document?.batchSet(f.tag, H: v)
        default: document?.batchSet(f.tag, SPP: v)
        }
    }
}
