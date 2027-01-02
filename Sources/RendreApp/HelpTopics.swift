import Foundation

/// One Help topic: excerpts of the web edition's Help (shared/help.json, read from rendre.html) and, where the web's
/// sentence is not true of this edition, a Mac line. `commands` are menu item identifiers (Menus.swift); `control`
/// names the on-screen control Show Me rings (Document.helpControl). HelpBook writes one Help Book page per topic.
struct HelpTopic: Sendable, Equatable {
    enum Part: Sendable, Equatable { case web(String), mac(String) }
    let id: String
    let title: String
    let parts: [Part]
    var commands: [String] = []
    var control: String?
    var aliases: [String] = []

    /// The web's button glyphs, which this edition's buttons draw as SF Symbols instead.
    static let webGlyphs = Set("⤓⬇⬆⟲↺⊡⇆⌖▦▶■✕⊞⊶◍✎⊘⁂⇄◐⏱●⏸")

    /// ↓ (writes a file) and ↑ (reads one) are a button's glyph only before its capitalized name ("↓ Render…",
    /// "↑ Import…"); elsewhere they are the arrow keys ("↓ wears the next mood", "↓ / ↑") and stay.
    static func isFileArrow(_ c: [Character], _ i: Int) -> Bool {
        (c[i] == "↓" || c[i] == "↑") && i + 2 < c.count && c[i + 1] == " " && c[i + 2].isUppercase
    }

    static func stripGlyphs(_ s: String) -> String {
        let c = Array(s)
        return String(c.indices.filter { !webGlyphs.contains(c[$0]) && !isFileArrow(c, $0) }.map { c[$0] })
            .split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }

    /// The parts joined by single spaces (none before a part that opens with , . ; : or ), the glyphs taken out, the
    /// first letter capitalized.
    var text: String {
        var s = ""
        for p in parts {
            let t: String = switch p { case .web(let w): Self.stripGlyphs(w); case .mac(let m): m }
            if s.isEmpty { s = t } else if let c = t.first, ",.;:)".contains(c) { s += t } else { s += " " + t }
        }
        return s.prefix(1).uppercased() + s.dropFirst()
    }
}

