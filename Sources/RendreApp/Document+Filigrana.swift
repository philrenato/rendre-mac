import AppKit
import RendreDoc
import RendreScene

/// Filigrana: the cage a .rendre from Unreason carries (`rendre.filigrana`). The switch and its three rows write `on` and
/// the settings into the scene's block and rebuild the stage by the scene swap (Document+Scene), one undo step each; Save
/// keeps the block as it then stands.
extension Document {
    /// The scene's block as loaded (nil without one): the panel's row follows it.
    func adoptFili(_ f: Filigrana?) {
        fili = f
        viewport?.controls.showFili(on: f?.on, lines: f?.settings.lines ?? true, crease: f?.settings.creaseDashes ?? true,
                                    membrane: f?.settings.membrane ?? false)
        viewport?.controls.onFili = { [weak self] k, v in self?.setFili(k, v) }
    }

    /// rtFiliSet: one switch, as a scene change.
    func setFili(_ key: String, _ value: Bool) {
        guard fili != nil, canSwapScene else { adoptFili(fili); return }
        do {
            let cur = try RendreDocument.load(data: data(ofType: DocumentTypes.rendre))
            let b = cur.scene["filigrana"]
            switch key {
            case "on": cur.scene["filigrana"] = Filigrana.block(b, on: value)
            case "lines": cur.scene["filigrana"] = Filigrana.block(b, lines: value)
            case "creaseDashes": cur.scene["filigrana"] = Filigrana.block(b, creaseDashes: value)
            case "membrane": cur.scene["filigrana"] = Filigrana.block(b, membrane: value)
            default: return
            }
            let name = key == "on" ? (value ? "Show Filigrana" : "Hide Filigrana") : "Filigrana " + (key == "lines" ? "Lines" : key == "membrane" ? "Membrane" : "Dashes")
            swapScene(to: cur, actionName: name, message: nil)
        } catch {
            viewport?.flash("Couldn’t change Filigrana: \(error)", seconds: 5)
        }
    }

    /// rtFiliSet('opacity'): the cage's one alpha (spec 115 §3.2), as a scene change; 1 removes the key.
    func setFiliOpacity(_ value: Double) {
        guard fili != nil, canSwapScene, value.isFinite else { return }
        do {
            let cur = try RendreDocument.load(data: data(ofType: DocumentTypes.rendre))
            cur.scene["filigrana"] = Filigrana.block(cur.scene["filigrana"], opacity: max(0, min(1, value)))
            swapScene(to: cur, actionName: "Filigrana Opacity", message: nil)
        } catch {
            viewport?.flash("Couldn’t change Filigrana: \(error)", seconds: 5)
        }
    }
}
