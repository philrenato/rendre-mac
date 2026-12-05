import AppKit
import QuickLookThumbnailing

/// Finder's icon for a .rendre: the stage as it was saved, fitted to the size asked for.
final class ThumbnailProvider: QLThumbnailProvider {
    override func provideThumbnail(for request: QLFileThumbnailRequest, _ handler: @escaping (QLThumbnailReply?, Error?) -> Void) {
        let side = Int(max(request.maximumSize.width, request.maximumSize.height) * max(request.scale, 1))
        guard let png = RendreThumb.png(request.fileURL), let cg = RendreThumb.image(png, maxPixel: max(side, 64)) else {
            handler(nil, NSError(domain: "design.renato.rendre", code: 1)); return
        }
        let m = request.maximumSize, k = min(m.width / CGFloat(cg.width), m.height / CGFloat(cg.height))
        let size = CGSize(width: max(1, CGFloat(cg.width) * k), height: max(1, CGFloat(cg.height) * k))
        handler(QLThumbnailReply(contextSize: size) { ctx -> Bool in
            // the whole context, whatever its scale: Quick Look hands a context of contextSize × request.scale pixels, and
            // drawing in `size` points filled only its bottom-left quarter at 2x (the rest stayed white). The clip's
            // bounding box is the context's full extent in its own user space at any scale.
            ctx.interpolationQuality = .high
            let full = ctx.boundingBoxOfClipPath
            ctx.draw(cg, in: full.isEmpty || full.isInfinite ? CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height) : full)
            return true
        }, nil)
    }
}
