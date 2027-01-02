import AppKit
import RendreScene

/// What the preview's picture depends on, and where a batch item keeps it.
///
/// A queued item renders with the look it was added with: `Document.currentSnapshot()` takes it and
/// `Document.applySnapshot(_:)` puts it back before the item renders. Every stored property of `Document` is named
/// below, either as the `BatchSnapshot` field (or the item's own field) that carries it, or as a property that does not
/// change a picture, with the reason. The `batchstate` gate reads the document's own properties and fails on one that is
/// in neither list, and on a named snapshot field that is not there: a feature that adds state the picture reads has to
/// say here where a batch keeps it.
enum PictureStateKind: Equatable {
    /// A field of `BatchSnapshot`.
    case snapshot(String)
    /// Carried by the batch item itself (`BatchItem`), not its snapshot.
    case item(String)
    /// Does not change what a render draws, or is derived from a property that does.
    case none(String)
    /// Changes the picture and a batch item does not keep it yet (the gate prints these; nothing is dropped silently).
    case gap(String)
}

extension Document {
    static let pictureState: [String: PictureStateKind] = PictureStateTable.rows

    /// The audit the gate runs: this document's stored properties that the table does not name, the table's rows
    /// that name no property, and the snapshot fields the table names that `BatchSnapshot` does not have.
    func pictureStateAudit() -> (unclassified: [String], stale: [String], badFields: [String], gaps: [String]) {
        let own = Set(Mirror(reflecting: self).children.compactMap { $0.label?.replacingOccurrences(of: "$__lazy_storage_$_", with: "") })
        let rows = Self.pictureState
        let unclassified = own.filter { rows[$0] == nil }.sorted()
        let stale = rows.keys.filter { !own.contains($0) }.sorted()
        let snapFields = Set(currentSnapshot().map { Mirror(reflecting: $0).children.compactMap(\.label) } ?? [])
        let itemFields = Set(Mirror(reflecting: BatchItem(id: 0, label: "", W: 1, H: 1, SPP: 1, geomKey: ("", 0))).children.compactMap(\.label))
        var bad: [String] = []
        for (k, v) in rows.sorted(by: { $0.key < $1.key }) {
            if case .snapshot(let f) = v, !snapFields.contains(f) { bad.append("\(k) → snapshot.\(f)") }
            if case .item(let f) = v, !itemFields.contains(f) { bad.append("\(k) → item.\(f)") }
        }
        let gaps = rows.compactMap { k, v -> String? in if case .gap(let why) = v, own.contains(k) { return "\(k): \(why)" } else { return nil } }.sorted()
        return (unclassified, stale, bad, gaps)
    }
}

enum PictureStateTable {
    private static func snap(_ f: String, _ names: String...) -> [(String, PictureStateKind)] { names.map { ($0, .snapshot(f)) } }
    private static func item(_ f: String, _ names: String...) -> [(String, PictureStateKind)] { names.map { ($0, .item(f)) } }
    private static func none(_ why: String, _ names: String...) -> [(String, PictureStateKind)] { names.map { ($0, .none(why)) } }
    private static func gap(_ why: String, _ names: String...) -> [(String, PictureStateKind)] { names.map { ($0, .gap(why)) } }