enum HelpTopics {
    static let all: [HelpTopic] = [
        HelpTopic(id: "import", title: "Import a model", parts: [
            .web("↑ Import…, or drag a file onto the viewport: OBJ · STL · glTF/GLB · Rhino 3DM · STEP · IGES · 3MF"), .mac(" · USDZ and USD, ASCII or binary · Alembic (.abc) clips."),
            .web("It lands auto-scaled, centered on the studio floor and framed; STL, 3DM, STEP and IGES are read Z-up, as Rhino writes them, or Y-up from SolidWorks and Creo."),
            .web("Turn on Add to scene to append the next import beside what’s already on the stage instead of starting fresh."),
        ], commands: ["file.import", "file.addToScene", "file.open"], control: "stage.import",
           aliases: ["open", "load", "model", "stl", "obj", "glb", "gltf", "3dm", "3mf", "usdz", "usd", "rhino", "file", "append", "step", "iges", "abc", "alembic",
                     "y-up", "z-up", "up axis", "solidworks", "creo"]),
        HelpTopic(id: "reimport", title: "Update a model", parts: [
            .web("Re-importing a file with the SAME name asks whether to Update (replaces matching parts, keeps your materials) or Append instead."),
        ], commands: ["file.import"], control: "stage.import",
           aliases: ["update", "reimport", "re-import", "replace", "new version", "append"]),
        HelpTopic(id: "scale", title: "Model size", parts: [
            .mac("SCENE › Model size is the model’s long edge in real units, with where that scale came from: a unit the file states, assumed mm, or set by hand."),
            .mac("Type the real length, or drag, to set it: print layers, Measure, the manifest’s volume and GLB units follow. One undo step; it saves with the scene."),
        ], commands: ["file.import"], control: "stage.modelSize",
           aliases: ["units", "scale", "real size", "scene units", "millimeters", "inches", "set units", "model size", "mm"]),
        HelpTopic(id: "nurbs", title: "Exact surfaces", parts: [
            .web("A Rhino 3DM’s surfaces are read exactly: each Brep is cut from its NURBS into a closed mesh, with or without a render mesh in the file, and its part shows exact in Parts."),
            .web("STEP and IGES files open exact too, with their part names, colors and assembly; a part used many times is cut once."),
            .mac("Preferences › Exact surfaces turns it off, to use a mesh instead."),
        ], commands: ["file.import"], control: "stage.import",
           aliases: ["nurbs", "exact", "brep", "surface", "surfaces", "tessellate", "tessellation", "render mesh", "mesh", "rhino", "3dm",
                     "step", "stp", "iges", "igs", "cad", "solidworks", "fusion", "onshape", "assembly"]),
        HelpTopic(id: "viewcut", title: "Exact surfaces up close", parts: [
            .web("Once the view settles, exact surfaces are cut again for it, so curves stay smooth up close; a still is cut for its own size. Preferences → Surface accuracy sets how closely, in pixels."),
        ], commands: ["app.preferences"],
           aliases: ["surface accuracy", "accuracy", "smooth", "faceted", "facets", "up close", "zoom", "pixels", "view cut", "refining surfaces"]),
        HelpTopic(id: "templates", title: "Colors from the file and material templates", parts: [
            .web("Colors come with the file: a Rhino layer’s or object’s color or render material, an OBJ’s .mtl"),
            .web("and a USD displayColor each land on the nearest library material, or on an edited copy of one when none is close."),
            .mac("Preferences › Material templates gives a part or layer whose name holds a word its material on every import; Save These as a Template writes them from the scene."),
            .web("A material you set by hand survives an Update; one a rule or the file chose follows the file."),
        ], commands: ["file.import"], control: "stage.import",
           aliases: ["template", "templates", "mtl", "layer", "color", "colour", "source", "rule", "rules", "preset"]),
        HelpTopic(id: "camera", title: "Camera", parts: [
            .web("drag empty space to orbit; scroll or pinch to zoom."),
            .mac("The handles at the stage’s top right orbit, pan and zoom; the fit button frames every shown part, and View › Reset View puts the camera back."),
        ], commands: ["view.reset", "view.frameAll"], control: "nav",
           aliases: ["orbit", "pan", "zoom", "dolly", "navigate", "rotate", "tumble", "view", "home", "frame", "fit to window"]),
        HelpTopic(id: "angles", title: "Camera angles, fit and lens", parts: [
            .web("The Camera tiles (Front · ¾ · Side · Top · Hero) frame the model from a preset angle"), .mac("."),
            .web("Wide · Fit · Tight sets how much of the frame the model fills — keeping your angle, changing the crop (Tight for a hero product shot)."),
            .web("Poster sizes the model to 72% of the frame’s short side, for a print or a wall."),
            .web("Lens is focal length (35mm equivalent): the model stays the same size and the perspective changes — long flattens, short exaggerates depth."),
            .mac("Common lenses sit under it."),
        ], commands: ["view.frameAll"], control: "look.angles",
           aliases: ["front", "top", "side", "hero", "fit", "tight", "wide", "poster", "lens", "focal length", "mm", "angle", "preset", "orthographic", "ortho", "elevation"]),
        HelpTopic(id: "revert", title: "Saving and going back", parts: [
            .mac("⌘S makes a history point: File › Revert To lists Last Opened, Last Saved and your recent saves, and Browse All Versions shows them all."),
            .mac("Save as New Version (⌥⌘S) keeps this file as it was last saved and carries on in the next one: Hero, Hero_v02, Hero_v03."),
        ], commands: ["file.save", "file.saveVersion", "file.revert"], aliases: ["new version", "increment", "v02", "revert", "history", "versions", "undo save", "go back", "restore", "last saved", "last opened"]),
        HelpTopic(id: "views", title: "Saved camera views", parts: [
            .mac("CAMERA › Views keeps cameras by name: + Save view stores the camera exactly, lens and shift included, and picking a view puts it back in one undo step."),
            .mac("The same views are tiles in Shots › Stills, and they save with the scene. The Views menu renames or deletes the current one."),
            .mac("Lock Camera, under Views, holds the camera at the view picked: no drag, wheel or lens change moves it until you turn it off. It saves with the scene."),
        ], aliases: ["lock camera", "lock view", "hold camera", "save camera", "camera view", "camera views", "add camera", "cycle cameras", "camera list", "saved view", "views", "bookmark"]),
        HelpTopic(id: "imageSize", title: "Image size and print size", parts: [
            .mac("Aspect, in SCENE, shapes the frame you compose in: 16:9 · 9:16 · 1:1 · 4:5, or Custom W : H. Render… shares it: change it in either place."),
            .mac("IMAGE, under CAMERA, sets the Size: a long edge, or an exact W × H in px, in or cm at a dpi (27 × 40 in at 150 dpi is 4050 × 6000 px). The lock keeps the aspect while one edge is typed."),
            .mac("Render… saves PNG, JPEG, TIFF 16-bit or EXR."),
        ], aliases: ["image size", "print size", "resolution", "dpi", "ppi", "inches", "cm", "pixels", "width", "height", "lock aspect", "aspect", "aspect ratio", "custom", "poster", "dimensions"]),
        HelpTopic(id: "floor", title: "Floor shadow and reflection", parts: [
            .mac("In the environment drawer, Floor shadow sets the shadow on a white floor and in a shadow-catcher still (0 is off), and Floor reflection how much the floor mirrors the model (it is the Floor’s own gloss)."),
            .mac("Photo, in the same drawer, puts a picture behind the model, on the stage and in every render."),
        ], commands: ["view.background"], aliases: ["ground shadow", "ground shadows", "ground reflection", "ground reflections", "floor shadow", "floor reflection", "shadow", "reflection", "photo", "background photo", "backplate", "background image", "back plate"]),
        HelpTopic(id: "shift", title: "Camera shift and guides", parts: [
            .web("Shift moves the picture up, down or sideways without turning the camera, the way a tilt-shift lens does."),
            .web("Auto-straighten levels the camera and shifts it so vertical edges stay vertical: tall products stop leaning."),
            .mac("Guides in VIEW (or View › Composition Guides) draws thirds or the center on the frame; they never render."),
        ], commands: ["view.straighten", "view.guides.thirds"], control: "look.shift",
           aliases: ["shift", "tilt-shift", "perspective", "straighten", "verticals", "keystone", "two-point", "thirds", "rule of thirds", "guides", "center", "composition"]),
        HelpTopic(id: "material", title: "Drop a material", parts: [
            .web("open the materials drawer (right edge): hundreds of PBR materials grouped by what they are made of (Plastic · Metal · Paint · Glass · Rubber · Cloth · Wood · Stone · Gem · Light · Special), each with its families inside."),
            .web("Drag a swatch onto a part, or select a part and click a swatch; double-click a swatch to apply + edit it."),
            .web("Search by name (“glass”, “gold”, “carbon”)."),
            .mac("⌘- or Shift-click selects several parts; a swatch dropped on one asks Separate or Linked."),
        ], commands: ["view.materials", "edit.findMaterial"], control: "tab.materials",
           aliases: ["swatch", "library", "multiple", "several", "linked", "separate", "pbr", "shader", "texture", "apply", "metal", "plastic", "search", "kind", "category", "type"]),
        HelpTopic(id: "editor", title: "Edit a material", parts: [
            .web("the editor tab (right edge, below materials)"), .mac(", or double-click a part."),
            .web("Kind at the top (Plastic, Metal, Paint, Glass, Rubber, Cloth, Wood, Stone, Gem, Light, Special) shows the controls that matter for what it is made of, and choosing one sets starting values."),
            .web("Edits make a session copy; the library stays untouched."),
            .mac("Reset Material puts the library’s own back."),
        ], commands: ["edit.editMaterial", "edit.resetMaterial", "view.editor"], control: "tab.editor",
           aliases: ["color", "colour", "metal", "rough", "roughness", "glass", "ior", "coat", "sheen", "override", "tweak", "kind", "type",
                     "sss", "subsurface", "translucency", "aniso", "anisotropic", "brushed"]),
        HelpTopic(id: "image", title: "Put a picture on a part", parts: [
            .web("drop a picture onto a part, or Image › Choose… in the editor."), .mac("Edit › Choose Image… does the same."),
            .web("It sits on the model’s own UV layout when the file has one (a .glb brings its colors, metal, rough and base-color picture with it) and projects from the sides (Box) when it doesn’t; Repeat tiles it, and the Color multiplies it."),
            .web("The picture travels inside the saved scene."),
            .mac("Rough map and Normal map add fine detail on the UVs; a .glb brings its own."),
        ], commands: ["edit.chooseImage", "view.editor"], control: "tab.editor",
           aliases: ["image", "picture", "photo", "texture", "uv", "box", "repeat", "map", "label", "print", "normal map", "roughness map", "bump map"]),
        HelpTopic(id: "pattern", title: "Patterns", parts: [
            .mac("The editor’s Pattern menu puts a procedural pattern on the material: Marble, Woven, Grain, Grid, Mottle or 3D print layers."),
            .mac("Choosing another swaps it for that one; None takes the pattern off and its controls go with it."),
            .mac("Each choice is one step in Undo."),
            .mac("A 3D print’s Top draws Lines or Rings; Bottom Glass shines like a bed-side face; Spiral rises a layer a turn; Follows Part keeps the layers on a moved part."),
        ], commands: ["view.editor"], control: "editor.pattern",
           aliases: ["pattern", "patterns", "marble", "woven", "weave", "grain", "wood", "grid", "mesh", "mottle", "camo", "3d print", "print layers",
                     "layer lines", "fdm", "sla", "rings", "concentric", "spiral", "vase", "glass", "first layer", "remove pattern", "remove print", "remove texture", "none", "no pattern", "add pattern"]),
        HelpTopic(id: "labels", title: "Labels", parts: [
            .web("then you click the part where it goes: it centers on the click, laid on the surface."),
            .web("A part takes as many labels as you like; each is listed under its part in PARTS, where you select, hide, reorder or delete it."),
            .web("Cylinder wraps it around the part like a bottle label"),
            .web("Foil is polished metal in the picture’s colors, Etched is darker and rough, Embossed raises it from the surface."),
            .mac("Edit › Add Label… takes a PNG, JPG or SVG."),
        ], commands: ["edit.label", "view.editor"], control: "tab.editor",
           aliases: ["label", "labels", "decal", "logo", "sticker", "mark", "foil", "emboss", "etched", "projection", "wrap", "cylindrical", "planar"]),
        HelpTopic(id: "relief", title: "Relief carve", parts: [
            .web("The Relief carve slider, beside Bump in the material panel, cuts the surface down to a real depth in scene units: the recesses then hold their own shadows, catch grazing light and occlude one another."),
            .web("It carves the floor, including the swept backdrop, so it reads from any angle; on objects nothing is carved, and the material’s Bump still shades the surface."),
            .mac("Edit › Relief Carve opens the floor in the editor at that slider."),
        ], commands: ["edit.reliefCarve", "view.editor"], control: "tab.editor",
           aliases: ["relief", "carve", "depth", "displacement", "floor", "bump", "mortar", "tile"]),
        HelpTopic(id: "volume", title: "Volumes and media", parts: [
            .web("A volume is the other thing — light goes in, scatters around, and some of it finds its way out."),
            .web("The editor gains MEDIUM and FIELD panels — density, scatter tint, directionality, scatter depth, then Dissolve, Softness, Billow and a TIME scrub with a freeze per timebase."),
            .mac("Edit › Volume Field turns the part’s medium to a field, or gives it Resin, Smoke."),
        ], commands: ["edit.volumeField", "view.editor"], control: "tab.editor",
           aliases: ["volume", "medium", "media", "smoke", "fog", "resin", "field", "scatter", "dissolve", "subsurface"]),
        HelpTopic(id: "light", title: "Light it", parts: [
            .web("the environment drawer swaps the studio (the built-in Rendre Studio, Blank, and 33 more) to relight; Rotation / Height / Intensity dials aim it."),
            .web("Teach the light: drag Rotation and watch the highlights crawl across the gloss."),
            .web("Behind the model chooses what sits behind it: surround is a clean infinity cove sweeping up from the floor, flat is the Background color on its own — no floor, no shadow."),
            .web("the color behind it is always yours to pick."),
        ], commands: ["view.environment", "view.behind", "view.background"], control: "tab.environment",
           aliases: ["color", "colour", "environment", "studio", "hdri", "hdr", "dome", "lighting", "background", "rotation", "intensity", "relight", "cove", "surround", "flat"]),
        HelpTopic(id: "hdri", title: "HDRI Edit", parts: [
            .mac("Edit HDRI… in the environment drawer, or a double-click on a studio, opens the dome beside the window; the stage is lit by it live."),
            .mac("A studio opens on the lights that built it: switch, aim, size or tint each, or add strobes on top."),
            .mac("Closing keeps the changes as one undo step, and they save with the scene. Export writes the dome as an .exr with its strobes inside; Import brings them back."),
        ], commands: ["view.hdri"], control: "tab.environment",
           aliases: ["hdri", "dome", "strobe", "softbox", "studio lights", "exr", "environment editor"]),
        HelpTopic(id: "rig", title: "Light Rig + AfterImage", parts: [
            .web("real lights placed around the model, not just the studio’s own ambient glow."),
            .web("Six presets do the placing for you — Three-Point, High Key, Sweep, Rim, Dramatic, Sunset — each one drops a whole rig at once and dims the studio so the lights have room to read."),
            .web("Then the trick: pick each light’s color and intensity — even after the render has already started, or finished — and it recomposites instantly, no re-render"), .mac("."),
            .mac("A loaded track pulses each Audio-reactive light with its loudness in Film and Turntable."),
        ], commands: ["light.show", "light.preset", "light.add", "light.clear"], control: "rig.add",
           aliases: ["lights", "lamp", "key light", "three point", "softbox", "remix", "afterimage", "preset", "audio", "music", "sound"]),
        HelpTopic(id: "lightedit", title: "Edit a light", parts: [
            .mac("Right-click a light in PARTS › Edit Light…, or double-click it: the Light Rig opens on that light. The LIGHTS folder opens the rig."),
            .mac("Aim at… in the same menu, then a click on a part: the light keeps pointing at it, wherever the part goes. Aim at the subject turns it back to the whole model."),
            .mac("With the Light Rig open, pick a light by its name: a ring on the stage shows it, and dragging the ring sets its size."),
        ], commands: ["light.show"], control: "parts",
           aliases: ["aim light", "aim at", "point light", "light size", "edit light", "light properties", "light settings", "edit lights"]),
        HelpTopic(id: "highlight", title: "Click for a Highlight", parts: [
            .mac("Click for a Highlight in the Light Rig fold, then a point on the model: the light moves so its reflection lands there, at the same distance."),
            .mac("Light moves the light picked in PARTS, else Light 1; Strobe aims the dome’s last strobe that is on. Either is added when there is none."),
            .mac("Each click is one undo step. Esc or the button again stops."),
        ], commands: ["light.show"], control: "rig.highlight",
           aliases: ["highlight", "reflection", "specular", "glint", "place light", "aim light", "pin"]),
        HelpTopic(id: "breakup", title: "Breakup", parts: [
            .web("each light in the rig has its own Breakup disclosure: throw a patterned shadow in front of it, like a gobo or cookie on a real fixture."),
            .web("Seven shapes — Blinds, Foliage, Caustics, Water, Window, Clouds, Iris (Water is pool light: bright wandering lines) — with Scale, Rotation, Contrast, Softness to fit it to the light"), .mac("."),
            .web("In ▦ Film, once at least one light has Breakup on, an Animate Breakup switch appears — turn it on and the pattern drifts, spins, or scrolls across the clip"), .mac("."),
        ], commands: ["light.show", "film.animateBreakup"], control: "rig.light",
           aliases: ["gobo", "cookie", "shadow", "pattern", "blinds", "foliage", "caustics", "water", "pool", "window", "iris"]),
        HelpTopic(id: "retouch", title: "AfterImage Retouch", parts: [
            .web("any still you render with the Light Rig active quietly carries its own per-light data along in the saved PNG"), .mac("."),
            .web("Drag that PNG back onto the viewport later — no model needs to be loaded — and a dedicated retouch view opens: just the image and a slim panel with each light’s on/off, color and intensity, still free and instant."),
            .mac("File › Open opens one too; Save writes the remix, still remixable."),
        ], commands: ["file.open", "file.save", "file.swapAfterImage", "app.preferences"],
           aliases: ["remix", "relight", "png", "layers", "afterimage", "retouch"]),
        HelpTopic(id: "transparent", title: "A video with a transparent background", parts: [
            .web("turn Transparent background on in the Render animation card and the product turns against nothing, ready to drop onto your own plate."),
            .mac("Rendre for Mac writes it as ProRes 4444 with its alpha: one .mov that Final Cut, Premiere, After Effects and Resolve open with the background already gone."),
        ], commands: ["render.transparent", "turntable.open", "film.open"],
           aliases: ["alpha", "cutout", "cut out", "prores", "mov", "matte", "transparency", "background", "plate"]),
        HelpTopic(id: "tracks", title: "Tracks: keys at the clock for the camera, studio, parts and light colors", parts: [
            .web("TRACKS in the ANIMATION drawer keys things at the scene second the clock shows: scrub to a moment, set the value, press its ◆ button."),
            .web("◆ Camera keys the camera as it stands, with the Roll slider’s tilt; ◆ Dome keys the studio’s turn and brightness."),
            .web("Pick a part, set Part turn and the Part move sliders, then ◆ Part"),
            .web("Every key is one undo step and saves with the file; Clear deletes them all."),
            .mac("Material keys density and colour."),
            .mac("Tracks and Denoise render on this Mac only."),
        ], commands: ["film.preview"], control: "stage.animation",
           aliases: ["tracks", "roll", "dutch", "tilt", "part motion", "keyframe a part", "light colour", "led", "emission", "colour file", "denoise film", "label follows part", "dome turn", "environment turn", "steep", "tea", "liquid", "density", "material key"]),
        HelpTopic(id: "animation", title: "Animation: what moves, and how to render it", parts: [
            .web("the ANIMATION drawer holds every kind of animation on one clock: Length, frames per second and Loop, with ▶ Play and a scrub that play every type that is on, together; ■ Stop puts the stage back."),
            .web("The camera takes exactly one source: Still (it holds where you set it), a Shot move, the Turntable, or your Film keys."),
            .web("A type that is off is left out: its parts hold as the stage shows them."),
            .web("+ beside either adds that render to Batch as it is set now."),
        ], commands: ["film.preview", "film.render", "batch.addFilm"], control: "stage.animation",
           aliases: ["animate", "animation", "clock", "play", "scrub", "length", "fps", "loop", "video", "movie", "render animation", "switches", "camera source", "mp4"]),
        HelpTopic(id: "shots", title: "Shots", parts: [
            .web("Edit… on the Shot row in ANIMATION opens Shots: pick a move (orbit, dolly-zoom, boom, hero float…, or Explodre Reveal and Explodre Void, which take the product apart as they move) and it becomes the animation’s camera."),
            .web("▶ Preview plays it with every other type that is on, and RENDER › Animation… opens the render card."),
            .web("Any move or still you have adjusted can be kept: + Save as new shot… names it, it joins the grid as its own tile, and it travels in the saved .rendre file."),
        ], commands: ["shots.open", "shots.preview", "shots.render", "shots.save"], control: "stage.shots",
           aliases: ["camera move", "orbit", "dolly", "boom", "animation", "video", "preset", "hero", "still"]),
        HelpTopic(id: "film", title: "Film", parts: [
            .mac("Where do I add keyframes? ◆ Key in ANIMATION (or ◆ Capture on this card), once per look."),
            .web("◆ Capture a keyframe as you change the camera, lighting, depth of field, or a material, capture again, and Film moves between your keys at whatever aspect you render."),
            .mac("Edit… on the Film keys or Lighting row in ANIMATION opens Film."),
            .web("The keys’ camera plays when the camera source is Film keys;"), .mac("their lights and materials play while Lighting is on."),
        ], commands: ["film.open", "film.capture", "film.prev", "film.next", "film.delete", "film.clear", "film.preview", "film.render"],
           control: "stage.film", aliases: ["keyframe", "keys", "animation", "video", "movie", "timeline", "mp4", "animate"]),
        HelpTopic(id: "filmstopped", title: "A film that stopped", parts: [
            .mac("If a film stops, by you or by a crash, the finished part is a video you can play."),
            .mac("Right after, or when you open its scene again, Resume renders the rest and Keep saves the part as it is."),
            .mac("Resume needs the same scene and settings."),
        ], commands: ["film.render"], control: "stage.film", aliases: ["resume", "keep", "stopped", "unfinished", "crash", "interrupted", "recover"]),
        HelpTopic(id: "motion", title: "Motion", parts: [
            .web("Motion in ANIMATION (its Edit… opens the card) has one row for every clock that moves: a rigged model’s clips"), .mac("."),
            .web("Solo plays one row while the rest hold, ▶ Play all plays every row and ■ Stop ends the preview."),
            .web("Previews are never saved; every render plays all rows while Motion is on in ANIMATION, and none of them while it is off — the parts then hold their pose."),
        ], control: "stage.motion",
           aliases: ["clip", "clips", "animation", "animate", "rigged", "skeleton", "solo", "play all", "retime", "speed", "offset", "fit", "range", "glb", "skin"]),
        HelpTopic(id: "rigged", title: "Rigged models", parts: [
            .web("a GLB or glTF with a skeleton and animations plays its clips."),
            .web("The Motion card opens by itself when you import one: it starts on the idle clip, or the first, and loops."),
            .web("Pick another Clip in its row and press ▶ Play all to loop it on the stage."),
            .mac("Right-click the part › Motion… opens its own card."),
            .web("Animation and Batch renders follow Fit, Speed and Offset while Motion is on; a saved scene keeps the rig, its clips and your settings."),
        ], control: "stage.motion", aliases: ["rig", "rigged", "skeleton", "skin", "bones", "glb", "gltf", "animation", "clip", "abc", "alembic"]),
        HelpTopic(id: "alembic", title: "Alembic clips (.abc)", parts: [
            .mac("Import an .abc, a mesh that changes shape over time. It gets a row in Motion, with Fit, Speed and Offset like a rig."),
            .mac("A scene names the .abc instead of holding it, so keep the two files together."),
            .mac("If it goes missing the part stands still: right-click it › Find Clip File…"),
        ], commands: ["file.import"], control: "stage.motion", aliases: ["abc", "alembic", "clip", "cloth", "simulation", "vertex animation", "find clip"]),
        HelpTopic(id: "motionblur", title: "Motion blur", parts: [
            .mac("Motion blur smears what moves in a film, as a camera’s shutter does."),
            .mac("Set it in Film or Render animation: 0 is off, 50 is like a film camera. Stills have none."),
            .mac("It shares each frame’s samples over several moments, so use 64 samples or more."),
            .mac("A blurred film renders on this Mac only."),
            .mac("With a photo behind the model or Filigrana lines, the film is rendered sharp, and the end line says why."),
        ], commands: ["film.open", "film.render"], control: "stage.animation", aliases: ["motion blur", "blur", "shutter", "smear", "streak"]),
        HelpTopic(id: "shapekeys", title: "Shape keys", parts: [
            .mac("A .glb or .gltf can carry shape keys (morph targets), such as a face that smiles."),
            .mac("They play from Motion, like any clip."),
            .mac("A saved scene names the file instead of holding it, so keep the two together."),
            .mac("If it goes missing, the part holds its saved shape: right-click it › Find Clip File…"),
        ], commands: ["file.import"], control: "stage.motion", aliases: ["shape key", "shape keys", "morph", "morph target", "blend shape", "blendshape", "glb", "gltf"]),
        HelpTopic(id: "wriggler", title: "Wriggler — rig and animate a part", parts: [
            .web("right-click a part or a selection (on the stage or in Parts), or a group’s folder in Parts, and choose Send to Wriggler… to rig and animate it in Wriggler"),
            .mac(", which comes with Rendre."),
            .web("Back to Rendre in Wriggler puts the rig on the same parts in place, with their materials, and its clips appear in Motion."),
            .mac("One Undo takes it off."),
            .web("A part that came back shows Edit in Wriggler…, which reopens the whole rig as you left it."),
            .web("Wriggler… in a Motion row does the same."),
        ], control: "stage.motion", aliases: ["wriggler", "rig", "rigging", "animate", "bones", "skeleton", "soft body", "wiggle", "send to wriggler", "edit in wriggler", "back to rendre"]),
        HelpTopic(id: "sequences", title: "Clip sequences — walk, then wave", parts: [
            .web("a rigged row can play clips one after another. Press + in its Motion row to add a chip. Each chip picks a clip, how many times it plays (×) or how many seconds (s; 0 on the last chip repeats it for ever), and its blend, the seconds it crossfades from the chip before."),
            .mac("◀ and ▶ move a chip, and ✕ removes it."),
            .web("A sequence plays the whole of every clip, so Range is ignored."),
            .web("a queued Batch film keeps the sequence it was added with"), .mac("."),
        ], control: "stage.motion", aliases: ["sequence", "sequences", "chip", "chips", "blend", "crossfade", "walk", "wave", "clips", "one after another", "repeat", "repeats"]),
        HelpTopic(id: "turntable", title: "Turntable", parts: [
            .web("the one-click spin: choose Turntable as the camera in ANIMATION and the camera orbits a full 360° around your model over the animation’s length, no keyframes to capture and no move to pick."),
            .web("Edit… beside it adds Cam Pan (a gentle rise and fall through the turn) or Ease (slow → fast → slow)."),
            .web("▶ Preview plays the turn live with every other type that is on — nothing is saved, and a second click stops it."),
            .web("Motion clips play through the turn at an even pace, even with Ease on."),
        ], commands: ["turntable.open", "turntable.preview", "turntable.record", "render.stop"], control: "stage.turntable",
           aliases: ["spin", "360", "rotate", "orbit", "video", "movie", "record", "turn"]),
        HelpTopic(id: "batch", title: "Batch", parts: [
            .web("queue up renders and walk away — the batch drawer (right edge) queues stills and films to render later"), .mac("."),
            .web("A queued item stays editable right up until it starts — W, H and samples, right in the row."),
            .web("▶ Start batch works the list in order; ⏸ Pause holds between items, keeping whatever’s mid-render safe."),
            .web("A queued film plays the clips and sequences it was added with, and a film with clips but no keys can be queued too."),
            .mac("Each finished render is saved to the folder you pick, as it lands."),
        ], commands: ["view.batch", "batch.addStill", "batch.addFilm", "batch.start", "batch.pause", "batch.budget", "batch.reveal"],
           control: "tab.batch", aliases: ["queue", "overnight", "walk away", "budget", "folder", "later"]),
        HelpTopic(id: "compare", title: "Compare A / B", parts: [
            .web("⇆ Compare A / B captures the look now, lets you change one thing (a material, a studio) with the camera held still, captures again, then wipes between the two with a draggable seam."),
            .web("The crit question made visible: “is the brushed or the polished finish stronger here?”"),
        ], commands: ["view.compare", "view.cancelCompare"], control: "stage.ab",
           aliases: ["ab", "wipe", "before", "after", "split", "crit", "side by side"]),
        HelpTopic(id: "explodre", title: "Explodre: the exploded view", parts: [
            .web("Explodre — the exploded view: take the product apart along the way it actually comes apart, and put it back."),
            .web("Spread is the whole feature: 0 is assembled, 1 is the solved explode, and you can keep going past that."),
            .mac("A stuck part is drawn as far as it goes, a chain taut. The viewport reads “Exploding…” or “Unexploding…”."),
            .mac("Its switch in ANIMATION makes it move with the animation; Edit… opens these rows."),
            .mac("PARTS marks: · solve decides, ■ held, → moved."),
        ], commands: ["view.explodre", "shots.open"], control: "stage.explodre",
           aliases: ["explode", "exploded", "explodre", "apart", "assembly", "parts", "spread", "unexplode", "hinge", "chain", "reveal", "void"]),
        HelpTopic(id: "filigrana", title: "Filigrana: the cage from Unreason", parts: [
            .mac("A .rendre saved in Unreason with Filigrana on opens with its control cage. Each point is a real stone in the render: gold where the cage is hot, then canary diamond, then clear diamond."),
            .mac("The edges are drawn over the image and hidden wherever the form stands in front of them; a lifted cage shows its stems."),
            .mac("Filigrana (VIEW) shows or hides the cage, with Lines, Crease & boundary dashes and Membrane beneath it. The file keeps them as you leave them."),
        ], control: "stage.fili",
           aliases: ["filigrana", "cage", "control cage", "stones", "gold", "diamond", "unreason", "lines", "membrane", "dashes"]),
        HelpTopic(id: "lens", title: "Lens: try a material or environment", parts: [
            .mac("Lens (the LOOK drawer, or View) puts a circle on the stage: drag it, resize it by its knob or the wheel."),
            .mac("Drop a material on it and the part under its center wears it inside the circle, following as you move; drop a studio and the whole look inside is that studio."),
            .mac("Magnify zooms the inside up to 1.8×. Apply makes it real in one undo step; Discard or Esc changes nothing."),
            .mac("Compare A / B compares whole pictures; the lens, one area at a time."),
        ], commands: ["view.lens", "view.compare"], control: "stage.lens",
           aliases: ["lens", "loupe", "try", "preview", "magnify", "zoom", "what if", "circle", "swap"]),
        HelpTopic(id: "moods", title: "Moods: a starting look", parts: [
            .web("◐ Moods (the LOOK drawer) dresses the whole scene in one click: colors and finishes on the parts, a studio, a Light Rig, an image style, a background and a floor."),
            .mac("Light: 24 lighting setups that keep each part’s material."),
            .mac("Each pick draws a new seed, which reshuffles colors and finishes;"), .web("type a seed to come back to one."),
            .web("While the strip is open, ↓ wears the next mood and ↑ the one before."),
            .mac("One undo takes the mood back."),
            .mac("Render › Contact Sheet… (All moods) shows them all."),
        ], commands: ["render.contactSheet"], control: "stage.moods",
           aliases: ["mood", "moods", "mood board", "cmf", "randomize", "random", "seed", "roll", "dice", "preset look", "style preset", "mix", "arrow keys", "next mood", "cycle",
                     "lighting setup", "lighting setups", "lighting scheme", "light set",
                     "stage pool", "halo behind", "edge line", "old master", "front high", "night window", "torch beam", "monitor glow",
                     "bare bulb", "cloud box", "late sun", "dusk blue", "sign glow", "slide beam", "skylight", "raking",
                     "office tube", "lamp warm", "campfire", "deep shadow", "paper white", "leaf shade", "slatted", "cutout"]),
        HelpTopic(id: "looks", title: "Looks: colorways", parts: [
            .mac("Looks (the LOOK drawer) keeps colorways. Capture saves every part’s material and visibility under a name; click a look to wear it again, in one undo step."),
            .mac("Render all looks adds one Batch still per look at the current camera, each file named for its look."),
            .mac("Render › Contact Sheet… (All looks) puts them on one page, and a look’s Try in Lens shows it inside the circle. Looks save with the scene."),
        ], commands: ["render.contactSheet"], control: "stage.looks",
           aliases: ["look", "looks", "colorway", "colourway", "variant", "variation", "model set", "multi-material", "multi material", "studio set", "configuration", "options"]),
        HelpTopic(id: "render", title: "Render a still", parts: [
            .web("RENDER › Still… saves the picture at the IMAGE size"),
            .web("(with a time estimate before you commit; Denoise, on by default, cleans the grain out of the finished still, so far fewer samples look finished)"), .mac("."),
            .mac("Stop Render saves exactly what has accumulated so far."),
            .mac("Shadow catcher floor keeps only the floor’s shadow, to place the product anywhere; Per-part mattes adds a folder with one cutout per part."),
            .mac("Render › Contact Sheet… shows the model in six studios, six finishes, every look or every mood on one labeled grid."),
        ], commands: ["render.still", "render.denoise", "render.stop", "file.saveImage", "render.contactSheet"], control: "stage.render",
           aliases: ["still", "png", "exr", "image", "picture", "oidn", "noise", "grain", "resolution", "print", "poster", "shadow catcher", "matte", "cutout", "contact sheet", "crit", "jpeg", "jpg", "tiff", "tif", "psd", "format", "screenshot", "save image", "include alpha"]),
        HelpTopic(id: "hdrPhoto", title: "HDR photo", parts: [
            .mac("Render › Still… › Format › HDR photo saves a HEIC any screen shows as the normal picture; an HDR screen shows its highlights brighter than white. It needs macOS 15 or later."),
        ], commands: ["render.still"], control: "stage.render",
           aliases: ["hdr", "heic", "gain map", "highlights", "glow", "bright", "photo"]),
        HelpTopic(id: "passes", title: "Render passes", parts: [
            .mac("Render › Render Passes… writes one layered EXR: the beauty, one layer per Light Rig light (they add up to the beauty), albedo, normal, depth, object and material ids, and the denoised beauty."),
        ], commands: ["render.passes"], control: "stage.render",
           aliases: ["passes", "aov", "layers", "exr", "depth", "normal", "albedo", "id", "matte", "clown", "composite", "nuke"]),
        HelpTopic(id: "region", title: "Region render", parts: [
            .mac("Region in VIEW (or View › Region Render), then drag a box on the stage: every sample goes into the box, the rest holds. Press it again to resume the whole frame."),
        ], commands: ["view.region"], aliases: ["region", "crop", "box", "detail", "zoom", "refine", "area"]),
        HelpTopic(id: "quality", title: "Quality, exposure and depth of field", parts: [
            .web("Quality — the Quality pills in IMAGE (Draft · Studio · Final) set how clean the render is; Exposure in LOOK brightens or pulls highlights back; Depth of field in CAMERA (Aperture + Focus) adds a shallow-focus blur"),
            .mac(" — or press Focus on a Point and click where it should be sharp."),
            .web("Uncheck Denoise preview to watch the raw path-trace resolve — the sand and fireflies settling into the image; the grain is the honest signal of an unconverged frame, not a flaw to hide."),
        ], control: "look.quality",
           aliases: ["quality", "lighting preset", "draft", "final", "bounces", "exposure", "ev", "brightness", "depth of field", "dof", "aperture", "focus", "blur", "denoise"]),
        HelpTopic(id: "converge", title: "Quality & image", parts: [
            .web("The image converges live as you watch — the viewport is the render."),
            .web("The readout by the controls says how converged the frame is — resolving → settling → clean → converged — an honest sample count, not a fake 100%, so you decide when it’s good enough to save."),
        ], commands: ["file.saveImage"], aliases: ["samples", "noise", "converge", "quality", "preview", "spp", "clean"]),
        HelpTopic(id: "lensLook", title: "Bloom and chromatic aberration", parts: [
            .web("Bloom (a soft glow off bright highlights and emitters) and Chromatic aberration (faint color fringes at the frame’s edges)"),
            .mac(" are in LOOK › Image Style. Both redraw as you drag and never re-render."),
        ], control: "look.styleFold", aliases: ["bloom", "glow", "chromatic aberration", "fringe", "lens look", "post"]),
        HelpTopic(id: "imageStyle", title: "Image style", parts: [
            .web("Image style — the Image style fold below Exposure grades the finished picture and never re-renders:"), .web("White balance in kelvin (6500 K is neutral, lower is cooler, higher warmer), Contrast, Saturation (0 is black and white), Vignette (darkens the corners), Sharpen, Bloom (a soft glow off bright highlights and emitters) and Chromatic aberration (faint color fringes at the frame’s edges)."),
            .web("Stills, films, turntables, batch frames and the contact sheet all get the same grade; EXR files and render passes stay scene-linear and ungraded."),
        ], control: "look.styleFold",
           aliases: ["white balance", "kelvin", "temperature", "contrast", "saturation", "vignette", "sharpen", "grade", "image style"]),
        HelpTopic(id: "trueColor", title: "True color", parts: [
            .mac("AgX softens bright colors toward white the way film does. True color keeps a product’s colors as chosen. Switch between them in LOOK › Image Style; neither re-renders."),
        ], control: "look.styleFold", aliases: ["agx", "true color", "tone", "tone map", "product color", "washed out"]),
        HelpTopic(id: "export", title: "Export & save", parts: [
            .web("↓ Save scene… writes the whole setup to one re-editable .rendre file"), .mac("."),
            .web("↓ To Rhino / Blender… hands the scene off as a GLB — named parts at real scale, every material in Cycles’ PBR vocabulary, plus the camera and the lighting setup as a cited reference."),
            .mac("Load Scene… puts a saved .rendre on this stage; one Undo brings back what was there."),
        ], commands: ["file.export", "file.save", "file.loadScene", "file.exportGLB"], control: "stage.export",
           aliases: ["load", "save", "glb", "rhino", "blender", "cycles", "handoff", "rendre file", "scene"]),
        HelpTopic(id: "manifest", title: "Manifest: weight and watertight", parts: [
            .mac("File › Export Manifest… writes a text manifest of the shown parts: triangle count, the mm bounding box, volume, a per-part watertight check naming any open part, and the weight in the material picked in the save panel."),
        ], commands: ["file.exportManifest"], aliases: ["weight", "grams", "volume", "watertight", "manifold", "density", "print", "cast"]),
        HelpTopic(id: "share", title: "Share link", parts: [
            .web("⊶ Copy share link puts the whole render — model, materials, camera, lighting — inside a URL (no upload, no account, no backend); paste it anywhere and opening it rebuilds the exact scene, ready to spin"),
            .mac("in Rendre on the web."),
        ], commands: ["file.shareLink", "file.export"], control: "stage.export",
           aliases: ["link", "url", "share", "crit", "send", "web"]),
        HelpTopic(id: "panels", title: "Put panels away", parts: [
            .mac("◂ on MAIN or PARTS puts that panel away; its tab at the stage’s edge brings it back. Click the open sidebar tab to put the sidebar away; any tab, or ‹ above them, brings it back."),
            .mac("Drag a card, such as Film or Motion, by its title to move it off the model."),
        ], commands: ["view.main", "view.parts", "view.sidebar"], control: "stage.collapse",
           aliases: ["hide", "collapse", "sidebar", "drawer", "more room", "full stage", "card", "move card", "drag card"]),
        HelpTopic(id: "clear", title: "Start over", parts: [
            .mac("Clear Scene empties the stage; one Undo puts it all back. New opens the default object in a new window."),
        ], commands: ["file.clear", "file.new"], control: "stage.clear", aliases: ["reset", "empty", "new", "start over"]),
        HelpTopic(id: "move", title: "Move, turn and resize a part", parts: [
            .web("Move things — select a part and the gumball appears: colored arrows move along an axis, rings turn, cubes scale that axis, the white center drags freely on screen, the amber cube scales uniformly."),
            .mac("The gumball button under the view controls, or View › Show Gumball, turns the handles on."),
        ], commands: ["view.gumball", "view.frameAll", "edit.part"], control: "nav.gumball",
           aliases: ["gumball", "gizmo", "move", "rotate", "turn", "scale", "resize", "mirror", "drop", "settle", "floor", "ground", "transform"]),
        HelpTopic(id: "parts", title: "Parts", parts: [
            .web("A part keeps the name you gave it: Rendre reads an object’s own name, and falls back to its layer name when the object has none"), .mac("."),
            .mac("In PARTS, a row’s eye hides the part, a click selects it and a double-click opens its material; double-click the name to rename it."),
            .mac("Right-click a part for Drop to Floor, Settle on Floor, Rotate 90°, Duplicate and Delete."),
            .mac("Drag a row to reorder. ⌘- or Shift-click selects several parts; right-click one to Paste, Link, Group or Explode them all."),
        ], commands: ["view.parts", "edit.hidePart", "edit.editMaterial", "edit.deselect", "edit.part"], control: "parts",
           aliases: ["outliner", "layers", "objects", "hide", "visibility", "select", "tree", "names", "rename", "isolate", "ghost", "copy material", "paste material", "frame", "right-click", "context menu", "reorder", "group", "ungroup", "folder", "explode group", "drop", "settle", "duplicate", "delete", "solo", "hide floor", "edit floor material"]),
        HelpTopic(id: "keys", title: "Keys & clicks", parts: [
            .web("⌘Z / ⇧⌘Z undo & redo (one history for the whole scene)"), .mac("."),
            .web("double-click a part to edit its material"), .mac("."),
            .web("↓ / ↑ the next or previous mood while the Moods strip is open"), .mac("."),
            .mac("Every command is in the menu bar; type a word in Help to find it there."),
        ], commands: ["edit.undo", "edit.redo"], aliases: ["shortcuts", "keyboard", "hotkeys", "undo", "redo"]),
        HelpTopic(id: "exact", title: "Type an exact value", parts: [
            .web("every slider shows its value beside its name, and that value is tappable: click it, type the number you want, press Enter."),
            .web("Double-click any handle to type an exact amount: degrees on a ring, a percent on a scale cube (100 = no change, 200 = double, 50 = half, a negative percent mirrors that axis), or a nudge on an arrow (1 = a small step, 100 = a big one)."),
        ], control: "env.rot", aliases: ["number", "field", "precise", "value", "slider"]),
        HelpTopic(id: "recipe", title: "Recipe in movies", parts: [
            .web("turn on Recipe in movies (Preferences) and every ↓ Render video — from Film, Shots, or a queued Batch item — embeds the keyed scene (camera, materials, lighting, your ◆ keys)"), .mac("."),
            .web("Drag that movie back onto the viewport and it rebuilds the animation, keys and all, ready to re-render"), .mac("."),
        ], commands: ["app.preferences"], aliases: ["magic", "embed", "metadata", "reopen", "experimental"]),
        HelpTopic(id: "recipePNG", title: "Recipe in renders", parts: [
            .web("turn on Recipe in renders (Preferences) and every saved ↓ Render still… PNG embeds the scene that made it (model, materials, camera, lighting, exposure) right inside the image file — no upload, no account."),
            .web("Drag a Rendre render back onto the viewport and it rebuilds that exact scene."),
            .web("If a PNG was saved with both AfterImage data and a full Recipe in renders scene, you’re asked which one you want — a quick light remix, or the whole scene reopened, ready to re-render."),
        ], commands: ["render.recipe", "app.preferences", "file.open"],
           aliases: ["magic", "png", "embed", "reopen", "reproduce", "metadata"]),
        HelpTopic(id: "otherComputers", title: "Use other computers", parts: [
            .mac("Use Other Computers, in the Render menu, lets a Windows PC running Rendre trace part of each still or render frames of a movie; the picture is the same."),
            .mac("Add the PC in Render › Computers…: name, address (name.local or IP), user. It needs OpenSSH Server and this Mac’s key."),
            .mac("Each computer gets a row under the bar; if one stops, its row says why and this Mac finishes."),
            .mac("A PC declines on battery, on another Rendre release, or while a program listed in its %LOCALAPPDATA%\\Rendre\\Superimpute\\busy.txt runs."),
        ], commands: ["render.useOthers", "render.computers"],
           aliases: ["superimpute", "network", "pc", "windows", "laptop", "share", "faster", "distributed", "ssh"]),
        HelpTopic(id: "tooltips", title: "Tooltips", parts: [
            .mac("Show tooltips, in Preferences, puts a short hint on each control; it is on by default."),
        ], commands: ["app.preferences"], aliases: ["hints", "hover", "help tags", "preferences", "settings"]),
        HelpTopic(id: "prefsExtras", title: "Auto-rotate, reference photo, benchmark", parts: [
            .mac("In Preferences: Auto-rotate when idle turns the view after 4 seconds without input; any touch stops it."),
            .mac("Reference image ghosts a photo over the stage to compare proportions; it is never rendered or saved."),
            .mac("Benchmark this computer times a fixed render; a bigger score is faster. Test scenes open the torch and the light meter."),
            .mac("Reset All Preferences returns every setting to its default and leaves scenes alone."),
        ], commands: ["app.preferences"], aliases: ["auto-rotate", "spin", "idle", "trace", "photo", "benchmark", "score", "test scenes", "torch", "reset"]),
        HelpTopic(id: "intelMacs", title: "On Intel Macs", parts: [
            .mac("Rendre needs macOS 14. On an Intel Mac, only what this page says was checked; nothing else is claimed."),
            .mac("Where the GPU has no hardware ray tracing, Explodre, Gumball, Region Render, Render Passes, exact-surface view cuts and Send to Wriggler are off: each failed or came out worse on the slower BVH kernel."),
            .mac("The first open prepares the path tracer for this GPU, up to 5 minutes; later opens take seconds. Updates prepare it again."),
            .mac("With Intel graphics alone it is prepared at each open, about a minute."),
        ], aliases: ["intel", "amd", "radeon", "x86", "old mac", "sonoma", "macos 14", "ray tracing", "unified memory"]),
        HelpTopic(id: "about", title: "How it renders", parts: [
            .web("Rendre is a real path tracer, running on your GPU"), .mac("through Metal."),
            .web("The image starts noisy and refines as it accumulates samples; that live, converging preview is the final render."),
            .web("The display transform is AgX, for filmic highlights."), .mac(" True color uses the Khronos PBR Neutral tone map."),
        ], aliases: ["path tracer", "gpu", "metal", "agx", "physics", "how"]),
    ]

    static func topic(_ id: String) -> HelpTopic? { all.first { $0.id == id } }
}
