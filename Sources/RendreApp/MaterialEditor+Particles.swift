import AppKit
import RendreDoc
import RendreScene
import RendreShared

/// MEDIUM › particles: specks suspended in the volume (Particles). The rows write `medium.particles` and nothing else; the
/// Document rebuilds the scene when the numbers change (Document+Particles), one undo step each.
extension MaterialEditor {
    func buildParticles(_ isMedium: @escaping (MatRecord) -> Bool) {
        let on: (MatRecord) -> Bool = { m in isMedium(m) && (m.sub("medium")?.sub("particles")?.num("count", 0) ?? 0) >= 1 }
        add(MatSlider(key: "medPCount", label: "Particles", unit: "", posLo: 0, posHi: 100, digits: 0, tip: "Specks floating in the volume; 0 is off",
                      when: isMedium, toValue: { (Double(Particles.maxCount) * ($0 / 100) * ($0 / 100)).rounded() },
                      toPos: { 100 * (max(0, $0) / Double(Particles.maxCount)).squareRoot() },
                      read: { $0.sub("medium")?.sub("particles")?.num("count", 0) ?? 0 },
                      write: { m, v in Self.editParticles(&m) { $0["count"] = .number(v.rounded()) } }))
        add(MatSlider(key: "medPSize", label: "Size", unit: "mm", posLo: 1, posHi: 300, digits: 2, tip: "Speck width",
                      when: on, toValue: { $0 / 100 }, toPos: { $0 * 100 },
                      read: { $0.sub("medium")?.sub("particles")?.num("size", 0.5) ?? 0.5 },
                      write: { m, v in Self.editParticles(&m) { $0["size"] = .number(v) } }))
        add(MatSlider(key: "medPGlint", label: "Glint", unit: "", posLo: 0, posHi: 100, digits: 2, tip: "How many specks catch the light",
                      when: on, toValue: { $0 / 100 }, toPos: { $0 * 100 },
                      read: { $0.sub("medium")?.sub("particles")?.num("glint", 0.2) ?? 0.2 },
                      write: { m, v in Self.editParticles(&m) { $0["glint"] = .number(v) } }))
        add(MatSlider(key: "medPDrift", label: "Drift", unit: "", posLo: 0, posHi: 100, digits: 2, tip: "How far the specks wander in a film",
                      when: on, toValue: { $0 / 100 }, toPos: { $0 * 100 },
                      read: { $0.sub("medium")?.sub("particles")?.num("drift", 0.3) ?? 0.3 },
                      write: { m, v in Self.editParticles(&m) { $0["drift"] = .number(v) } }))
        add(ColorRow(label: "Speck color", tip: "The color of the specks", when: on,
                     read: { $0.sub("medium")?.sub("particles")?.vec("color") ?? Particles.defaultColor.map { JSONValue.number($0) } },
                     write: { m, c in Self.editParticles(&m) { $0["color"] = c } }))
    }

    /// Writes medium.particles with every key present (seed 1, spread 0.5 and the defaults fill what was never set).
    static func editParticles(_ m: inout MatRecord, _ change: (inout [String: JSONValue]) -> Void) {
        var md = m.fields["medium"]?.object ?? [:]
        var p = md["particles"]?.object ?? [:]
        if p["size"] == nil { p["size"] = .number(0.5) }
        if p["sizeVar"] == nil { p["sizeVar"] = .number(0.5) }
        if p["color"] == nil { p["color"] = .array(Particles.defaultColor.map { .number($0) }) }
        if p["glint"] == nil { p["glint"] = .number(0.2) }
        if p["seed"] == nil { p["seed"] = .number(1) }
        change(&p)
        md["particles"] = .object(p)
        m.fields["medium"] = .object(md)
    }
}
