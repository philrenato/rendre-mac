import AppKit
import RendreImport
import Metal
import UniformTypeIdentifiers
import RendreDoc
import RendreGPU
import RendreScene
import RendreShared
import simd
import RendreSuperimpute

/// Lets main-actor objects ride through a background closure; they are touched again only on main.
final class Unchecked<T>: @unchecked Sendable { let value: T; init(_ v: T) { value = v } }

enum DocumentTypes {
    static let rendre = "design.renato.rendre"
    /// The content type macOS assigns each extension (UTType(filenameExtension:) on macOS 15+), and
    /// Rendre's own exported type for .rendre.
    static let byExtension: [String: String] = [
        "rendre": rendre,
        "abc": "public.alembic",
        "stl": "public.standard-tesselated-geometry-format",
        "obj": "public.geometry-definition-format",
        "glb": "org.khronos.glb",
        "gltf": "org.khronos.gltf",
        "3dm": "com.mcneel.rhinoceros.3dm",
        "3mf": "org.3mf.3mf",
        "step": "org.iso.step", "stp": "org.iso.step", "iges": "gov.nist.iges", "igs": "gov.nist.iges",
        "usdz": "com.pixar.universal-scene-description-mobile",
        "usda": "com.pixar.universal-scene-description", "usdc": "com.pixar.universal-scene-description",
        "usd": "com.pixar.universal-scene-description",
        "mp4": "public.mpeg-4", "mov": "com.apple.quicktime-movie", "m4v": "com.apple.m4v-video", "webm": "org.webmproject.webm",
    ]
    static func isOpenable(_ url: URL) -> Bool { byExtension[url.pathExtension.lowercased()] != nil }
    /// A send from Rhino (RhinoLink): exported as design.renato.rendre.link; routed, never a document.
    static let link = "design.renato.rendre.link", linkExtension = "rendrelink"
    static var contentTypes: [UTType] {
        byExtension.keys.sorted().compactMap { UTType(filenameExtension: $0) }
    }
}

/// Maps files to Rendre's document types by extension, so the app opens them whether or not Launch
/// Services has read the bundle's declarations (an unbundled run has none).
final class DocController: NSDocumentController {
    override func typeForContents(of url: URL) throws -> String {
        if let t = DocumentTypes.byExtension[url.pathExtension.lowercased()] { return t }
        return try super.typeForContents(of: url)
    }
    override func documentClass(forType typeName: String) -> AnyClass? { Document.self }
    override var defaultType: String? { DocumentTypes.rendre }
    /// A RENDRE_TEST_SCRIPT run leaves Open Recent as it found it.
    override func noteNewRecentDocumentURL(_ url: URL) {
        if MainActor.assumeIsolated({ TestScript.path }) == nil { super.noteNewRecentDocumentURL(url) }
    }
    /// A PNG opens in AfterImage's retouch window (it is never a document).
    override func openDocument(withContentsOf url: URL, display: Bool, completionHandler: @escaping (NSDocument?, Bool, Error?) -> Void) {
        if url.pathExtension.lowercased() == DocumentTypes.linkExtension {
            // a send from Rhino: routed by its link, never opened as a document
            MainActor.assumeIsolated { LinkRouter.open(url) }
            completionHandler(nil, false, nil)
            return
        }
        if url.pathExtension.lowercased() == "png" {
            // as a drop on the front window: recipe, AfterImage or the chooser between them
            MainActor.assumeIsolated {
                if let d = (currentDocument ?? documents.last) as? Document, d.window != nil { d.openPNG(url) } else { _ = AfterImageRetouch.open(url) }
            }
            completionHandler(nil, false, nil)
            return
        }
        super.openDocument(withContentsOf: url, display: display, completionHandler: completionHandler)
    }
    override func runModalOpenPanel(_ openPanel: NSOpenPanel, forTypes types: [String]?) -> Int {
        openPanel.allowedContentTypes = DocumentTypes.contentTypes + [.png]
        return openPanel.runModal().rawValue
    }
}

/// One window per document. The file is read again when it is saved, so the document keeps no copy
/// of the geometry once the GPU holds it: Save writes the source scene (or the web's import of the
/// mesh) with the live camera as look.cam.
final class Document: NSDocument {
    nonisolated(unsafe) var sourceURL: URL?
    private(set) var viewport: Viewport?
    private(set) var drawer: MaterialDrawer?
    private(set) var envDrawer: EnvironmentDrawer?
    private(set) var editor: MaterialEditor?
    private(set) var tabs: EdgeTabs?
    /// The environment as the window shows it; Save writes it as `env`.
    private(set) var env = EnvironmentState()
    /// The dome on the GPU: its image key and importance-table size.
    private(set) var uploadedEnv: (key: String, cw: Int, ch: Int)?
    /// The image key being packed for upload.
    private var requestedEnv: String?
    /// The state before the slider now held moved; its release registers one undo back to it.
    private var envDragStart: EnvironmentState?
    /// The last state shown while its dome was on the GPU: a dome that fails to load returns the window to it.
    private var settledEnv = EnvironmentState()
    /// A change whose dome is still loading: its undo step is registered once the dome is on the GPU, and never
    /// when the load fails (NSUndoManager can drop a step's action but leaves its group as an empty undo).
    private var pendingEnvUndo: (key: String, old: EnvironmentState, actionName: String)?
    /// Library material applied per rt.parts index since the file was read; Save writes them as each part's mat.
    private(set) var assignments: [Int: Int] = [:]
    /// rt.parts names of the loaded scene (imports, then the Floor).
    private(set) var partNames: [String] = []
    func setPartName(_ pi: Int, _ n: String) { if pi >= 0 && pi < partNames.count { partNames[pi] = n } }
    /// The imports in the parts list's order (the Floor is pinned last); Save writes the parts in this order.
    var partOrder: [Int] = []
    /// Groups (rtGroupParts): a part's group id, each group's name, the folders shut in the list (not saved) and the
    /// rows picked to group (⌘- or shift-click).
    var partGroup: [Int: String] = [:]
    var groupNames: [String: String] = [:]
    var groupCollapsed: Set<String> = []
    var groupPick: Set<Int> = []
    /// The Separate / Linked chooser while it asks, and what it would apply (Document+Selection).
    var chooser: ApplyChooser?
    var chooserTarget: (parts: [Int], material: Int)?
    /// What the last compose did to the parts' order: per composed part, its index in the source; nil when unchanged.
    var composedOrder: [Int]?
    /// rtMats as loaded; a scene material (cat scene / scene-ground) is edited in place here, as the web does.
    private(set) var matRows: [MatRecord] = []
    /// p.matIdx per part: the rtMats row a part names, kept while it wears an override.
    var libRows: [Int] = []
    /// p.matOverride per part, and the overrides the file carried (Save rewrites only what changed).
    private(set) var overrides: [Int: MatRecord] = [:]
    private var loadedOverrides: [Int: MatRecord] = [:]
    /// The mats row each overridden part's record is packed into; a part keeps its row once it has one.
    private var overrideRows: [Int: Int] = [:]
    private var nextOverrideRow = 0
    /// Scene rows edited in place, written back as their parts' mat.
    private var sceneEdited = Set<Int>()
    /// rt.groundMatIdx: the floor row the scene booted with.
    private(set) var freshGroundRow = -1
    private(set) var mmPerUnit = ImportScale.stageMMPerUnit
    /// rtMMSource: where mmPerUnit came from (the scene's mm.source).
    private(set) var mmSource = "stage units"
    /// The imported file's extension the scale was read from (mm.ext).
    private(set) var mmExt: String?
    var textureIds: [String] = []
    /// The texture library (rt.texLib), as loaded plus every picture applied since; Save writes it as `textures`.
    var textures: [TextureEntry] = []
    /// The labels (each part's, and those on no part), their pictures by hash, the uniform and atlas last bound, the
    /// selected label, Click to place armed, and the state before a Size, Opacity or Rotation drag (one undo step).
    var labels = LabelState()
    var labelImages = LabelImages()
    /// The clips video labels play, and the scene clock they follow (seconds; never saved).
    var labelVideos = LabelVideos()
    var labelTime = 0.0
    var labelPacked: LabelPack.Packed?
    var labelSel: LabelRef?
    /// Field media: rt.volTime (scene time, never saved), rt._volResume, and the bakes by part and triangle count.
    var volTime = 0.0
    var volResume: [String: Double] = [:]
    var volumeBakes: [String: VolumeField.Bake] = [:]
    var volumeBakeRefused: Set<String> = []
    /// Image loads: a count per request, and the newest per part and slot (applyImage keeps only that one).
    var imageSeq = 0
    /// Counts the scenes this window has loaded: work begun on one lands only while it is still the one shown (an
    /// object's identity can come back at the same address once the old scene is freed).
    var sceneGeneration = 0
    var imageLatest: [String: Int] = [:]
    /// The editor preview's notification, removed when the window closes.
    private var previewObserver: NSObjectProtocol?
    /// The bake key ("part|floats") a background bake is computing; the field binds when it lands.
    var volumeBaking: String?
    /// The last bake, for a script: it ran off the main thread, and the largest fraction the viewport progress showed.
    var volumeBakeSeen: (offMain: Bool, shown: Double)?
    var labelPick = false
    var labelSlideStart: LabelState?
    /// Per rt.parts index: the part carries UVs (the Mapping row's UV choice).
    var partHasUV: [Bool] = []
    /// The part the editor shows, -1 for none.
    private(set) var editorPart = -1
    /// The part's material before the slider now held (or the color now moving) changed it.
    var matDragStart: PartMaterial?
    /// The editor shows a rendered preview of its record (not a library swatch), so each landed render applies.
    private var previewPending = false
    var home: OrbitCamera?
    /// The camera as of the last settled change; a gesture's end registers one undo back to it.
    var settled: OrbitCamera?
    var loading = false
    /// A swap asked for while a load ran: that load's result is dropped and the newer source loads after it.
    private var reloadAfterLoad = false
    // SCENE (Document+Scene.swift)
    /// Add to scene: the next Import lands beside the parts on the stage.
    var addToScene = false
    /// Scene states written for Import, Clear and their undo steps, one file each.
    var sceneDir: URL?
    var sceneSeq = 0
    /// Shown once the scene a swap asked for is on the stage.
    var sceneMessage: String?
    /// A send from Rhino waiting for the stage (Document.queueLink): only the latest is kept.
    var pendingLink: (env: LinkEnvelope, model: URL, envelope: URL)?
    /// The link of a send being merged (from receiveLink until its scene has loaded): a send that arrives meanwhile
    /// belongs to this window, though the stage does not carry the link yet.
    var receivingLinkId: String?
    /// The last message a scene change showed (sceneMessage is cleared once flashed); read by the gates.
    var lastSceneMessage: String?
    var linkTimer: Timer?
    var exportCard: ExportCard?
    // Compare A / B (ABCompare.swift)
    var abPhase = ABPhase.idle
    var abA: URL?
    /// The Render Still sheet's values for this window; a new window starts from the last still's.
    var stillSettings: StillSettings = {
        var s = Document.lastStill; s.transparent = false; s.aspect = StillSettings.savedAspect; return s
    }() { didSet { viewport?.controls.look.image.show(stillSettings) } }
    nonisolated(unsafe) private static var lastStill = StillSettings()
    /// A new window starts from these.
    func rememberStill(_ s: StillSettings) {
        var s = s
        if let f = fileFrame, s.longEdge == f.asked.long { s.longEdge = f.own.long }
        Self.lastStill = s
    }
    /// The picture shape and long edge the open file asked for (look.frame), and this window's own from before it.
    var fileFrame: (asked: (aspect: Double, long: Int), own: (aspect: Double, long: Int))?
    private var stillSheet: StillSheet?
    var stillJob: StillJob? { didSet { holdStageForStill() } }
    /// Superimpute: the split the next still started here takes (its main pass; a catcher's floor pass is traced whole).
    var pendingSplit: StillSplit?
    /// The Superimpute run of the still in progress, and the last one's summary (its end line and every computer's share).
    var superimputeRun: SuperimputeRun?
    var lastSuperimpute: SuperimputeSummary?