    static let rows: [String: PictureStateKind] = Dictionary([
        // what the picture is drawn from
        snap("env", "env"),
        snap("parts", "assignments", "overrides", "libRows", "overrideRows", "sceneEdited"),
        snap("labels", "labels"), snap("labelTime", "labelTime"), snap("volTime", "volTime"),
        snap("section", "sectionOn", "sectionAxis", "sectionSlice", "sectionSign"),
        snap("placements", "placements"), snap("rigShown", "rigs"), snap("trackMoves", "batchTrackMoved"),
        snap("ex", "ex"), snap("bg", "bgColor"), snap("photo", "photo"),
        snap("exposure", "lookExposure"), snap("lookRest", "lookBounces"), snap("dof", "lookDof"),
        item("lights", "lights"),
        item("snapshot", "batchItems"),
        item("format", "stillSettings"),
        item("filmKeys", "filmKeys", "film"), item("anim", "anim"),
        // what is saved or derived from the above, with the reason
        none("the pictures and clips are kept by hash; a label names them and the file keeps those the items use", "labelImages", "labelVideos"),
        none("derived from the labels, the clock and the pictures", "labelPacked"),
        none("the label being edited, and its edit in progress", "labelSel", "labelPick", "labelSlideStart"),
        none("the editors, the window and what they show", "viewport", "drawer", "envDrawer", "editor", "tabs", "stageToDrawer", "stageToTabs", "sidebarCollapsed",
             "exportCard", "stillSheet", "batchDrawer", "shotsCard", "turntableCard", "filmCard", "animRenderCard", "motionCard", "motionsCard", "markupBar",
             "markupView", "paintView", "gumball", "hdriEditor", "chooser", "chooserTarget", "wrig"),
        none("the environment's loading and edit bookkeeping; `env` is what is drawn", "uploadedEnv", "requestedEnv", "envDragStart", "settledEnv", "pendingEnvUndo", "envBeforeRig"),
        none("part names, order and grouping: what the lists show", "partNames", "partOrder", "partGroup", "groupNames", "groupCollapsed", "groupPick", "composedOrder",
             "partHasUV", "editorPart", "partLink", "partFrom", "partExact", "linkClip", "pendingSelection"),
        none("the material tables a part's row indexes; the part's own choice is `parts`", "matRows", "loadedOverrides", "nextOverrideRow", "freshGroundRow", "textureIds", "textures", "matDragStart"),
        none("the clip files not found, by part: what the list says and why a film reports a still part; the pose is `rigShown`", "clipsMissing"),
        none("the model's units: one per scene", "mmPerUnit", "mmSource", "mmExt"),
        none("caches and counters of loads and bakes", "volumeBakes", "volumeBakeRefused", "imageSeq", "sceneGeneration", "imageLatest", "volumeBaking", "volumeBakeSeen",
             "previewObserver", "previewPending", "imageLoads", "imports", "lookGeneration", "paintCache", "paintStroke", "paintStrokeLocal"),
        none("the camera's own bookkeeping; `camera` is in the snapshot", "home", "settled", "frameFit", "fitPick", "lensDragStart", "shiftDragStart", "customShots", "currentViewId"),
        none("loading, scene exchange and link state", "loading", "reloadAfterLoad", "addToScene", "sceneDir", "sceneSeq", "sceneMessage", "pendingLink", "receivingLinkId",
             "lastSceneMessage", "linkTimer", "sceneLoadedOnce", "loadFailure", "sourceURL", "importedName", "givenName", "importTriangles", "skeleton", "pendingOverlay", "pendingSave",
             "saveFolder", "saveThumb"),
        none("compare A / B shows two stills", "abPhase", "abA"),
        none("what the open file asked `stillSettings` to be, so the window's own comes back with the next file", "fileFrame"),
        none("a render in progress and its bookkeeping", "stillJob", "pendingSplit", "superimputeRun", "lastSuperimpute", "stillCutting", "lastStillResult", "lastTurntable", "lastFilm",
             "lastContactSheet", "contactRunning", "movieRecording", "posingMoment", "movieCancel", "movieProgress", "movieResumed", "filmKeep", "awake", "filmInfo", "filmNote", "filmPreviewing", "previewTimer", "shotPreviewTimer"),
        none("geometry bounds the parts' placements and the solve derive", "partBoxes", "partUids", "partExcluded", "recut", "recutPaintBlocked"),
        none("playback stops when a batch starts (batchRun stopRigPlay), and the pose is `rigShown`", "rigPlay", "motionDrag", "motionPart", "autoMotionPending", "settling", "gizSnap"),
        none("which row, light or tool is picked, and a drag in progress", "lightPick", "lightsCollapsed", "rollDragStart", "lookEdited", "lookDragStart", "focusArmed", "highlightArmed", "highlightStrobe", "aimArmed", "twistFrom",
             "highlightsPlaced", "floorDragStart", "rigDragStart", "photoDragStart", "match", "matchView", "savingVersion", "rigColorTimer", "breakupPreviewTimer", "bgEditStart", "bgCommitTimer", "moodFitting", "moodFitExposure", "envRollbacks", "preMood", "moodKeys"),
        none("the quality tag (Draft, Studio, Final) names bounces and samples, which are kept", "qualityPick"),
        none("measuring and markup draw over the preview only", "measureOn", "measurePts"),
        none("saved looks and moods are lists the person applies; what they set is kept as values", "looks", "mood"),
        none("the batch itself", "batchIdSeq", "batchShared", "batchRunning", "batchPaused", "batchStopping", "budgetHours", "batchLive", "batchStageK", "budgetPriority", "batchFolder", "batchUid",
             "batchFolderRecord", "batchResumeOffer", "batchSpliceWarned", "batchStarting", "batchRenderCount"),
        none("what Film, Shots, Turntable and Animation play: the item keeps its keys, and the clock's effects are in the fields above", "shotSession", "turntable", "filmKeysActive",
             "filmCur", "pendingShotRebake", "animRun", "animEnding", "animScrubTask", "animPlaying", "animPaused", "animP", "animPlayGen", "animKeyN", "animOwnShot", "animKeepsExplode",
             "animEndBusy", "animStepLast"),
        none("the medium specks built from a material's record and their drift clock: derived, `parts` holds the record", "particleBuilt", "speckParts", "speckFirstSphere", "speckLoopU", "speckMotion"),
        none("File > Revert To's bookkeeping: the copy opened and whether it asked", "openedCopy", "revertAsked"),
        none("which part the material editor reopens on", "reopenEditorPart"),
        none("the autosave and the window's save state", "autosave", "restoredEdited", "saveThenClose", "restoreNote", "autosaveSnapshotAt", "closed"),
        none("the floor's state at load", "floorHiddenByScene", "floorCanWhite"),
        snap("paint", "paintLogs"), snap("fili", "fili"), snap("mix", "audioBake"), snap("volResume", "volResume"),
        none("the brush and its stroke in progress; the paint it made is `paint`", "paintOn", "paintBrush", "paintLogBefore"),
    ].flatMap { $0 }, uniquingKeysWith: { a, _ in a })
}