    // render queue (Document+Queue.swift)
    /// Per import, in partNames order: bounds, uid, excludeFromFraming (PreparedScene).
    var partBoxes: [(mn: SIMD3<Double>, mx: SIMD3<Double>)?] = []
    var partUids: [String?] = []
    var partExcluded: [Bool] = []
    /// Per import: from its source points to where it stands (Placement); absent is where the source has it.
    var placements: [Int: simd_double4x4] = [:]
    /// Per import: the clips of a rigged model (Document+Rig.swift); ▶ Play under way; the Motion card and its part.
    var rigs: [Int: RigPart] = [:]
    /// Alembic parts whose .abc was not found (by import index): the file's name.
    var clipsMissing: [Int: String] = [:]
    var rigPlay: RigPlay?
    /// A Speed or Offset drag's state at its first move, by clock: the one undo step's "before".
    var motionDrag: [ObjectIdentifier: MotionState] = [:]
    var motionCard: MotionCard?
    var motionPart = -1
    /// The Motion card (every moving row), and whether the import now loading is a rigged one that opens it.
    var motionsCard: MotionsCard?
    var autoMotionPending = false
    /// The Wriggler links this window opened (Wriggler.swift).
    let wrig = WrigglerLinks()
    var sceneLoadedOnce = false
    /// The gumball (Gumball.swift); Settle's animation under way; the rotate drag's 45° snap (rt.gizSnap).
    var gumball: GumballView?
    var settling = false
    var gizSnap = false
    /// Per import: the material link it shares (p.matLink); the part Link Material copied (_matLinkClip).
    var partLink: [Int: String] = [:]
    /// Per import as loaded: matFrom (where the import's material came from).
    var partFrom: [String?] = []
    /// Per import: cut from the file's exact surfaces (PARTS marks it).
    var partExact: [Bool] = []
    var linkClip: Int?
    /// The light (or the whole rig) PARTS has picked: the gumball moves it. The LIGHTS folder shut.
    var lightPick: LightPick?
    /// The Roll control's value when its drag began.
    var rollDragStart: Double?
    /// True while a batch item has put the Tracks' moved parts on the stage.
    var batchTrackMoved = false
    /// The batch's `shared` table as the file had it (Windows keeps one copy of the blobs its items share there); written back as it was.
    var batchShared: JSON?
    var lightsCollapsed = false
    /// A script run's failed load (the message the alert would have shown).
    var loadFailure: String?
    /// The look panel (Document+Look.swift): something dialed this session (Save writes the look), the Wide/Fit/Tight
    /// distance (rt.frameFit) and the picks shown, a drag's start, click to focus armed.
    var lookEdited = false
    var frameFit = 1.9
    var fitPick: String? = "1.9"
    var qualityPick: String? = "studio"
    var lookDragStart: LookState?
    var lensDragStart: OrbitCamera?
    var shiftDragStart: OrbitCamera?
    var focusArmed = false
    /// Click for a Highlight (Document+Highlight.swift): armed, and its target (false: a Light Rig light; true: an
    /// HDRI Edit strobe). Neither is saved.
    var highlightArmed = false, highlightStrobe = false
    /// The light whose menu's Aim at… waits for a part.
    var aimArmed: Int?
    /// The studio's turn when the twist under way was taken.
    var twistFrom: Double?
    /// Highlights placed (a script waits on it: a strobe's lands once its dome is read).
    var highlightsPlaced = 0
    /// Measure (Document+Look.swift): on, and the points placed (two make a distance).
    var measureOn = false
    var measurePts: [SIMD3<Double>] = []
    /// Section (a view aid, never saved): on, the axis, the slice (−100…100 of ±1.8 units), the side kept.
    var sectionOn = false, sectionAxis = 1, sectionSlice = 0.0, sectionSign = 1.0
    /// ✎ Markup's overlay and toolbar (Markup.swift), made on first use.
    var markupView: MarkupView?
    /// Paint (Document+Paint.swift): the stage taking strokes, the brush, each part's triangles for it, a stroke's
    /// touched triangles before it (its undo), the stroke view.
    var paintOn = false
    var paintBrush = PaintBrush()
    var paintCache: [Int: PaintIndex] = [:]
    var paintStroke: [Int: [Float]] = [:]
    /// The view cut (Document+Recut), and each exact part's paint as the dabs and fills that made it (at rest).
    var recut = RecutState()
    var paintLogs: [Int: [PaintOp]] = [:]
    /// A stroke's exact parts' logs before it (its undo).
    var paintLogBefore: [Int: [PaintOp]] = [:]
    /// A stroke's touched triangles (lean index) as part and part-local index.
    var paintStrokeLocal: [Int: (part: Int, local: Int)] = [:]
    /// A still waiting on its cut.
    var stillCutting = false
    /// Exact parts whose paint came from a file with no dab log: they stay on the cut it was laid on.
    var recutPaintBlocked: Set<Int> = []
    var paintView: PaintView?
    var markupBar: MarkupBar?
    /// The part a rebuilt scene selects once it is on the stage (a Duplicate's copy; -1 none).
    var pendingSelection: Int?
    /// Script runs settle at once (no animation frames) unless a step asks for the motion.
    nonisolated(unsafe) static var instantSettle = TestScript.path != nil
    var importTriangles = 0
    /// The scene's look record as loaded, for batch snapshots the web reads (exposure, bounces, depth of field).
    var lookExposure: Double?, lookBounces: Double?
    var lookDof: (aperture: Double, focusBias: Double, focusAbs: Double?) = (0, 0, nil)
    var batchItems: [BatchItem] = []
    var batchIdSeq = 1
    var batchRunning = false { didSet { holdStageForStill() } }
    var batchPaused = false { didSet { holdStageForStill() } }
    var batchStopping = false
    /// The stage holds its picture while a still renders or a running batch is not paused (Viewport.holdsForStill).
    private func holdStageForStill() {
        viewport?.holdsForStill = stillJob != nil || (batchRunning && !batchPaused)
        keepAwake()
    }
    /// A long film is often left alone: the Mac does not go to sleep by itself while one renders (its screen may).
    private var awake: NSObjectProtocol?
    private func keepAwake() {
        let on = movieRecording || stillJob != nil || (batchRunning && !batchPaused)
        if on, awake == nil { awake = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Rendering") }
        if !on, let a = awake { ProcessInfo.processInfo.endActivity(a); awake = nil }
    }
    var budgetHours: Double?
    /// The batch item rendering: when it began and what its still last said of the time left.
    struct BatchLive { var id: Int; var start: Date; var traceLeft: Double? = nil; var inPost = false }
    var batchLive: BatchLive?
    /// The stage's rate at rest when the batch started (the stage is held while it runs).
    var batchStageK: Double?
    /// A movie rendering: frames done, of how many, since when.
    var movieProgress: (done: Int, of: Int, t0: Date)?
    var budgetPriority = 0.0
    var batchFolder: URL?
    /// The batch's identity and where its last run wrote (the file's batch.uid and batch.folder, r00000-460).
    var batchUid: String?
    var batchFolderRecord: BatchFolderRecord?
    /// The file opened on a batch that stopped part way: the drawer offers to finish it.
    var batchResumeOffer = false
    /// A splice that could not write was said once.
    var batchSpliceWarned = false
    /// Finish was clicked and its run has not begun yet (its checks and splice come first).
    var batchStarting = false
    /// Renders started this session (the crash and GPU hooks count from 1).
    var batchRenderCount = 0
    var batchDrawer: BatchDrawer?
    /// rt.customShots: saved shot recipes, scene-local.
    var customShots: [ShotPreset] = [] { didSet { refreshViews() } }
    /// The saved view last picked or saved (CAMERA › Views), which Rename… and Delete act on.
    var currentViewId: String?
    /// Floor shadow where a slider drag began.
    var floorDragStart: Double?
    /// Looks (Looks.swift): saved colorways, scene-local; Save writes them as `looks`.
    var looks: [SavedLook] = []
    /// The last mood worn and its seed (Moods.swift); Save writes it as `mood`.
    var mood: MoodState.Pick?
    var shotsCard: ShotsCard?
    var shotSession: ShotSession?
    var shotPreviewTimer: Timer?
    var turntableCard: TurntableCard?
    var turntable = TurntableSettings()
    /// A movie (Turntable, Film, a Batch film) is rendering; Stop sets movieCancel and keeps the frames done.
    var movieRecording = false { didSet { keepAwake() } }
    /// A motion blurred frame's moments are being posed (gates count frames, not moments).
    var posingMoment = false
    var movieCancel = false
    /// Frames of the movie being written that an earlier run finished (Resume).
    var movieResumed = 0
    let filmKeep = FilmKeepState()
    var previewTimer: Timer?
    /// The last turntable's file, frames written, frames planned, and failure.
    var lastTurntable: (url: URL, frames: Int, planned: Int, failure: String?)?
    // Film (Document+Film.swift)
    /// kf.keys: the Film timeline, spread evenly across film.duration.
    var filmKeys: [FilmKey] = []
    /// kf._cur: the key the nav row shows, -1 for none.
    var filmCur = -1
    /// kf.active: armed once two keys exist (the file's keysActive).
    var filmKeysActive = false
    var film = FilmSettings()
    var filmCard: FilmCard?
    /// ▶ Preview is stepping the timeline.
    var filmPreviewing = false
    /// The last film's outcome and its render info (the web's __rtLastFilmMeta).
    var lastFilm: MovieOutcome?
    var filmInfo: (json: [String: Any], name: String)?
    /// The Film card's status line (filmNote).
    var filmNote = ""
    /// A Shots move baked by ↓ Render… and nothing edited since: a Film aspect change re-bakes it.
    var pendingShotRebake: ShotSession?
    // Animation (Animation.swift): the ANIMATION drawer's switches, the preview's session and clock
    var anim = AnimSettings()
    var animRun: AnimRun?
    var animEnding: Task<Void, Never>?
    var animScrubTask: Task<Void, Never>?
    var animPlaying = false, animPaused = false
    var animP = 0.0
    var animPlayGen = 0
    var animKeyN = 0
    var animOwnShot = false
    /// A run is posing clips under its explode: posing a rigged part leaves the explode's solve in place.
    var animKeepsExplode = false
    /// A session's stage is being put back (animEnd has not finished).
    var animEndBusy = false
    var animStepLast: Double?
    var animRenderCard: RenderAnimCard?
    // Autosave (Persistence.swift)
    /// The source scene without geometry, the look composed onto it, and this window's store.
    var skeleton: Data?
    /// The scene's Filigrana block as loaded (Document+Filigrana).
    var fili: Filigrana?
    /// Particles (Document+Particles): the numbers each part's stage was built with, the specks' render parts, an editor to reopen.
    var particleBuilt: [Int: [String: JSONValue]] = [:]
    var speckParts: [(rp: Int, owner: Int)] = []
    var reopenEditorPart = -1
    /// The specks' motion data and the first speck's index among the GPU's spheres (Document+Particles).
    var speckMotion: [Particles.Derived] = []
    var speckFirstSphere = 0
    var speckLoopU = 0.0
    var autosave: AutosaveSession?
    /// The file as this window opened it, kept before the first save over it (File › Revert To › Last Opened).
    var openedCopy: URL?
    /// A revert found unsaved edits to lose (a script run records the question instead of asking).
    var revertAsked = false
    /// An autosaved look laid over the source at the next load (a restored window).
    var pendingOverlay: Data?
    /// A restored window: it was edited when stored, and the one line that says it was restored.
    var restoredEdited = false
    /// Close's Save, waiting for the save to finish.
    var saveThenClose: ((Bool) -> Void)?
    var restoreNote: String?
    var autosaveSnapshotAt: Date?
    var importedNameForAutosave: String? { importedName }
    func setImportedName(_ n: String) { importedName = n }
    // Explodre (Document+Explodre.swift)
    var ex = ExplodreModel()
    // Light Rig (Document+Lights.swift)
    /// rt.lights: the rig the stage renders with; Save writes it as `lights`.
    var lights: [SceneLight] = []
    /// rt.audioBake: the loaded track's envelope; Save writes it as `audioBake`.
    var audioBake: AudioBake?
    /// rt._envBeforeRig: the environment intensity before the rig's first light dimmed it.
    var envBeforeRig: Double?
    /// The rig before the control now held moved; its release registers one undo step back to it.
    var rigDragStart: RigState?
    var rigColorTimer: Timer?
    var breakupPreviewTimer: Timer?
    /// The last still's outcome (the script hook reads it).
    private(set) var lastStillResult: StillResult?
    /// What output files are named after (the web's rt._importedName).
    nonisolated(unsafe) private(set) var importedName: String?

    var isReady: Bool { !loading && viewport?.renderer != nil }

    override class var autosavesInPlace: Bool { false }
    // File › Revert To and Browse All Versions read the system version store (NSFileVersion), which only Save and
    // Save As fill (Document+Versions.swift); preservesVersions stays off, so nothing is versioned in the background.
    override class var readableTypes: [String] { Array(Set(DocumentTypes.byExtension.values)) }
    override class var writableTypes: [String] { [DocumentTypes.rendre] }
    override class func isNativeType(_ type: String) -> Bool { type == DocumentTypes.rendre }

    /// Every document starts as the web's boot scene, the default object on the stage named for it, until a file is
    /// read into it: a new window, and an untitled one AppKit restores at launch (made by init() with no contents).
    override init() {
        super.init()
        sourceURL = AppPaths.defaultObject
        importedName = FileNaming.importedName(fromFile: "default object.glb")
    }

    convenience init(type typeName: String) throws {
        self.init()
        fileType = typeName
    }

    /// An unsaved window is named for the model on its stage (the default object, then whatever was imported), a cleared
    /// one Untitled; a copy (File › Duplicate) keeps the name it was given.
    private var givenName: String?
    override var displayName: String! {
        get {
            guard fileURL == nil, givenName == nil else { return super.displayName }
            if sourceURL == AppPaths.defaultObject { return "default object" }
            return hasImports ? importedName ?? super.displayName : super.displayName
        }
        set { givenName = newValue; super.displayName = newValue }
    }

    override func read(from url: URL, ofType typeName: String) throws {
        guard DocumentTypes.isOpenable(url) else { throw CocoaError(.fileReadUnsupportedScheme) }
        // the geometry is read from Rendre's own copy, so a source moved or replaced later can't change what Save writes
        SourceStore.release(sourceURL)
        sourceURL = SourceStore.own(url) ?? url
        importedName = nil
        if SceneSource.meshExtensions.contains(url.pathExtension.lowercased()) {
            importedName = FileNaming.importedName(fromFile: url.lastPathComponent)
        }
    }

    override func makeWindowControllers() {
        let side = MaterialDrawer.width + EdgeTabs.width
        let win = FieldWindow(contentRect: NSRect(x: 0, y: 0, width: 1100 + side, height: 720),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        win.minSize = NSSize(width: 480 + side, height: 360)
        win.tabbingMode = .disallowed
        win.collectionBehavior.insert(.fullScreenPrimary)
        win.addTitlebarAccessoryViewController(Wordmark.accessory())
        win.isRestorable = false   // the autosave (Persistence.swift) reopens the working scenes; AppKit's restoration is off
        let dev = GPUContext.preferredDevice()!   // the one device GPUContext also takes
        let vp = Viewport(frame: NSRect(x: 0, y: 0, width: 1100, height: 720), device: dev)
        vp.onOpenRequest = { [weak self] urls in self?.open(urls) }
        vp.onImageDrop = { [weak self] u, pi in self?.imageDropped(u, on: pi) ?? false }
        vp.onCameraGestureEnded = { [weak self] in self?.cameraSettled() }
        vp.jobHoldsView = { [weak self] in self?.viewHeldForJob ?? false }
        vp.onCameraChanged = { [weak self] in self?.recutSoon() }
        vp.onSelectionChanged = { [weak self] pi in self?.selectionChanged(pi) }
        vp.onMaterialDrop = { [weak self] mi, pi in self?.apply(mi, to: pi) }
        vp.onMaterialDropRule = { [weak self] mi, pi, p, sel, prim in self?.materialDropped(mi, on: pi, at: p, sel: sel, prim: prim) ?? false }
        vp.selectionQuery = { [weak self] in self?.selection() ?? [] }
        vp.onSelectOne = { [weak self] pi in self?.selOne(pi) }
        vp.onTogglePick = { [weak self] pi in self?.selToggle(pi) }
        wireLens(vp)
        wireLooks(vp)
        wireMoods(vp)
        wireExplodre(vp)
        wireGumball(vp)
        vp.onStillStop = { [weak self] in self?.stopStill() }
        vp.onRenderStill = { [weak self] in self?.renderStill(nil) }
        vp.safeAspect = stillSettings.aspect
        // The sidebar holds both drawers in one frame; the edge tabs choose which one shows. Neither is
        // ever removed, resized or rebuilt.
        let dr = MaterialDrawer(frame: .zero)
        dr.onApply = { [weak self] mi in self?.swatchClicked(mi) }
        let ed = EnvironmentDrawer(frame: .zero)
        ed.onPick = { [weak self] slug in self?.studioClicked(slug) }
        ed.onEditHDRI = { [weak self] in self?.editHDRI(nil) }
        ed.onEdit = { [weak self] s, final in self?.envEdited(s, final: final) }
        ed.onBackground = { [weak self] c in self?.backgroundEdited(c) }
        wireFloor(ed)
        wireLightRig(ed.rig)
        dr.onDoubleClick = { [weak self] mi in self?.swatchDoubleClicked(mi) }
        vp.onPartDoubleClick = { [weak self] pi in self?.openEditor(pi) }
        let me = MaterialEditor(frame: .zero)
        me.onEdit = { [weak self] m, final in self?.editorEdited(m, final: final) }
        me.onReset = { [weak self] in self?.resetEditedPart() }
        me.onClose = { [weak self] in self?.showTab(1) }
        me.viewDirection = { [weak vp] in vp?.camera?.basis.forward }
        wireImageEditing(me, vp)
        if let lr = me.labelRow { wireLabels(lr, vp) }
        if let pr = me.paintRow { wirePaint(pr) }
        wireImage(vp)
        wireLook(vp)   // after the labels: its click hook goes first, then the labels'
        wireVolume(me)
        previewObserver = NotificationCenter.default.addObserver(forName: Swatches.previewReady, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.editorPart >= 0, self.previewPending,
                      Swatches.shared.previewOwner == ObjectIdentifier(self) || Self.mutated("previewAnyWindow") else { return }
                self.editor?.setPreview(Swatches.shared.previewImage)
            }
        }
        wireAnimation(vp)
        vp.onShots = { [weak self] in self?.openShots() }
        vp.onTurntable = { [weak self] in self?.openTurntable() }
        vp.onFilm = { [weak self] in self?.openFilm() }
        vp.onMotion = { [weak self] in self?.openMotions() }
        vp.onStillPause = { [weak self] in self?.batchPauseToggle() }
        vp.controls.onImport = { [weak self] in self?.importModel(nil) }
        vp.controls.onAddToScene = { [weak self] on in self?.addToScene = on }
        vp.controls.sceneSize.onCommit = { [weak self] mm in self?.setSceneSize(mm: mm) }
        vp.controls.onClear = { [weak self] in self?.clearScene(nil) }
        vp.controls.onCompare = { [weak self] in self?.compareAB(nil) }
        vp.controls.onExport = { [weak self] in self?.openExport(nil) }
        vp.parts.onSelect = { [weak self] pi in self?.partRowClicked(pi) }
        vp.parts.takeRow = { [weak self] pi in self?.aimRow(pi) ?? false }
        vp.parts.onEscape = { [weak self] in self?.aimEscape() ?? false }
        vp.parts.onDoubleClick = { [weak self] pi in self?.openEditor(pi) }
        vp.parts.onRename = { [weak self] pi, n in self?.renamePart(pi, n) }
        vp.parts.menuFor = { [weak self] pi in self?.partMenu(pi) }
        vp.parts.onReorder = { [weak self] pi, t in self?.movePart(pi, before: t) }
        vp.parts.canReorder = { [weak self] pi, t in self?.canMove(pi, before: t) ?? false }
        vp.parts.onPick = { [weak self] pi in self?.selToggle(pi) }
        vp.parts.onGroupPick = { [weak self] g in guard let self else { return }; self.selAdd(self.partGroup.filter { $0.value == g }.map(\.key).sorted()) }
        vp.parts.onGroupToggle = { [weak self] g in self?.toggleGroupCollapsed(g) }
        vp.parts.onGroupRename = { [weak self] g, n in self?.renameGroup(g, n) }
        vp.parts.groupMenuFor = { [weak self] g in self?.groupMenu(g) }
        vp.parts.onLightPick = { [weak self] i in self?.pickLight(i) }
        vp.parts.onLightOn = { [weak self] i, on in self?.setLightsOn(i, on) }
        vp.parts.onLightsToggle = { [weak self] in guard let self else { return }; self.lightsCollapsed.toggle(); self.refreshParts() }
        vp.parts.lightMenuFor = { [weak self] i in self?.lightMenu(i) }
        vp.parts.onLightEdit = { [weak self] i in self?.editLight(i) }
        vp.parts.onLabelPick = { [weak self] p, k in self?.selectLabel(self?.labelSel == LabelRef(part: p, k: k) ? nil : LabelRef(part: p, k: k)) }
        vp.parts.onLabelEye = { [weak self] p, k in self?.toggleLabelHidden(LabelRef(part: p, k: k)) }
        vp.parts.onLabelDelete = { [weak self] p, k in self?.removeLabel(LabelRef(part: p, k: k)) }
        vp.parts.labelMenuFor = { [weak self] p, k in self?.labelMenu(LabelRef(part: p, k: k)) }
        vp.partMenu = { [weak self] pi in self?.partMenu(pi) }
        vp.stageMenu = { [weak self] pi in self?.stageMenu(pi) }
        vp.parts.onEye = { [weak self] pi, on in self?.setPartVisible(pi, on) }
        vp.parts.onHold = { [weak self] pi in self?.exCycleHold(pi) }
        vp.aimAnchor = { [weak self] i in self?.exAimAnchor(i) }
        vp.onAim = { [weak self] i, d in self?.exAim(i, by: d) }
        vp.onAimEnd = { [weak self] _ in self?.exEdited() }
        let bd = BatchDrawer(frame: .zero)
        bd.document = self
        let tb = EdgeTabs(titles: ["environment", "materials", "editor", "batch"],
                          tips: ["Swap the studio to relight", "The Rendre material library", "Tune the selected part's material",
                                 "Queue stills, walk away, come back to the files"])
        tb.onSelect = { [weak self] i in self?.tabClicked(i) }
        tb.onReopen = { [weak self] in self?.setSidebarCollapsed(false) }
        let root = NSView(frame: win.contentLayoutRect)
        vp.translatesAutoresizingMaskIntoConstraints = false
        stageToDrawer = vp.trailingAnchor.constraint(equalTo: dr.leadingAnchor)
        stageToTabs = vp.trailingAnchor.constraint(equalTo: tb.leadingAnchor)
        for v in [vp, dr, ed, me, bd, tb] as [NSView] { root.addSubview(v) }
        NSLayoutConstraint.activate([
            vp.leadingAnchor.constraint(equalTo: root.leadingAnchor), vp.topAnchor.constraint(equalTo: root.topAnchor),
            vp.bottomAnchor.constraint(equalTo: root.bottomAnchor), stageToDrawer!,
            dr.trailingAnchor.constraint(equalTo: tb.leadingAnchor), dr.topAnchor.constraint(equalTo: root.topAnchor),
            dr.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            ed.leadingAnchor.constraint(equalTo: dr.leadingAnchor), ed.trailingAnchor.constraint(equalTo: dr.trailingAnchor),
            ed.topAnchor.constraint(equalTo: root.topAnchor), ed.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            me.leadingAnchor.constraint(equalTo: dr.leadingAnchor), me.trailingAnchor.constraint(equalTo: dr.trailingAnchor),
            me.topAnchor.constraint(equalTo: root.topAnchor), me.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bd.leadingAnchor.constraint(equalTo: dr.leadingAnchor), bd.trailingAnchor.constraint(equalTo: dr.trailingAnchor),
            bd.topAnchor.constraint(equalTo: root.topAnchor), bd.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            tb.trailingAnchor.constraint(equalTo: root.trailingAnchor), tb.topAnchor.constraint(equalTo: root.topAnchor),
            tb.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        envDrawer = ed
        editor = me
        batchDrawer = bd
        tabs = tb
        win.contentView = root
        viewport = vp
        drawer = dr
        let savedTab = UserDefaults.standard.integer(forKey: Self.tabKey)
        showTab(TestScript.path == nil && savedTab > 0 && savedTab <= 2 ? savedTab - 1 : 1)
        let wc = NSWindowController(window: win)
        wc.shouldCascadeWindows = true
        addWindowController(wc)
        installMoodKeys(wc)
        win.center()
        load()
    }

    /// Reads, packs and uploads on a background queue; the viewport shows each stage.
    func load() {
        guard let vp = viewport else { return }
        if loading { reloadAfterLoad = true; return }
        loading = true
        vp.renderer = nil
        let url = sourceURL
        let beside = fileURL?.deletingLastPathComponent()
        let overlay = pendingOverlay
        pendingOverlay = nil
        vp.showProgress(url == nil ? nil : "Opening \(url!.lastPathComponent)…", step: 0)
        vp.showHint(false)
        let box = Unchecked((self, vp))
        let t0 = Date()
        DispatchQueue.global(qos: .userInitiated).async {
            func stage(_ s: PreparedScene.Stage, _ n: Int) {
                guard url != nil else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { box.value.1.showProgress(s.rawValue + "…", step: n) } }
            }
            let steps: [PreparedScene.Stage: Int] = [.reading: 0, .packing: 1, .shading: 2]
            do {
                // the kernels first: they decide which geometry the scene is packed for, and on a GPU other than Apple's the
                // first compile takes minutes, so the box counts the seconds (never a silent spinner)
                stage(.compiling, 0)
                var beat: DispatchSourceTimer?
                if url != nil, !Kernels.isCompiled {
                    let t = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
                    t.schedule(deadline: .now() + 4, repeating: 2)
                    t.setEventHandler {
                        let secs = Int(Date().timeIntervalSince(t0))
                        DispatchQueue.main.async { MainActor.assumeIsolated { box.value.1.showProgress("Preparing the path tracer for this Mac… \(secs) s. Only once.", step: 0) } }
                    }
                    t.resume()
                    beat = t
                }
                let k = try Kernels.shared()
                beat?.cancel()
                var prep = try PreparedScene.prepare(url, overlay: overlay, backend: k.backend, beside: beside) { stage($0, steps[$0] ?? 0) }
                stage(.uploading, 4)
                let gs = try GPUScene(k, scene: &prep)
                let lr = LiveRenderer(k, scene: gs, prepared: prep)
                let pos = prep.shade.cameraPosition
                let cam = OrbitCamera(position: pos, target: prep.target, fovDegrees: prep.fovDegrees, groundY: prep.groundY, shift: prep.shift, roll: prep.roll)
                let secs = Date().timeIntervalSince(t0)
                let r = Unchecked(lr)
                let name = prep.importedName
                let names = prep.partNames
                let table = prep.shade.materialTable, mm = prep.shade.mmPerUnit, mmFrom = prep.shade.mmSource, mmExt = prep.shade.mmExt, texIds = prep.shade.textureIds
                let texLib = Unchecked(prep.shade.textures), hasUV = prep.partHasUV
                let labelState = Unchecked((LabelState(parts: prep.shade.labels, world: prep.shade.worldLabels), prep.shade.labelImages, prep.shade.labelPacked))
                let labelClips = Unchecked(prep.shade.labelVideos)
                let envState = prep.shade.environment
                let rig = prep.shade.lights, before = rig.isEmpty ? nil : prep.envBeforeRig, audio = AudioBake(json: prep.audioBake)
                let bg = prep.bgColor, floorWhite = prep.floorCanWhite, shot = prep.photo
                let queue = Unchecked(QueueSeed(prep))
                let skeleton = prep.skeleton
                let fili = prep.fili
                let specksMade = prep.specks
                let importNote = prep.importNote
                let envPacked = Unchecked(EnvPack.Packed(width: prep.shade.envWidth, height: prep.shade.envHeight, texels: prep.shade.envTex,
                                                         aux: EnvPack.Aux(cw: prep.shade.envCDFWidth, ch: prep.shade.envCDFHeight, floats: prep.shade.envAux)))
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        let (doc, vp) = box.value
                        doc.loading = false
                        // closed while it loaded: nothing to show, and no crash backup to start for it
                        guard !doc.closed else { return }
                        if doc.reloadAfterLoad { doc.reloadAfterLoad = false; doc.load(); return }
                        doc.home = cam
                        doc.settled = cam
                        if let name { doc.importedName = name }
                        doc.partNames = names
                        doc.partOrder = Array(0 ..< max(0, names.count - 1))
                        doc.textures = texLib.value; doc.partHasUV = hasUV
                        (doc.labels, doc.labelImages, doc.labelPacked) = labelState.value
                        doc.labelVideos = labelClips.value; doc.labelVideos.base = doc.fileURL?.deletingLastPathComponent(); doc.labelTime = 0
                        doc.labelSel = nil; doc.labelPick = false; doc.labelSlideStart = nil
                        doc.adoptMaterials(table, mmPerUnit: mm, textureIds: texIds, rowCapacity: gs.materialRowCapacity)
                        doc.adoptParticles(table, partCount: gs.partCount)
                        doc.speckMotion = specksMade; doc.speckLoopU = 0
                        doc.speckFirstSphere = gs.sphereCount - specksMade.reduce(0) { $0 + $1.specks.count }
                        doc.mmSource = mmFrom; doc.mmExt = mmExt
                        if let h = doc.hdriEditor { doc.hdriEditor = nil; h.discard() }
                        doc.volumeBakes = [:]; doc.volumeBakeRefused = []; doc.volumeBaking = nil
                        doc.sceneGeneration += 1
                        doc.env = envState
                        doc.settledEnv = envState
                        doc.pendingEnvUndo = nil
                        doc.uploadedEnv = (envState.imageKey, envPacked.value.aux.cw, envPacked.value.aux.ch)
                        doc.requestedEnv = nil
                        doc.envDragStart = nil
                        EnvLibrary.shared.remember(envState, envPacked.value)
                        doc.envDrawer?.show(envState)
                        doc.lights = rig; doc.envBeforeRig = before; doc.rigDragStart = nil
                        doc.audioBake = audio; doc.envDrawer?.rig.showAudio(audio)
                        vp.showProgress(nil)
                        vp.orbitHeld = 0
                        vp.camera = cam
                        vp.renderer = r.value
                        r.value.scene.onMoved = { [weak doc] in
                            if Thread.isMainThread { MainActor.assumeIsolated { doc?.labelsFollow(); doc?.refreshPrintAnchors(); doc?.refreshEmitters() } }
                            else { DispatchQueue.main.async { MainActor.assumeIsolated { doc?.labelsFollow(); doc?.refreshPrintAnchors(); doc?.refreshEmitters() } } }
                        }
                        doc.envDrawer?.rig.show(rig, active: r.value.activeLights)
                        doc.floorHiddenByScene = gs.groundPart >= 0 && gs.groundPart < gs.partCount && gs.partWord(gs.groundPart) & 0x8000_0000 != 0
                        doc.applyTransparency()
                        doc.floorCanWhite = floorWhite
                        doc.bgEditStart = nil; doc.bgCommitTimer?.invalidate()
                        doc.applyBackground(bg)
                        doc.photo = shot; doc.photoDragStart = nil
                        doc.adoptQueue(queue.value)
                        // the uids are this scene's own only now: the lights find their parts by them
                        r.value.partUids = doc.partUids
                        vp.materialChanged()
                        doc.exAdopt(queue.value.explodre, answers: queue.value.exAnswers)
                        doc.skeleton = skeleton
                        doc.adoptFili(fili)
                        if let e = url?.pathExtension.lowercased(), SceneSource.movieExtensions.contains(e) {
                            let n = doc.filmKeys.count
                            doc.openFilm(note: "Reproduced this movie’s keyed scene — \(n) key\(n == 1 ? "" : "s") ready.")
                        }
                        doc.applyPhoto(from: nil)
                        vp.showHint(queue.value.importTriangles == 0)
                        if let importNote, !Self.mutated("openNoteDropped") { vp.flash(importNote, seconds: 6) }
                        else if k.backend == .bvh, !Self.mutated("openNoteDropped") {
                            vp.flash("This GPU has no hardware ray tracing, so Rendre traces with a slower kernel. Help › On Intel Macs.", seconds: 7)
                        }
                        doc.sceneLoaded()
                        doc.reopenEditorAfterRebuild()
                        NSLog("Rendre: %@ ready in %.2f s, %d triangles, GPU scene %.1f MB", url?.lastPathComponent ?? "empty stage",
                              secs, gs.triangleCount, Double(gs.residentBytes) / 1e6)
                    }
                }
            } catch {
                let msg = "\(error)"
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        let (doc, vp) = box.value
                        doc.loading = false
                        guard !doc.closed else { return }
                        if doc.reloadAfterLoad { doc.reloadAfterLoad = false; doc.load(); return }
                        if doc.restoredEdited {
                            // recovered work that can't be shown: its store stays on disk for the next launch
                            doc.autosave?.timer?.invalidate(); doc.autosave = nil; doc.restoredEdited = false
                        }
                        vp.showProgress(nil)
                        vp.showHint(true)
                        // a script's run shows no alert: the open step fails with the message and the run goes on
                        if TestScript.path != nil || MovieCommand.running { doc.loadFailure = msg; return }
                        let a = NSAlert()
                        a.messageText = "Rendre could not open \(url?.lastPathComponent ?? "the scene")."
                        a.informativeText = msg
                        if let w = doc.windowControllers.first?.window { a.beginSheetModal(for: w) } else { a.runModal() }
                    }
                }
            }
        }
    }

    /// The web's canvas drop: the first file lands on this stage.
    private func open(_ urls: [URL]) {
        if let u = urls.first { openInPlace(u) }
    }

    override func revert(toContentsOf url: URL, ofType typeName: String) throws {
        try super.revert(toContentsOf: url, ofType: typeName)
        assignments = [:]
        editorPart = -1
        undoManager?.removeAllActions()
        load()
    }

    // MARK: saving

    /// The look composed on the main thread when Save began (a few KB) and the source it lays over; AppKit then writes
    /// on its own thread (canAsynchronouslyWrite), where the geometry is read and the file serialized.
    nonisolated(unsafe) var pendingSave: (look: Data, source: URL?)?
    /// The folder of the file being saved: a video label's clip beside it is written by its relative path.
    var saveFolder: URL?
    /// The stage's picture for Finder and Quick Look while a Save composes (scene key `thumb`, a PNG data URL).
    var saveThumb: String?

    /// The viewport's picture now, at most 1024 on its long side, as a PNG data URL.
    func stageThumbnail() -> String? {
        guard let vp = viewport, let shot = vp.blitSnapshot(), let prov = CGDataProvider(data: Data(shot.bytes) as CFData),
              let img = CGImage(width: shot.width, height: shot.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: shot.width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                                provider: prov, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        let k = min(1, 1024 / Double(max(img.width, img.height)))
        let W = max(1, Int(Double(img.width) * k)), H = max(1, Int(Double(img.height) * k))
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: W, height: H))
        guard let small = ctx.makeImage() else { return nil }
        let out = NSMutableData()
        guard let d = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(d, small, nil)
        guard CGImageDestinationFinalize(d) else { return nil }
        return "data:image/png;base64," + (out as Data).base64EncodedString()
    }
    /// Pictures being read for applyImage, off the main thread.
    var imageLoads = 0
    /// Imports being read and merged off the main thread.
    var imports = 0
    /// HDRI Edit, while open.
    var hdriEditor: HDRIEditor?
    /// A contact sheet is rendering; the last one written (file, cells, conditions).
    var contactRunning = false
    /// A mood's exposure fit is rendering its small stills (Moods.applyMood); the undo step lands when it is done.
    var moodFitting = false
    /// How many times a dome failing to load put the window back on the last settled studio (a mood's fit tells that from an edit).
    var envRollbacks = 0
    /// The exposure the fit last put on the stage: a different one at the end is the person's own.
    var moodFitExposure: Double?
    /// The look before the first mood worn (Moods.moodUndo): what the ↺ beside Roll puts back. Later moods leave it; going back clears it.
    var preMood: MoodState?
    /// The responder after the window controller that turns ↓ / ↑ into the next mood (Moods.installMoodKeys); held here,
    /// since a next responder is not retained.
    var moodKeys: MoodKeys?
    var lastContactSheet: (url: URL, cells: Int, of: Int)?

    override func canAsynchronouslyWrite(to url: URL, ofType typeName: String, for op: NSDocument.SaveOperationType) -> Bool {
        typeName == DocumentTypes.rendre && !Self.mutated("saveOnMain")
    }

    /// The scene with its meshes, for the document's own re-reads; the file on disk is `write(to:ofType:)`'s.
    nonisolated override func data(ofType typeName: String) throws -> Data { try sceneData(forDisk: false) }

    /// The .rendre on disk: each exact body once, an exact part whose mesh is its cut as its surfaces alone; gzipped from
    /// RendreGzip.threshold.
    nonisolated override func write(to url: URL, ofType typeName: String) throws {
        let d = try sceneData(forDisk: typeName == DocumentTypes.rendre)
        try (typeName == DocumentTypes.rendre && d.count >= RendreGzip.threshold && !Self.mutated("plainOnDisk") ? RendreGzip.compress(d) : d).write(to: url)
    }

    nonisolated func sceneData(forDisk: Bool) throws -> Data {
        if !Thread.isMainThread {
            guard let p = pendingSave else { throw Self.notReady }
            unblockUserInteraction()
            return try Self.saved(look: p.look, over: p.source, forDisk: forDisk)
        }
        return try MainActor.assumeIsolated {
            let doc: RendreDocument
            if let u = sourceURL { doc = try SceneSource.document(from: u) } else {
                var root = JSONObject(); root["parts"] = .array([]); doc = try RendreDocument(root: root)
            }
            try compose(into: doc)
            pinFloor(doc)
            if !Self.mutated("placeNotBaked") { Placement.bake(doc) }
            return Self.encoded(doc, forDisk: forDisk)
        }
    }

    nonisolated static func encoded(_ doc: RendreDocument, forDisk: Bool) -> Data {
        guard forDisk else { return doc.data() }
        return doc.fileData(surfacesOnly: { mutated("persistMeshForExact") ? false : ExactRecord.keepsCut($0) },
                            bodiesOnce: !mutated("exactBodiesPerPart"))
    }

    /// The look (composed over the source's skeleton, as the autosave composes it) laid over the source's geometry.
    nonisolated static func saved(look: Data, over source: URL?, forDisk: Bool = false) throws -> Data {
        let l = try RendreDocument.load(data: look)
        guard let source else { return encoded(l, forDisk: forDisk) }
        let out = try SceneSource.overlay(l, on: try SceneSource.document(from: source))
        if !Document.mutated("placeNotBaked") { Placement.bake(out) }
        return encoded(out, forDisk: forDisk)
    }

    /// The look as Save writes it: the live state composed over the source's skeleton, the list's order as _srcOrder.
    /// `floor`: with the floor's height, for what is written to disk. A part added in the window still settles it anew.
    func composedLook(floor: Bool = false) throws -> Data {
        guard let sk = skeleton else { throw CocoaError(.fileWriteUnknown) }
        let base = try RendreDocument.load(data: sk)
        try compose(into: base)
        if floor { pinFloor(base) }
        if let o = composedOrder { base.scene["_srcOrder"] = .array(o.map { .num(Double($0)) }) }
        return base.data()
    }

    /// A moving part is saved as it stands, and the floor is found from the lowest point on opening: without its height
    /// in the file (as the web writes it) the floor would follow the pose the scene was saved in.
    func pinFloor(_ doc: RendreDocument) {
        guard !rigs.isEmpty, doc.scene["filigrana"] == nil, doc.look?["groundY"] == nil, let y = viewport?.camera?.groundY,
              !Self.mutated("floorFollowsPose") else { return }
        var l = doc.look ?? JSONObject()
        l["groundY"] = .num(y)
        doc.look = l
    }

    /// The live state written over a source document: camera, name, materials, pictures, labels, visibility, studio,
    /// background, rig, queue, film, Explodre. Save writes it over the source with its geometry; the autosave over the
    /// source's skeleton (no geometry).
    func compose(into doc: RendreDocument) throws {
        if let c = viewport?.camera {
            var cam = doc.camera ?? RendreCamera()
            cam.position = c.position; cam.target = c.target; cam.fovDegrees = c.fovDegrees
            cam.shift = Self.mutated("shiftNotSaved") ? .zero : c.shift
            cam.raw["roll"] = c.roll == 0 ? nil : .num(c.roll)
            doc.camera = cam
        }
        if let n = importedName { doc.importedName = n }
        try writeMaterials(into: doc)
        if !textures.isEmpty { doc.scene["textures"] = .array(textures.map(\.json)) }
        if !Self.mutated("labelKeepsIndex") { writeLabels(into: doc) }
        writeVisibility(into: doc)
        writeNames(into: doc)
        writeEnvironment(into: doc)
        writeBackground(into: doc)
        doc.lights = LightRig.json(Self.mutated("aimNotSaved") ? lights.map { var l = $0; l.aim(at: nil); return l } : lights)
        doc.scene[RigState.beforeKey] = lights.isEmpty ? nil : envBeforeRig.map { .num($0) }
        doc.scene["audioBake"] = audioBake?.json
        // the scale in force (a scene that never had one, at the stage's own 16, stays without)
        if mmSource != "stage units" || mmPerUnit != ImportScale.stageMMPerUnit {
            var mm = JSONObject(); mm["perUnit"] = .num(mmPerUnit); mm["source"] = .string(mmSource)
            if let e = mmExt { mm["ext"] = .string(e) }
            doc.scene["mm"] = .object(mm)
        }
        if let t = saveThumb { doc.scene["thumb"] = .string(t) }
        writeQueue(into: doc)
        doc.scene["explodr"] = nil
        doc.scene["explodre"] = exRecord().map { .object($0) }
        writeExplodreAnswers(into: doc)
        writeGroups(into: doc)
        writePlacements(into: doc)
        writeRigs(into: doc)
        writeLook(into: doc)
        writePhoto(into: doc)
        writePaint(into: doc)
        composedOrder = orderParts(doc)
        if Self.mutated("labelKeepsIndex") { writeLabels(into: doc) }   // red: written after the reorder, by the old index
    }

    override func prepareSavePanel(_ savePanel: NSSavePanel) -> Bool {
        if let t = UTType(filenameExtension: "rendre") { savePanel.allowedContentTypes = [t] }
        savePanel.nameFieldStringValue = proposedName("rendre")
        if let u = fileURL, KeepFile.inTrash(u) { savePanel.directoryURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first }
        return true
    }

    /// The web's scheme: {imported-name-}{adjective_noun}-{YYYYMMDD}.{ext}, a fresh word each call.
    func proposedName(_ ext: String) -> String {
        let bank = (try? SharedData.wordBank(in: AppPaths.shared)) ?? WordBank(adjectives: ["drifting"], nouns: ["nebula"])
        return FileNaming.name(importedName: importedName, ext: ext, bank: bank)
    }

    /// File › Duplicate is AppKit's (an untitled copy of the document as it stands); red duplicateBare copies the source
    /// file instead, as a duplicate that skipped the edits would.
    override func duplicate(_ sender: Any?) {
        if Self.mutated("duplicateBare"), let u = sourceURL, let d = try? Document(contentsOf: u, ofType: fileType ?? DocumentTypes.rendre) {
            d.fileURL = nil
            NSDocumentController.shared.addDocument(d); d.makeWindowControllers(); d.showWindows()
            return
        }
        super.duplicate(sender)
    }

    /// A mesh file is never overwritten: Save on an imported model asks where to put the .rendre.
    override func save(_ sender: Any?) {
        if fileType != DocumentTypes.rendre { saveAs(sender) } else { super.save(sender) }
    }

    /// File › Save as New Version: the scene goes to the next free name beside its file (Hero, Hero_v02, Hero_v03) and the window
    /// carries on there; the file it came from stays as it was last saved. A scene with no .rendre yet, or one in the Trash, asks where
    /// to save. The name is claimed as an empty file before anything is written, so no other window or program can hold it.
    @objc func saveAsNewVersion(_ sender: Any?) {
        guard let from = fileURL, fileType == DocumentTypes.rendre,
              FileManager.default.fileExists(atPath: from.deletingLastPathComponent().path), !KeepFile.inTrash(from) else { saveAs(sender); return }
        guard !savingVersion else { return }
        guard let to = try? Self.claimVersion(of: from) else {
            viewport?.flash("Can’t save a new version in this folder. Use Save As.", seconds: 6); return
        }
        savingVersion = true
        save(to: to, ofType: DocumentTypes.rendre, for: .saveAsOperation) { [weak self] e in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.savingVersion = false
                if let e { KeepFile.unlinkIfEmpty(to); self.presentError(e) } else { self.viewport?.flash("Saved \(to.lastPathComponent)", seconds: 3) }
            }
        }
    }

    /// The name after `u`'s, claimed: its own number is replaced and is one past the highest beside it, two digits at least. The file
    /// without a number is the first. Throws where the folder can't be read or written.
    nonisolated static func claimVersion(of u: URL) throws -> URL {
        let dir = u.deletingLastPathComponent(), ext = u.pathExtension
        func split(_ stem: String) -> (name: String, n: Int, digits: Int) {
            guard let r = stem.range(of: #"_v[0-9]{1,6}$"#, options: [.regularExpression, .caseInsensitive]), r.lowerBound > stem.startIndex else { return (stem, 1, 2) }
            let d = stem[r].dropFirst(2)
            return (String(stem[..<r.lowerBound]), Int(d) ?? 1, max(2, d.count))
        }
        let own = split(u.deletingPathExtension().lastPathComponent)
        var top = own.n
        if !mutated("versionOverwrites") {
            let names = mutated("versionNoClaim") ? (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] : try FileManager.default.contentsOfDirectory(atPath: dir.path)
            for f in names {
                let s = split((f as NSString).deletingPathExtension)
                if s.name.compare(own.name, options: .caseInsensitive) == .orderedSame { top = max(top, s.n) }
            }
        }
        while true {
            top += 1
            let to = dir.appendingPathComponent("\(own.name)_v\(String(format: "%0\(own.digits)d", top)).\(ext)")
            if mutated("versionOverwrites") || mutated("versionNoClaim") { return to }
            do { try KeepFile.claim(to); return to } catch let e as POSIXError where e.code == .EEXIST {}
        }
    }

    /// The file this window was opened from may be gone (moved to the Trash, a drive unplugged): AppKit's save reads the
    /// original's attributes and fails on a missing one. The geometry is Rendre's own copy (SourceStore), so the window
    /// saves as a new file instead.
    /// A scene still opening (or one that failed to) has no skeleton, or the one of the scene it replaces: nothing to save.
    nonisolated static let notReady = CocoaError(.fileWriteUnknown, userInfo: [
        NSLocalizedDescriptionKey: "This scene isn’t on the stage yet.",
        NSLocalizedRecoverySuggestionErrorKey: "Save once it shows on the stage."])

    var canSave: Bool { Self.mutated("saveWhileLoading") || (!loading && skeleton != nil && viewport?.renderer != nil) }

    /// A preview holds the stage on one frame of the animation (a spun camera, keyed materials, lights, exposure): the scene is what
    /// the session began with plus the person's edits. So the preview stops, the save writes the scene, and the preview comes back
    /// to the same moment (playing, if it was).
    private func saveFromHeldPreview(to url: URL, ofType typeName: String, for op: NSDocument.SaveOperationType, completionHandler: @escaping (Error?) -> Void) {
        let p = animP, playing = animPlaying, paused = animPaused
        animStop()
        Task { @MainActor [weak self] in
            await self?.animEnding?.value
            guard let self else { completionHandler(CocoaError(.userCancelled)); return }
            self.save(to: url, ofType: typeName, for: op) { [weak self] e in
                completionHandler(e)
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 50_000_000)   // a Save from a closing window closes it first
                    guard let self, self.animRun == nil, self.windowControllers.first?.window?.isVisible == true else { return }
                    self.animP = p
                    if playing { self.animTogglePlay() } else { self.animPaused = paused; self.animScrub(p) }
                }
            }
        }
    }

    override func save(to url: URL, ofType typeName: String, for op: NSDocument.SaveOperationType, completionHandler: @escaping (Error?) -> Void) {
        guard canSave else { completionHandler(Self.notReady); return }
        if let run = animRun, run.isPreview, [.saveOperation, .saveAsOperation, .saveToOperation].contains(op), !Self.mutated("saveWritesHeldFrame") {
            saveFromHeldPreview(to: url, ofType: typeName, for: op, completionHandler: completionHandler); return
        }
        // a save a person asked for carries the working strip until the file is written; an autosave stays quiet
        let strip = [.saveOperation, .saveAsOperation, .saveToOperation].contains(op) ? viewport?.controls.workStrip : nil
        if let strip { Working.mark(strip, nil, name: "save"); CATransaction.flush() }
        saveThumb = Self.mutated("thumbOmitted") ? nil : stageThumbnail()
        defer { saveThumb = nil }
        saveFolder = url.deletingLastPathComponent()
        if op == .saveOperation { keepOpenedCopy() }
        pendingSave = canAsynchronouslyWrite(to: url, ofType: typeName, for: op) && skeleton != nil && sourceURL != nil
            ? (try? composedLook(floor: true)).map { ($0, sourceURL) } : nil
        let done = completionHandler
        // a linked scene's save is where its next send from Rhino goes when no window carries the link
        let link = [.saveOperation, .saveAsOperation].contains(op) && typeName == DocumentTypes.rendre ? linkId : nil
        let completionHandler: (Error?) -> Void = { [weak self] e in
            self?.pendingSave = nil
            if e == nil, [.saveOperation, .saveAsOperation].contains(op), typeName == DocumentTypes.rendre {
                MainActor.assumeIsolated { if op == .saveAsOperation { self?.dropOpenedCopy() }; self?.recordHistoryPoint(url) }
            }
            if e == nil, let d = self?.saveFolder { self?.labelVideos.base = d }
            self?.saveFolder = nil
            if let strip { MainActor.assumeIsolated { Working.unmark(strip, nil, name: "save") } }
            if e == nil, let link { MainActor.assumeIsolated { LinkRegistry.record(link, file: url) } }
            done(e)
        }
        if let f = fileURL, !FileManager.default.fileExists(atPath: f.path) {
            fileURL = nil
            super.save(to: url, ofType: typeName, for: op == .saveToOperation ? .saveToOperation : .saveAsOperation, completionHandler: completionHandler)
            return
        }
        super.save(to: url, ofType: typeName, for: op, completionHandler: completionHandler)
    }

    // MARK: materials

    /// What a part wears: the rtMats row it names (p.matIdx), its own edited copy (p.matOverride), the record of
    /// that row when it is a scene material edited in place, and the library row applied since the file was read.
    struct PartMaterial: Equatable {
        var libRow: Int
        var override: MatRecord?
        var sceneRecord: MatRecord?
        var assigned: Int?
    }

    private func adoptMaterials(_ t: MaterialTable, mmPerUnit mm: Double, textureIds ids: [String], rowCapacity: Int) {
        matRows = t.rows
        libRows = t.partLibraryRows
        freshGroundRow = t.freshGroundRow
        overrides = [:]; overrideRows = [:]
        for (pi, row) in t.partRows.enumerated() where row >= t.rows.count {
            overrides[pi] = t.record(row); overrideRows[pi] = row
        }
        loadedOverrides = overrides
        nextOverrideRow = t.rowCount
        sceneEdited = []
        mmPerUnit = mm; textureIds = ids
        assignments = [:]
        matDragStart = nil
        editorPart = -1
        refreshEditor()
    }

    func isScene(_ row: Int) -> Bool {
        guard row >= 0, row < matRows.count, let c = matRows[row].string("cat") else { return false }
        return c == "scene" || c == "scene-ground"
    }

    /// rtWhiteFloor on the live floor: whether a near-white background may paint it white, re-read whenever the
    /// Floor's material changes (a color the user sets shows at once), and the uniform rewritten when that flips.
    func refreshWhiteFloor() {
        guard let r = viewport?.renderer, !Self.mutated("whiteFloorFrozen") else { return }
        let g = r.scene.groundPart
        guard g >= 0, g < libRows.count else { return }
        let pm = partMaterial(g)
        let can = ShadingPack.floorCanWhite(override: pm.override != nil, record: effectiveRecord(g), floorRow: pm.libRow == freshGroundRow)
        if can != floorCanWhite { floorCanWhite = can; applyBackground(bgColor) }
    }

    func partMaterial(_ pi: Int) -> PartMaterial {
        let row = pi < libRows.count ? libRows[pi] : 0
        return PartMaterial(libRow: row, override: overrides[pi], sceneRecord: isScene(row) ? matRows[row] : nil, assigned: assignments[pi])
    }

    /// The record the part renders with: its override, else the row it names.
    func effectiveRecord(_ pi: Int) -> MatRecord? {
        if let o = overrides[pi] { return o }
        guard pi >= 0, pi < libRows.count, libRows[pi] < matRows.count else { return nil }
        return matRows[libRows[pi]]
    }

    /// rtEditableMat's snapshot of a library row: a full copy with a fresh base, emis (white when the row has
    /// none), only the patterns it carries, and no isLibrary or cat.
    static func overrideRecord(from m: MatRecord) -> MatRecord {
        var f = m.fields
        if !MatRecord.truthy(m["base"]) { f["base"] = .array([.number(0.5), .number(0.5), .number(0.5)]) }
        if !MatRecord.truthy(m["emis"]) { f["emis"] = .array([.number(1), .number(1), .number(1)]) }
        for k in ["marble", "woven", "grain", "grid", "mottle", "print", "medium"] where !MatRecord.truthy(m[k]) { f[k] = nil }
        f["isLibrary"] = nil; f["cat"] = nil
        return MatRecord(fields: f)
    }

    /// The record the editor edits: the override, a scene row in place, or the snapshot the first edit makes.
    func editableRecord(_ pi: Int) -> MatRecord? {
        if let o = overrides[pi] { return o }
        guard let m = effectiveRecord(pi) else { return nil }
        return isScene(libRows[pi]) ? m : Self.overrideRecord(from: m)
    }

    /// A swatch click applies to the selected part; with none selected the web asks for one.
    func swatchClicked(_ mi: Int) {
        guard let vp = viewport, vp.renderer != nil else { return }
        if applyToSelection(mi, at: nil) {}   // the selected part, or the selected parts (two or more ask)
        else if vp.selectedPart >= 0 { apply(mi, to: vp.selectedPart) }   // the Floor
        else { vp.flash("Click a part first, then click a material.", seconds: 4) }
    }

    /// A swatch double-click: applied to the selected part, whose editor then opens.
    func swatchDoubleClicked(_ mi: Int) {
        guard let vp = viewport, vp.renderer != nil, vp.selectedPart >= 0 else { return }
        if selection().count >= 2 { return }   // two or more: the click already asked Separate / Linked
        let pi = vp.selectedPart
        apply(mi, to: pi)
        openEditor(pi)
    }

    /// rtAssign: the part wears library material `mi` (an edited copy or link it had is dropped). One undo step.
    func apply(_ mi: Int, to pi: Int) {
        guard let vp = viewport, let r = vp.renderer, pi >= 0, pi < r.scene.partCount,
              let lib = Swatches.shared.catalog?.library, mi >= 0, mi < lib.materials.count else { return }
        if pi == editorPart { editor?.flushPending() }
        let old = partMaterial(pi)
        undoManager?.beginUndoGrouping()
        commitPart(pi, PartMaterial(libRow: mi, override: nil, sceneRecord: nil, assigned: mi), from: old, actionName: "Apply Material")
        leaveLink(pi)   // a mate left alone in the link shares nothing (rtAssign)
        undoManager?.endUndoGrouping()
        vp.flash("\(lib.materials[mi].name) → \(pi < partNames.count ? partNames[pi] : "part")")
    }

    /// Registers one undo step back to `old` and applies `s`; a step that changes nothing is not registered.
    func commitPart(_ pi: Int, _ s: PartMaterial, from old: PartMaterial, actionName: String) {
        if s != old {
            flushPendingEnvUndo()
            undoManager?.registerUndo(withTarget: self) { doc in
                MainActor.assumeIsolated { doc.commitPart(pi, old, from: s, actionName: actionName) }
            }
            undoManager?.setActionName(actionName)
        }
        applyPart(pi, s)
        particlesCommitted()
    }

    /// Writes a part's material to the GPU: the record re-packed into its own row (rtUploadMats for that row
    /// only), the partMats word pointed at it, and accumulation restarted.
    func applyPart(_ pi: Int, _ s: PartMaterial) {
        guard let vp = viewport, let r = vp.renderer, pi >= 0, pi < r.scene.partCount else { return }
        if let a = s.assigned { assignments[pi] = a } else { assignments[pi] = nil }
        libRows[pi] = s.libRow
        if let sr = s.sceneRecord, s.libRow < matRows.count {
            if sr != matRows[s.libRow] { sceneEdited.insert(s.libRow) }
            matRows[s.libRow] = sr
            r.scene.writeMaterialRow(s.libRow, pack(sr))
        }
        overrides[pi] = s.override
        var row = s.libRow
        if let o = s.override {
            if overrideRows[pi] == nil, nextOverrideRow < r.scene.materialRowCapacity {
                overrideRows[pi] = nextOverrideRow; nextOverrideRow += 1
            }
            if let orow = overrideRows[pi] { row = orow; r.scene.writeMaterialRow(orow, pack(o, part: pi)) }
        }
        r.scene.setPartWord(pi, UInt32(row) | (r.scene.partWord(pi) & 0x8000_0000))
        refreshPrintAnchors()
        if pi == r.scene.groundPart { refreshWhiteFloor() }
        refreshVolume()
        refreshEmitters()
        vp.materialChanged()
        if pi == r.scene.groundPart { showFloorRows() }
        refreshActiveSwatch()
        if pi == editorPart { refreshEditor() }
        refreshParts()
    }

    /// The scale in force (SCENE › Model size, its undo).
    func setMMPerUnit(_ per: Double, source: String) { mmPerUnit = per; mmSource = source }

    /// Every material row re-packed and written (the scale changed): the loaded rows, then each override's own row.
    func repackAllMaterials() {
        guard let vp = viewport, let r = vp.renderer else { return }
        for (i, m) in matRows.enumerated() where i < r.scene.materialRowCapacity { r.scene.writeMaterialRow(i, pack(m)) }
        for (pi, o) in overrides { if let row = overrideRows[pi] { r.scene.writeMaterialRow(row, pack(o, part: pi)) } }
        refreshPrintAnchors()
        refreshEmitters()
        vp.materialChanged()
        refreshActiveSwatch()
        if editorPart >= 0 { refreshEditor() }
    }

    /// rtUploadMats' anchored rows, live: every part wearing a print anchored to it (PrintAnchor) renders through its own
    /// row with its current foot packed in; a part that stops wearing one goes back to its usual row. Run after a material
    /// change, a rescale and a move. Returns whether a word or row changed (the caller restarts accumulation).
    @discardableResult
    func refreshPrintAnchors() -> Bool {
        guard let vp = viewport, let r = vp.renderer else { return false }
        let g = r.scene.groundPart
        var changed = false
        for pi in 0 ..< min(r.scene.partCount, libRows.count) where pi != g {
            let usual = UInt32(overrides[pi] != nil ? (overrideRows[pi] ?? libRows[pi]) : libRows[pi])
            var want = usual
            if let rec = effectiveRecord(pi), PrintAnchor.anchored(rec), let foot = PrintAnchor.foot(r.scene.soup(part: pi)) {
                let row = r.scene.printAnchorRow(pi), f = pack(PrintAnchor.record(rec, foot: foot))
                if r.scene.materialRow(row) != f { r.scene.writeMaterialRow(row, f); changed = true }
                want = UInt32(row)
            }
            let w = r.scene.partWord(pi), inBlock = Int(w & 0x7fff_ffff) >= r.scene.printAnchorRow(0)
            guard want != usual || inBlock else { continue }   // a part with no anchored print keeps whatever word it has
            if w & 0x7fff_ffff != want { r.scene.setPartWord(pi, want | (w & 0x8000_0000)); changed = true }
        }
        if changed { vp.materialChanged() }
        return changed
    }

    func pack(_ m: MatRecord, part pi: Int? = nil) -> [Float] {
        var f = [Float](repeating: 0, count: MaterialPack.stride)
        let ids = textureIds, lib = textures
        MaterialPack.pack(&f, 0, m, mmPerUnit: mmPerUnit, texLayer: { ids.firstIndex(of: $0) }, texAspect: { id in lib.first { $0.id == id }?.aspect })
        if Self.mutated("reliefIgnored") { f[48] = 0 }
        if Self.mutated("mapsIgnored") { f[51] = (f[51] >= 524288 ? 524288 : 0) + f[51].truncatingRemainder(dividingBy: 4) }
        if Self.mutated("boxAspectIgnored"), f[51] >= 524288 { f[50] = (f[50] / 2048).rounded(.down) / 100; f[51] -= 524288 }
        return f
    }

    /// Where the part's material came from, while nothing set by hand replaced it.
    func materialFrom(_ pi: Int) -> String? {
        guard pi >= 0, pi < partFrom.count, assignments[pi] == nil, overrides[pi] == loadedOverrides[pi] else { return nil }
        return partFrom[pi]
    }

    /// The library row a part names, or nil for a row the library does not hold (the drawer outlines it).
    func libraryMaterial(ofPart pi: Int) -> Int? {
        guard pi >= 0, pi < libRows.count, let n = Swatches.shared.catalog?.library.materials.count else { return nil }
        return libRows[pi] < n ? libRows[pi] : nil
    }

    func refreshActiveSwatch() {
        drawer?.activeMaterial = viewport.flatMap { $0.selectedPart >= 0 ? libraryMaterial(ofPart: $0.selectedPart) : nil }
    }

    // MARK: the editor

    /// pbrOpen: the editor shows the part's material and the part is selected.
    func openEditor(_ pi: Int) {
        guard let vp = viewport, let r = vp.renderer, pi >= 0, pi < r.scene.partCount else { return }
        if pi != editorPart, !Self.mutated("colorCommitFollows") { editor?.flushPending() }
        matDragStart = nil
        editorPart = pi
        if vp.selectedPart != pi { vp.selectedPart = pi; refreshActiveSwatch(); vp.parts.setSelected(pi) }
        showTab(2)
        refreshEditor()
    }

    /// The editor tab: the selected part, else the first part (the web's pbrTab click).
    private func tabClicked(_ i: Int) {
        if !sidebarCollapsed && tabs?.selected == i && !Document.mutated("openTabStays") { setSidebarCollapsed(true); return }
        if i == 2, let vp = viewport, vp.renderer != nil { openEditor(vp.selectedPart >= 0 ? vp.selectedPart : 0); return }
        showTab(i)
    }

    /// The selection changed: the editor follows it while it shows, and closes when nothing is selected.
    func selectionChanged(_ pi: Int) {
        if pi >= 0, lightPick != nil { lightPick = nil; refreshParts(); gumball?.sync() }
        refreshActiveSwatch()
        exSync()
        viewport?.parts.setSelected(pi)
        guard tabs?.selected == 2 else { return }
        if pi >= 0 { if pi != editorPart { openEditor(pi) } } else { showTab(1) }
    }

    func refreshEditor() {
        guard let ed = editor else { return }
        showLabelRow()
        guard editorPart >= 0, let m = editableRecord(editorPart) else {
            previewPending = false
            ed.show(part: -1, name: "", material: "", record: MatRecord(fields: [:]), canReset: false)
            ed.setPreview(nil)
            return
        }
        let pi = editorPart
        let name = pi < partNames.count ? partNames[pi] : "part"
        let matName = libRows[pi] < matRows.count ? (matRows[libRows[pi]].string("name") ?? "") : ""
        ed.show(part: pi, name: name, material: overrides[pi]?.string("name") ?? matName, record: m, canReset: overrides[pi] != nil,
                kindBase: libRows[pi] < matRows.count ? matRows[libRows[pi]] : nil)
        if overrides[pi] == nil, let li = libraryMaterial(ofPart: pi), !isScene(libRows[pi]) {
            previewPending = false
            ed.setPreview(Swatches.shared.image(li))
        } else {
            previewPending = true
            let ids = ["id", "rough", "normal"].compactMap { m.sub("tex")?.string($0) }
            Swatches.shared.preview(m, mmPerUnit: mmPerUnit, pictures: textures.filter { ids.contains($0.id) }, owner: ObjectIdentifier(self))
        }
    }

    /// A control in the editor changed the record: live while held, one undo step when released or typed. The
    /// first edit to a library row makes the part's override; a scene row is edited in place.
    func editorEdited(_ m: MatRecord, final: Bool) {
        let pi = editorPart
        guard pi >= 0, viewport?.renderer != nil else { return }
        let old = partMaterial(pi)
        var s = old
        var m = m
        if old.override == nil && isScene(old.libRow) {
            if libRows[pi] < matRows.count, matRows[libRows[pi]].string("cat") == "scene-ground" {
                // rtCommitMatEdit: a floor color the user set outranks the white-background floor
                let fb = [0.215, 0.215, 0.222], b = m.vec("base") ?? []
                m.fields["chosen"] = .bool((0 ..< 3).contains { abs(MatRecord.at(b, $0) - fb[$0]) > 0.004 })
            }
            s.sceneRecord = m
        } else { s.override = m }
        if !final {
            if matDragStart == nil { matDragStart = old }
            applyPart(pi, s)
            viewport?.noteDrag()
            return
        }
        let from = matDragStart ?? old
        matDragStart = nil
        undoManager?.beginUndoGrouping()
        commitPart(pi, s, from: from, actionName: "Edit Material")
        syncLinked(pi)
        undoManager?.endUndoGrouping()
    }

    /// rtResetMatOverride: the override is dropped and the part shows its library swatch again. One undo step.
    func resetEditedPart() {
        editor?.flushPending()   // a color still settling is its own step, and must not land after this one and undo it
        let pi = editorPart
        guard pi >= 0, overrides[pi] != nil else { return }
        var s = partMaterial(pi)
        s.override = nil
        commitPart(pi, s, from: partMaterial(pi), actionName: "Reset to Swatch")
        viewport?.flash("Reset to swatch.", seconds: 1.8)
    }

    /// rendreSerializeFile's parts: an applied part's mat is the library record (no matOverride or matLink left);
    /// an override is written as the part's matOverride beside its mat; a scene row edited in place is the mat.
    /// Parts nothing touched keep what the file had. The Floor is index imports.count; a file with no ground
    /// record gains one when the Floor has something to write.
    private func writeMaterials(into doc: RendreDocument) throws {
        guard let lib = Swatches.shared.catalog?.library, !libRows.isEmpty else { return }
        let imports = doc.parts.indices.filter { doc.parts[$0].src == "import" }
        func update(_ p: inout RendrePart, _ pi: Int) -> Bool {
            var changed = false
            // a material set by hand drops the mark of where the import's came from (an Update then keeps it)
            if p.raw[MaterialSource.key] != nil && materialFrom(pi) == nil { p.raw[MaterialSource.key] = nil; changed = true }
            if let mi = assignments[pi] { p.material = lib.materials[mi].savedRecord; p.matLink = nil; changed = true }
            if overrides[pi] != loadedOverrides[pi] {
                p.matOverride = overrides[pi].map { jsonObject($0.fields) }
                // the web always writes the swatch the part names beside its override (Reset returns to it)
                if p.material == nil, pi < libRows.count {
                    let row = libRows[pi]
                    p.material = row < lib.materials.count ? lib.materials[row].savedRecord : row < matRows.count ? jsonObject(matRows[row].fields) : nil
                }
                changed = true
            }
            if pi < libRows.count, sceneEdited.contains(libRows[pi]), libRows[pi] < matRows.count {
                p.material = jsonObject(matRows[libRows[pi]].fields); changed = true
            }
            return changed
        }
        for pi in 0 ..< libRows.count {
            if pi < imports.count {
                var p = doc.parts[imports[pi]]
                if update(&p, pi) { doc.parts[imports[pi]] = p }
            } else if pi == imports.count {
                if let g = doc.parts.firstIndex(where: { $0.isGround }) {
                    var p = doc.parts[g]
                    if update(&p, pi) { doc.parts[g] = p }
                } else {
                    var o = JSONObject()
                    o["name"] = .string("Floor"); o["visible"] = .bool(true); o["ground"] = .bool(true)
                    o["mat"] = .object(jsonObject(matRows[libRows[pi]].fields)); o["src"] = .string("ground")
                    var p = try RendrePart(raw: o)
                    if update(&p, pi) { doc.parts.append(p) }
                }
            }
        }
    }

    // MARK: environment

    static let tabKey = "sidebarTab"   // stored as index + 1, so an absent key reads as the default

    /// 0 environment, 1 materials, 2 editor, 3 batch.
    /// The stage's right edge: the open drawer, or the tabs while the sidebar is put away (the drawers keep their
    /// width, hidden under the stage).
    private var stageToDrawer: NSLayoutConstraint?, stageToTabs: NSLayoutConstraint?
    private(set) var sidebarCollapsed = false

    /// A click on the open tab puts the sidebar away; any tab brings it back on that drawer.
    func setSidebarCollapsed(_ c: Bool) {
        guard c != sidebarCollapsed, let a = stageToDrawer, let b = stageToTabs else { return }
        sidebarCollapsed = c
        if c { a.isActive = false; b.isActive = true } else { b.isActive = false; a.isActive = true }
        tabs?.collapsed = c
        for v in [envDrawer, drawer, editor, batchDrawer] as [NSView?] { v?.isHidden = true }
        viewport?.rigOverlay.needsDisplay = true
        if !c { showTab(tabs?.selected ?? 1) }
    }

    func showTab(_ i: Int) {
        if sidebarCollapsed { sidebarCollapsed = false; stageToTabs?.isActive = false; stageToDrawer?.isActive = true; tabs?.collapsed = false }
        tabs?.selected = i
        envDrawer?.isHidden = i != 0
        drawer?.isHidden = i != 1
        editor?.isHidden = i != 2
        batchDrawer?.isHidden = i != 3
        if i == 3 { batchDrawer?.refresh() }
        viewport?.rigOverlay.needsDisplay = true
        viewport?.refreshDecalOutline()
        if TestScript.path == nil && i < 2 { UserDefaults.standard.set(i + 1, forKey: Self.tabKey) }
    }

    /// A studio click (rtBuildEnvGrid): the dome changes and rotation and intensity take the entry's values;
    /// height and Behind the model stay. A committed HDRI Edit recipe belongs to the dome it was baked for.
    func studioClicked(_ slug: String) {
        guard viewport?.renderer != nil, let e = EnvLibrary.shared.entry(slug) else { return }
        var s = env
        if s.slug != slug { s.hdriRecipe = nil }
        s.slug = slug; s.rot = e.rot; s.intensity = e.intensity
        commitEnv(s, actionName: "Change Environment")
    }

    /// A control moved: live while a slider is held, one undo step when it is released or a value is typed.
    func envEdited(_ s: EnvironmentState, final: Bool) {
        guard viewport?.renderer != nil else { return }
        if !final {
            if envDragStart == nil { envDragStart = env }
            setEnv(s)
            return
        }
        let from = envDragStart ?? env
        envDragStart = nil
        if from == s { setEnv(s); return }
        registerEnvUndo(from, to: s, actionName: Self.actionName(from, s))
        setEnv(s)
    }

    static func actionName(_ a: EnvironmentState, _ b: EnvironmentState) -> String {
        if a.slug != b.slug || a.hdriRecipe != b.hdriRecipe { return "Change Environment" }
        if a.rot != b.rot { return "Rotate Environment" }
        if a.height != b.height { return "Environment Height" }
        if a.intensity != b.intensity { return "Environment Intensity" }
        return "Behind the Model"
    }

    func commitEnv(_ s: EnvironmentState, actionName: String) {
        guard s != env else { return }
        registerEnvUndo(env, to: s, actionName: actionName)
        setEnv(s)
    }

    /// A change to a dome not on the GPU waits for the load to register (pendingEnvUndo); while undoing or
    /// redoing the step registers at once, as NSUndoManager requires. A step waiting is registered before any
    /// later one, so the stack keeps their order.
    private func registerEnvUndo(_ old: EnvironmentState, to new: EnvironmentState, actionName: String) {
        guard let um = undoManager else { return }
        flushPendingEnvUndo()
        if new.imageKey != uploadedEnv?.key && !um.isUndoing && !um.isRedoing {
            pendingEnvUndo = (new.imageKey, old, actionName)
            return
        }
        um.registerUndo(withTarget: self) { doc in
            MainActor.assumeIsolated { doc.commitEnv(old, actionName: actionName) }
        }
        um.setActionName(actionName)
    }

    func flushPendingEnvUndo() {
        guard let p = pendingEnvUndo, let um = undoManager else { return }
        pendingEnvUndo = nil
        um.registerUndo(withTarget: self) { doc in
            MainActor.assumeIsolated { doc.commitEnv(p.old, actionName: p.actionName) }
        }
        um.setActionName(p.actionName)
    }

    // MARK: HDRI Edit

    /// View › Edit HDRI…, a studio's double-click: the editor on the dome the stage shows.
    @objc func editHDRI(_ sender: Any?) {
        guard let vp = viewport, vp.renderer != nil, let w = window else { return }
        if let h = hdriEditor { h.window?.makeKeyAndOrderFront(nil); return }
        // a job's looks change the dome under the editor: one at a time
        if jobRunning { vp.flash("HDRI Edit opens once the render is done.", seconds: 3); return }
        let s = env
        vp.showProgress("Opening the dome…", fraction: 0.5)
        let dir = AppPaths.environments, rec = EnvLibrary.shared.recipes
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let img = Result { try EnvPack.image(slug: s.slug, envDirectory: dir, recipes: rec) }
            let box = Unchecked(img)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.viewport?.showProgress(nil)
                    guard self.env.slug == s.slug, self.hdriEditor == nil else { return }
                    switch box.value {
                    case .failure(let e): self.viewport?.flash("Couldn’t open the dome: \(e)", seconds: 5)
                    case .success(let img):
                        let h = HDRIEditor(doc: self, slug: s.slug, original: img, committed: s.hdriRecipe)
                        self.hdriEditor = h
                        if let p = h.window {
                            // over the drawer column, which the edit stands in for (the web gives the dome the window's right half)
                            let side = MaterialDrawer.width + EdgeTabs.width
                            let c = w.contentLayoutRect, f = w.convertToScreen(c)
                            p.setFrame(NSRect(x: f.maxX - side, y: f.minY, width: side, height: f.height), display: false)
                            p.layoutIfNeeded()
                            p.setFrameOrigin(NSPoint(x: f.maxX - p.frame.width, y: f.minY))
                            w.addChildWindow(p, ordered: .above)
                        }
                        h.showWindow(nil)
                    }
                }
            }
        }
    }

    /// The editor's live dome on the GPU (not a state: the commit puts the recipe through setEnv).
    func envPreview(_ p: EnvPack.Packed) {
        guard let vp = viewport, let r = vp.renderer else { return }
        do {
            try r.scene.replaceEnvironment(p, device: r.k.ctx.device)
            uploadedEnv = ("hdri-preview", p.aux.cw, p.aux.ch)
            r.setEnvironment(env, cdfWidth: p.aux.cw, cdfHeight: p.aux.ch)
            vp.materialChanged()
        } catch { vp.flash("Couldn’t show the dome: \(error)", seconds: 4) }
    }

    /// The editor closed: its strobes become the dome's recipe, one undo step ("Edit HDRI"); the dome is packed at its
    /// own size. Nothing changed puts the dome it had back.
    func hdriEditorClosed(_ h: HDRIEditor, recipe: JSON?) {
        if hdriEditor === h { hdriEditor = nil }
        if let p = h.window { window?.removeChildWindow(p) }
        uploadedEnv = nil
        var s = env
        s.hdriRecipe = recipe
        if s == env { syncEnvironment(); return }
        commitEnv(s, actionName: "Edit HDRI")
    }

    func setEnv(_ s: EnvironmentState) {
        // HDRI Edit works on the dome it opened on: another studio closes it, its strobes left out
        if let h = hdriEditor, s.slug != env.slug, !Self.mutated("hdriFollowsStudio") {
            hdriEditor = nil; h.discard()
            viewport?.flash("HDRI Edit closed — the studio changed.", seconds: 3)
        }
        env = s
        envDrawer?.show(s)
        syncEnvironment()
        if environmentSettled { settledEnv = s }
    }

    /// A dome could not be loaded: the window returns to the last state shown on the dome the GPU holds, and
    /// the change that asked for it leaves no undo step.
    private func rollBackEnvironment(_ key: String) {
        envRollbacks += 1
        if pendingEnvUndo?.key == key { pendingEnvUndo = nil }
        envDragStart = nil
        setEnv(settledEnv)
    }

    /// True when the GPU holds the dome the state names.
    var environmentSettled: Bool { uploadedEnv?.key == env.imageKey && requestedEnv == nil }

    /// Uniform words apply at once against the dome on the GPU; a different dome is packed off the main
    /// thread (or taken from EnvLibrary's cache), uploaded, and the words rewritten for its tables.
    func syncEnvironment() {
        guard let vp = viewport, let r = vp.renderer else { return }
        let key = env.imageKey
        if let u = uploadedEnv { r.setEnvironment(env, cdfWidth: u.cw, cdfHeight: u.ch); vp.materialChanged() }
        guard uploadedEnv?.key != key, requestedEnv != key else { return }
        requestedEnv = key
        let name = EnvLibrary.shared.entry(env.slug)?.name ?? env.slug
        var waiting = true
        EnvLibrary.shared.packed(env) { [weak self] res in
            waiting = false
            guard let self, let vp = self.viewport, let r2 = vp.renderer, r2 === r else { return }
            vp.showProgress(nil)
            if self.requestedEnv == key { self.requestedEnv = nil }
            guard key == self.env.imageKey else { self.syncEnvironment(); return }
            switch res {
            case .success(let p):
                do {
                    try r.scene.replaceEnvironment(p, device: r.k.ctx.device)
                    self.uploadedEnv = (key, p.aux.cw, p.aux.ch)
                    self.settledEnv = self.env
                    if self.pendingEnvUndo?.key == key { self.flushPendingEnvUndo() }
                    r.setEnvironment(self.env, cdfWidth: p.aux.cw, cdfHeight: p.aux.ch)
                    vp.materialChanged()
                } catch {
                    self.rollBackEnvironment(key)
                    vp.flash("\(name) did not fit on the GPU.", seconds: 4)
                }
            case .failure(let e):
                self.rollBackEnvironment(key)
                vp.flash("Couldn’t load \(name): \(e)", seconds: 4)
            }
        }
        if waiting { vp.showProgress("Loading \(name)…") }
    }

    /// rendreSerializeFile's env: slug, rot (degrees), intensity, visible, height, and the HDRI Edit recipe
    /// while the dome is the one it was baked for. Other keys the file carried stay.
    private func writeEnvironment(into doc: RendreDocument) {
        var e = doc.environment ?? RendreEnvironment()
        e.slug = EnvLibrary.isDropped(env.slug) ? "studio" : env.slug; e.rot = env.rot; e.intensity = env.intensity; e.visible = env.visible; e.height = env.height
        e.hdriRecipe = env.hdriRecipe
        doc.environment = e
    }

    // MARK: actions

    @objc func resetView(_ sender: Any?) { setCamera(home, actionName: "Reset View") }

    /// `undoing`: an undo or redo of a view step, which keeps its place in the history even while A/B holds the view.
    func setCamera(_ c: OrbitCamera?, actionName: String, undoing: Bool = false, toView: Bool = false) {
        guard let vp = viewport, let c, let old = vp.camera, old != c else { return }
        // A/B holds the view between its two renders (Reset View, Frame This)
        if vp.cameraLocked, !undoing, !Self.mutated("abCameraMenuMoves") { vp.flash("The view holds still while A/B compares.", seconds: 2.5); return }
        // a locked view holds against every command but picking a view and Undo
        if !undoing, !toView, vp.viewRests() { return }
        if viewHeldForJob, !undoing { vp.flash("The view holds still while this renders.", seconds: 2.5); return }
        registerCameraUndo(old, actionName: actionName)
        vp.camera = c
        settled = c
        animViewMoved()
    }

    func registerCameraUndo(_ old: OrbitCamera, actionName: String) {
        flushPendingEnvUndo()
        undoManager?.registerUndo(withTarget: self) { doc in
            MainActor.assumeIsolated { doc.setCamera(old, actionName: actionName, undoing: true) }
        }
        undoManager?.setActionName(actionName)
    }

    /// An orbit, pan or zoom gesture ended: the move becomes one undo step, which also marks the
    /// document edited (the camera is saved as look.cam), so Revert to Saved applies to it.
    func cameraSettled() {
        animViewMoved()
        guard let now = viewport?.camera, let old = settled, now != old else { return }
        registerCameraUndo(old, actionName: "Move View")
        settled = now
        autosaveSoon()
    }

    /// Closing a window with edits asks first, as one sheet: Save / Don't Save / Cancel. Don't Save closes it and deletes
    /// its autosave; Save saves (the save panel for a new scene) and then closes; Cancel keeps it. Quitting asks the same
    /// of every edited window (AppKit's review). RENDRE_GATE_MUTATION closeSilently closes without asking (persist's red).
    override func canClose(withDelegate delegate: Any, shouldClose shouldCloseSelector: Selector?, contextInfo: UnsafeMutableRawPointer?) {
        let reply: (Bool) -> Void = { [weak self] ok in
            guard let self, let sel = shouldCloseSelector else { return }
            typealias Fn = @convention(c) (AnyObject, Selector, NSDocument, Bool, UnsafeMutableRawPointer?) -> Void
            let target = delegate as AnyObject
            guard let imp = target.method(for: sel) else { return }
            unsafeBitCast(imp, to: Fn.self)(target, sel, self, ok, contextInfo)
        }
        guard isDocumentEdited, let w = window else { reply(true); return }
        if Self.mutated("closeSilently") { reply(true); return }
        let a = NSAlert()
        a.messageText = "Save changes before closing?"
        a.informativeText = "Don’t Save discards the changes to “\(displayName ?? "this scene")”."
        a.addButton(withTitle: "Save")
        let dont = a.addButton(withTitle: "Don’t Save")
        dont.keyEquivalent = "d"; dont.keyEquivalentModifierMask = .command
        a.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        let doc = self
        a.beginSheetModal(for: w) { r in
            MainActor.assumeIsolated { () -> Void in
                switch r {
                case .alertFirstButtonReturn:
                    doc.saveThenClose = reply
                    doc.save(withDelegate: doc, didSave: #selector(Document.closingSave(_:didSave:contextInfo:)), contextInfo: nil)
                case .alertSecondButtonReturn: reply(true)
                default: reply(false)
                }
            }
        }
    }

    @objc func closingSave(_ doc: NSDocument, didSave: Bool, contextInfo: UnsafeMutableRawPointer?) {
        let r = saveThenClose; saveThenClose = nil
        r?(didSave)
    }

    override func updateChangeCount(_ change: NSDocument.ChangeType) {
        super.updateChangeCount(change)
        lookGeneration += 1
        autosaveSoon()
    }
    /// Counts every change the window records (an edit, an undo, a save): an import composed before one starts over.
    private(set) var lookGeneration = 0

    @objc func saveImage(_ sender: Any?) {
        guard let vp = viewport, let w = windowControllers.first?.window else { return }
        guard let img = vp.currentImage() else { NSSound.beep(); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = proposedName("png")
        let box = Unchecked(img)
        panel.beginSheetModal(for: w) { resp in
            guard resp == .OK, let url = panel.url else { return }
            do { try Document.writeImage(box.value, to: url) }
            catch { NSAlert(error: error).runModal() }
        }
    }

    static func writeImage(_ img: (pixels: [Float], width: Int, height: Int), to url: URL) throws {
        try writePNG(img.pixels, width: img.width, height: img.height, depth: .eight, to: url)
    }

    // MARK: render still

    /// Render › Render Still… and the stage's Render button: the sheet over this window.
    @objc func renderStill(_ sender: Any?) {
        guard let w = windowControllers.first?.window, viewport?.renderer != nil, !stageBusy, stillSheet == nil else { return }
        let sh = StillSheet(settings: stillSettings)
        sh.estimate = { [weak self] st in self?.stillEstimate(st) }
        sh.onAspect = { [weak self] a in self?.setRenderAspect(a) }
        sh.onTransparent = { [weak self] on in self?.setTransparent(on) }
        sh.onSettings = { [weak self] st in self?.stillSettings = st; self?.rememberStill(st) }
        sh.onCancel = { [weak self] in self?.endStillSheet() }
        sh.onRender = { [weak self] st in self?.stillSheetRender(st) }
        sh.onBatch = { [weak self] st in
            guard let self else { return }
            self.endStillSheet(); self.stillSettings = st; self.batchAddStill()
        }
        stillSheet = sh
        w.beginSheet(sh.window)
    }

    var stillSheetOpen: StillSheet? { stillSheet }
    /// A new version is being written: its name is taken before its file is there.
    var savingVersion = false
    /// A script run's answer to the still's save panel (a running NSSavePanel keeps the folder it opened in).
    nonisolated(unsafe) static var scriptStillURL: URL?
    /// A script run's gate outputs for the still the sheet starts.
    nonisolated(unsafe) static var scriptStillDebug: StillDebug?

    private func endStillSheet() {
        guard let sh = stillSheet else { return }
        stillSettings = sh.settings
        rememberStill(sh.settings)
        windowControllers.first?.window?.endSheet(sh.window)
        stillSheet = nil
    }

    /// Render… in the sheet: the sheet closes, a save panel proposes the web's name, and the still starts.
    private func stillSheetRender(_ st: StillSettings) {
        endStillSheet()
        guard let w = windowControllers.first?.window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [st.format.type]
        panel.nameFieldStringValue = proposedName(st.format.ext)
        panel.beginSheetModal(for: w) { [weak self] resp in
            MainActor.assumeIsolated {
                guard resp == .OK, let url = Self.scriptStillURL ?? panel.url, let self else { return }
                self.startStill(st, to: url, debug: Self.scriptStillDebug ?? StillDebug(), livePreview: true)
            }
        }
    }

    /// The aspect every frame guide, shot fit and render uses.
    var docAspect: Double { Self.mutated("aspectSplit") ? film.aspect : stillSettings.aspect }

    /// The one aspect of the document: the safe box, a still, Film, Shots, the Turntable and Batch all use it, and a
    /// change from any control is one undo step. Kept across launches.
    /// `kept`: what new windows start from, when that isn't `a` (an undo puts back what it was).
    func setRenderAspect(_ a: Double, kept: Double? = nil) {
        let old = film.aspect, oldKept = StillSettings.savedAspect
        stillSettings.aspect = a
        if !Self.mutated("aspectSplit") { film.aspect = a }
        // the movie command's --size is its own, not the shape the person's next window opens with
        let command = MovieCommand.running && !Self.mutated("movieWritesPrefs")
        if TestScript.path == nil && !command { UserDefaults.standard.set(kept ?? a, forKey: StillSettings.aspectKey) }
        viewport?.safeAspect = a
        if abs(old - a) > 1e-9, let um = undoManager {
            um.registerUndo(withTarget: self) { doc in MainActor.assumeIsolated { doc.setRenderAspect(old, kept: oldKept) } }
            um.setActionName("Aspect")
        }
        filmCard?.sync(); animRenderCard?.sync(); turntableCard?.sync(); shotsCard?.sync()
    }

    /// Transparent background hides the floor on the stage and in the still (the web's _rtSetAlpha).
    func setTransparent(_ on: Bool) {
        stillSettings.transparent = on
        applyTransparency()
    }

    /// The Floor's visibility as the scene loaded it: Transparent background off returns it there.
    var floorHiddenByScene = false
    /// look.bgColor as the stage shows it, the color at the start of a color-well edit, and the timer that commits it.
    var bgColor: [Double] = [1, 1, 1]
    /// look.photo as the stage shows it, and the state a live edit of it began from.
    var photo: PhotoRecord?
    var photoDragStart: PhotoState?
    /// Match in progress and the lines over the stage.
    var match: MatchState?
    var matchView: MatchView?
    var bgEditStart: [Double]?
    var bgCommitTimer: Timer?
    /// rtWhiteFloor's floor half: the scene's floor is uncolored, so a near-white background turns it white.
    var floorCanWhite = false

    func applyTransparency() {
        guard let vp = viewport, let r = vp.renderer else { return }
        let g = r.scene.groundPart
        guard g >= 0, g < r.scene.partCount else { return }
        let w = r.scene.partWord(g)
        let want = stillSettings.transparent || floorHiddenByScene ? (w | 0x8000_0000) : (w & 0x7fff_ffff)
        if want != w { r.scene.setPartWord(g, want); vp.materialChanged() }
    }

    /// Renders `st` to `url` off the main thread, its progress over the stage; one still per window at a time.
    /// `viewAspect` is the shape of the view the safe box was drawn in (the window's now unless given); `hudPrefix`
    /// leads the progress line; `announce` false leaves the saved/stopped message to the caller.
    /// A still: the exact parts cut for its own height first (Document+Recut), then rendered.
    func startStill(_ st: StillSettings, to url: URL, debug: StillDebug = StillDebug(), viewAspect: Double? = nil,
                    hudPrefix: String? = nil, announce: Bool = true, remember: Bool = true, livePreview: Bool = false,
                    completion: ((Result<StillResult, Error>) -> Void)? = nil) {
        // an Explodre still being solved or adopted (a script straight after Open) is waited for, not drawn half done
        if exUnsettled, !Self.mutated("stillIgnoresExplodre") {
            exWaitSettled(deadline: CACurrentMediaTime() + 120) { [weak self] in
                self?.startStill(st, to: url, debug: debug, viewAspect: viewAspect, hudPrefix: hudPrefix, announce: announce,
                                 remember: remember, livePreview: livePreview, completion: completion)
            }
            return
        }
        guard let vp = viewport, vp.renderer != nil, let cam = vp.camera, stillJob == nil, !stillCutting else {
            completion?(.failure(StillJob.Failure(description: "a still is already rendering, or nothing is on the stage"))); return
        }
        guard recut.base != nil, Prefs.viewCut, !Self.mutated("stillOnViewCut") else {
            startStillNow(st, to: url, debug: debug, viewAspect: viewAspect, hudPrefix: hudPrefix, announce: announce, remember: remember,
                          livePreview: livePreview, completion: completion)
            return
        }
        let A = viewAspect ?? Double(vp.bounds.width) / Double(max(vp.bounds.height, 1))
        let (W, H) = st.size
        stillCutting = true
        recutForStill(camera: cam, width: W, height: H, viewAspect: A) { [weak self] in
            guard let self else { return }
            self.stillCutting = false
            self.startStillNow(st, to: url, debug: debug, viewAspect: viewAspect, hudPrefix: hudPrefix, announce: announce, remember: remember,
                               livePreview: livePreview, completion: completion)
        }
    }

    private func startStillNow(_ st: StillSettings, to url: URL, debug: StillDebug, viewAspect: Double?,
                               hudPrefix: String?, announce: Bool, remember: Bool, livePreview: Bool,
                               completion: ((Result<StillResult, Error>) -> Void)?) {
        let st = { var s = st; s.floorShadow = floorShadow; return s }()
        guard let vp = viewport, let r = vp.renderer, let cam = vp.camera, stillJob == nil else {
            completion?(.failure(StillJob.Failure(description: "a still is already rendering, or nothing is on the stage"))); return
        }
        // an HDR photo is the 8-bit still first, to a hidden file, and then that picture with its highlights beside it
        let hdr = st.format == .hdr
        if hdr, !HDRPhoto.available {
            if announce { vp.flash(HDRPhoto.needs, seconds: 6) }
            completion?(.failure(StillJob.Failure(description: HDRPhoto.needs))); return
        }
        // a still not remembered (a batch item, a contact cell) shows its transparency while it renders, then the
        // window's own comes back
        let ownTransparent = stillSettings.transparent
        if remember { stillSettings = st; rememberStill(st) } else { stillSettings.transparent = st.transparent }
        applyTransparency()
        let A = viewAspect ?? Double(vp.bounds.width) / Double(max(vp.bounds.height, 1))
        // rtOfflineRender's wantAi: AfterImage in renders on, and a rig to carry or the environment layer asked for
        // Superimpute: other computers help when Use Other Computers is on and one is enabled; AfterImage's environment layer is a
        // second pass only this Mac traces, so it stays off for such a still
        let helpers = pendingSplit == nil && Prefs.useOtherComputers ? Computers.load().filter(\.enabled) : []
        let envLayer = Prefs.embedAfterImageEnv && helpers.isEmpty
        let ai: AfterImageOptions? = !hdr && Prefs.embedAfterImage && (!lights.isEmpty || envLayer) ? AfterImageOptions(env: envLayer) : nil
        let recipe = Prefs.embedRecipe && !st.format.isEXR && !Self.mutated("recipeDropped") ? stillRecipe().map(Unchecked.init) : nil
        // the shadow catcher and mattes read the still's part ids; the catcher traces the floor even under Transparent
        // background, and Accurate a second time with every other part hidden (both jobs take the words at init)
        let extras = (st.shadowCatcher || (st.mattes && !hdr)) && !st.format.isEXR && !Self.mutated("stillExtrasIgnored")
        // the catcher and mattes work on whole frames (the picture, its ids, the floor alone, a matte, the writer's copy:
        // about 36 bytes a pixel); past 40% of this Mac's memory they are refused before anything renders
        if extras {
            let (W, H) = st.size, need = Double(W * H) * 36, have = Double(ProcessInfo.processInfo.physicalMemory)
            if need > have * (Self.mutated("extrasBudgetTiny") ? 0.00001 : 0.4) {
                let msg = String(format: "Shadow catcher and mattes at %d × %d need about %.1f GB; this Mac has %.0f GB. Choose a smaller size, or turn them off.",
                                 W, H, need / 1e9, have / 1e9)
                if announce { vp.flash(msg, seconds: 7) }
                if !remember { stillSettings.transparent = ownTransparent; applyTransparency() }
                completion?(.failure(StillJob.Failure(description: msg))); return
            }
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rendre-still-\(UUID().uuidString.prefix(8))")
        var dbg = debug
        let base = { () -> StillSettings in
            var s = st
            if hdr, Self.mutated("hdrBaseDiffers") { s.denoise.toggle() }
            if hdr { s.format = .png8; s.mattes = false; s.transparent = false }
            return s
        }()
        let target = hdr ? tmp.appendingPathExtension("base.png") : url
        var jobSt = base
        let idsURL = extras ? (debug.idsPath.map { URL(fileURLWithPath: $0) } ?? tmp.appendingPathExtension("ids")) : nil
        if let idsURL { dbg.idsPath = idsURL.path }
        let g = r.scene.groundPart, hasFloor = g >= 0 && g < r.scene.partCount && !floorHiddenByScene
        let words = (0 ..< r.scene.renderPartCount).map { r.scene.partWord($0) }
        if st.shadowCatcher && hasFloor { jobSt.transparent = false; r.scene.setPartWord(g, words[g] & 0x7fff_ffff) }
        let job = StillJob(renderer: r, camera: cam, viewAspect: A, settings: jobSt, url: target, debug: dbg, afterImage: ai)
        if hdr { job.gain = debug.hdrFault == .room ? nil : try? RowFile(bytesPerRow: st.size.w * 4) }
        job.split = pendingSplit; pendingSplit = nil
        var siBuilt: SuperimputeRun?
        lastSuperimpute = nil
        // a picture made the environment in this session (Environment from Image) is not in the scene file (a file saves "studio"
        // in its place): another computer would render the studio, so none is used
        let farmWhy = EnvLibrary.isDropped(env.slug)
            ? "an environment made from a picture stays on this Mac"
            : r.photoShown && !st.transparent && !st.format.isEXR ? "a still with a photo renders on one computer"
            : labelFarmBlocker() ?? cutFarmBlocker()
        if !helpers.isEmpty, let why = farmWhy {
            vp.machineLinesSeen = []
            vp.showMachines([("This Mac", 0, "tracing", false)] + helpers.map { ($0.name, 0, "not used: \(why)", true) })
            lastSuperimpute = SuperimputeSummary(line: "", shares: [("This Mac", max(1, jobSt.samples))] + helpers.map { ($0.name, 0) },
                                                 states: helpers.map { "\($0.name): not used: \(why)" }, handshake: Dictionary(uniqueKeysWithValues: helpers.map { ($0.name, "refused") }))
        } else if !helpers.isEmpty {
            do {
                let hs = try job.handshake()
                let bundle = try sceneData(forDisk: false)
                let (W, H) = jobSt.size
                var spec: [String: Any] = ["w": W, "h": H, "exr": jobSt.format.isEXR, "transparent": jobSt.transparent,
                                           "camera": Self.cameraJSON(cam)]
                // parts a track holds posed are not in the scene file: their places go with the job
                if anim.tracks?.movesParts == true, let moved = farmMovedRows() { spec["moved"] = moved }
                // exact surfaces cut finer for this still than the file holds go as their own file
                let cut = recut.drawn.isEmpty ? nil : try farmGeometry(RendreDocument.load(data: bundle))
                if jobSt.shadowCatcher { spec["catcher"] = ["strength": jobSt.catcherStrength, "accurate": false] }
                let key = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/id_ed25519").path
                let run = SuperimputeRun(computers: helpers, samples: max(1, jobSt.samples), width: W, height: H, handshake: hs, bundle: bundle, geometry: cut?.data, job: spec,
                                         identity: FileManager.default.fileExists(atPath: key) ? key : nil)
                let v = Unchecked(vp), stamp = Unchecked(LastReport())
                run.onChange = { [weak run] in
                    let now = CACurrentMediaTime()
                    guard let run, now - stamp.value.t > 0.2 else { return }
                    stamp.value.t = now
                    let rows = run.lines()
                    DispatchQueue.main.async { MainActor.assumeIsolated { if v.value.stillText != nil { v.value.showMachines(rows) } } }
                }
                job.split = run.split()
                siBuilt = run
                vp.machineLinesSeen = []
                vp.showMachines(run.lines())
            } catch {
                vp.showMachines([("Other computers", 0, "not used: \(error)", true)])
            }
        }
        let siRun = siBuilt
        superimputeRun = siRun
        var floorJob: StillJob?, floorURL: URL?
        if st.shadowCatcher && st.shadowAccurate && hasFloor && !Self.mutated("catcherOnePass") {
            for i in 0 ..< r.scene.renderPartCount where i != g { r.scene.setPartWord(i, words[i] | 0x8000_0000) }
            var fs = jobSt; fs.mattes = false; fs.format = base.format.bits == 16 ? .png16 : .png8
            let fu = tmp.appendingPathExtension("floor.png")
            floorJob = StillJob(renderer: r, camera: cam, viewAspect: A, settings: fs, url: fu, debug: StillDebug(), afterImage: nil)
            floorURL = fu
            floorJob?.drawsCage = false
            job.follower = floorJob
        }
        for i in 0 ..< r.scene.renderPartCount where r.scene.partWord(i) != words[i] { r.scene.setPartWord(i, words[i]) }
        let follow = floorJob, followURL = floorURL
        let matteParts = base.mattes ? (0 ..< r.scene.partCount).filter { $0 != g && words[$0] & 0x8000_0000 == 0 }.map { ($0, $0 < partNames.count ? partNames[$0] : "part \($0)") } : []
        stillJob = job
        if livePreview && !Self.mutated("livePreviewOff") {
            let v = Unchecked(vp)
            job.preview = { img in DispatchQueue.main.async { MainActor.assumeIsolated { if v.value.stillText != nil { v.value.showStillPreview(img) } } } }
        }
        let (W, H) = st.size
        let single = W * H <= StillJob.maxBandPixels
        let lead = hudPrefix.map { $0 + " · " } ?? ""
        vp.showStill(lead + "Rendering \(W) × \(H)…", fraction: 0, stop: single && siRun == nil ? "Stop & Save" : "Stop")
        let box = Unchecked((self, vp))
        let done = Unchecked(completion)
        let last = Unchecked(LastReport())
        DispatchQueue.global(qos: .userInitiated).async {
            func report(_ prefix: String) -> @Sendable (StillProgress) -> Void {
                { p in
                    let now = CACurrentMediaTime()
                    guard now - last.value.t > 0.1 || p.phase != .tracing else { return }
                    last.value.t = now
                    DispatchQueue.main.async { MainActor.assumeIsolated {
                        box.value.0.stillProgressed(p, follower: !prefix.isEmpty)
                        box.value.1.showStill(lead + prefix + Self.describe(p, W, H), fraction: p.fraction, stop: p.phase == .tracing ? (single && siRun == nil ? "Stop & Save" : "Stop") : nil)
                        if let siRun { box.value.1.showMachines(siRun.lines()) }
                    } }
                }
            }
            var out = Result { try job.run(progress: report("")) }
            // an HDR photo's picture is whole from here on, whatever becomes of the steps after it
            let whole: StillResult? = if hdr, case .success(let r) = out, r.saved { r } else { nil }
            siRun?.finish()
            // a still stopped and saved keeps its catcher and mattes; one stopped before or during the accuracy pass
            // takes the fast shadow (the floor read off the still itself) and reads as stopped
            if case .success(var res) = out, res.saved, extras {
                out = Result {
                    var floor = followURL
                    if let follow, !res.stopped {
                        let f = try follow.run(progress: report("Shadow accuracy pass · "))
                        if !f.saved || f.stopped { floor = nil; res.stopped = true }
                    } else { floor = nil }
                    if floor == nil, let f = followURL { try? FileManager.default.removeItem(at: f) }
                    if Document.mutated("catcherStopReturnsBeauty"), res.stopped { return res }
                    DispatchQueue.main.async { MainActor.assumeIsolated { box.value.1.showStill(lead + "Shadow and mattes…", fraction: 1, stop: nil) } }
                    try Self.stillExtras(base, url: target, ids: idsURL!, floorId: hasFloor ? UInt32(g + 1) : 0, floorURL: floor, parts: matteParts,
                                         keepIds: debug.idsPath != nil)
                    return res
                }
            }
            if hdr {
                if case .success(var res) = out, res.saved {
                    out = Result {
                        DispatchQueue.main.async { MainActor.assumeIsolated { box.value.1.showStill(lead + "HDR photo…", fraction: 1, stop: nil) } }
                        guard let gain = job.gain else { throw StillJob.Failure(description: "no room for the highlights") }
                        let t = Date()
                        if debug.hdrFault == .write { throw StillJob.Failure(description: "the writer refused") }
                        try HDRPhoto.write(base: target, gain: gain, dpi: st.unit != .px ? st.dpi : nil, to: url)
                        let s = Date().timeIntervalSince(t)
                        res.url = url; res.writeSeconds += s; res.totalSeconds += s
                        return res
                    }
                }
                if let keep = debug.basePath { try? FileManager.default.copyItem(at: target, to: URL(fileURLWithPath: keep)) }
                if case .failure = out, var res = whole, !Document.mutated("hdrLosesStill") {
                    let kept = KeepFile.png(target, for: url)
                    res.url = kept
                    let apart = kept.deletingLastPathComponent().standardizedFileURL != url.deletingLastPathComponent().standardizedFileURL
                    res.note = "HDR photo failed. Saved \(kept.lastPathComponent)" + (apart ? " in \(kept.deletingLastPathComponent().lastPathComponent)." : ".")
                    out = .success(res)
                } else { try? FileManager.default.removeItem(at: target) }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let (doc, vp) = box.value
                    doc.stillJob = nil
                    let si = siRun.map { Self.superimputeSummary($0, out) }
                    if let si { doc.lastSuperimpute = si }
                    vp.showMachines([])
                    if !remember, !Self.mutated("stillKeepsItsTransparency") { doc.stillSettings.transparent = ownTransparent; doc.applyTransparency() }
                    vp.showStill(nil)
                    vp.showStillPreview(nil)
                    if case .success(let res) = out, res.saved, res.url.pathExtension != "heic", let recipe { Self.embedRecipe(recipe.value, spp: res.samples, in: res.url) }
                    switch out {
                    case .success(let res) where !announce:
                        doc.lastStillResult = res
                        RenderClock.shared.learnStill(doc.renderJob(st), scene: doc.clockScene, res: res, stageK: doc.batchStageK ?? doc.stageK)
                    case .failure where !announce: break
                    case .success(let res):
                        doc.lastStillResult = res
                        if res.saved {
                            RenderClock.shared.learnStill(doc.renderJob(st), scene: doc.clockScene, res: res, stageK: doc.stageK)
                            vp.flash(res.note ?? si?.line ?? "Saved \(url.lastPathComponent) — \(W) × \(H) · \(res.samples)\(res.stopped ? "/\(res.requested)" : "") samples · \(Self.duration(res.totalSeconds))", seconds: si == nil && res.note == nil ? 5 : 9)
                        } else {
                            vp.flash("Render stopped — nothing saved", seconds: 4)
                        }
                    case .failure(let e):
                        vp.flash("Render failed: \(e)", seconds: 6)
                    }
                    done.value?(out)
                }
            }
        }
    }

    final class LastReport: @unchecked Sendable { var t = 0.0 }

    /// The Stop on the stage's progress: a running batch stops (the item in flight keeps what it has), a movie
    /// keeps the frames already done, a still stops.
    func stopStill() {
        if batchRunning { batchStop() } else if movieRecording || filmPreviewing { movieCancel = true }
        stillJob?.cancel()
    }

    nonisolated static func describe(_ p: StillProgress, _ W: Int, _ H: Int) -> String {
        switch p.phase {
        case .tracing:
            var s = "Rendering \(W) × \(H) · \(Int(p.fraction * 100))% · \(p.samples)/\(p.of)"
            if p.bands > 1 { s += " · band \(p.band)/\(p.bands)" }
            if let e = p.etaSeconds { s += " · ~\(duration(e)) left" }
            return s
        case .denoising: return p.bands > 1 ? "Denoising band \(p.band)/\(p.bands)…" : "Denoising…"
        case .environment: return "AfterImage: environment layer · \(Int(p.fraction * 100))%" + (p.bands > 1 ? " · band \(p.band)/\(p.bands)" : "")
        case .afterImage: return "Saving AfterImage · \(p.samples)%"
        case .saving: return "Saving…"
        }
    }

    nonisolated static func duration(_ s: Double) -> String {
        s < 1 ? "<1 s" : s < 90 ? "\(Int(s.rounded())) s" : "\(Int(s / 60)) min \(String(format: "%02d", Int(s.truncatingRemainder(dividingBy: 60)))) s"
    }

    /// Set by close(): a load landing after it does nothing.
    private(set) var closed = false

    override func close() {
        closed = true
        wrigCloseAll()
        closeApplyChooser()   // its event monitor goes with the window
        // a window closing mid-run: the item in flight goes back to pending in the file before it closes
        if batchRunning, let i = batchItems.firstIndex(where: { $0.status == .running }) {
            batchItems[i].status = .pending; batchItems[i].out = nil; batchItems[i].at = Date()
            batchSpliceNow()
        }
        batchRunning = false; movieCancel = true; previewTimer?.invalidate()
        breakupPreviewTimer?.invalidate(); rigColorTimer?.invalidate(); shotPreviewTimer?.invalidate(); bgCommitTimer?.invalidate()
        if let o = previewObserver { NotificationCenter.default.removeObserver(o); previewObserver = nil }
        stillJob?.cancel()
        hdriEditor?.discard(); hdriEditor = nil
        if let d = sceneDir { try? FileManager.default.removeItem(at: d) }
        SourceStore.release(sourceURL)
        autosaveClosed()
        dropOpenedCopy()
        super.close()
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if let mi = item as? NSMenuItem, let id = mi.identifier?.rawValue, IntelClass.off(id) {
            if !mi.title.hasSuffix(IntelClass.menuMark) { mi.title += IntelClass.menuMark }
            return false
        }
        if let v = validateMenuCommand(item) { return v }
        if let v = validateHistoryItem(item) { return v }
        switch item.action {
        case #selector(renderStill(_:)): return viewport?.renderer != nil && !stageBusy && stillSheet == nil
        case #selector(saveAsNewVersion(_:)): return canSave && !savingVersion
        case #selector(resetView(_:)), #selector(saveImage(_:)): return viewport?.renderer != nil
        case #selector(save(_:)), #selector(saveAs(_:)), #selector(saveTo(_:)), #selector(duplicate(_:)): return canSave && super.validateUserInterfaceItem(item)
        default:
            if let v = validateSceneItem(item) { return v }
            return super.validateUserInterfaceItem(item)
        }
    }
}
