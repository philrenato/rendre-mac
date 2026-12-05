import AppKit
import QuickLookUI
import UniformTypeIdentifiers

/// The space-bar preview of a .rendre: the stage as it was saved.
final class PreviewProvider: QLPreviewProvider, QLPreviewingController {
    func providePreview(for request: QLFilePreviewRequest) async throws -> QLPreviewReply {
        guard let png = RendreThumb.png(request.fileURL), let cg = RendreThumb.image(png, maxPixel: 2048) else { throw NSError(domain: "design.renato.rendre", code: 1) }
        let reply = QLPreviewReply(dataOfContentType: .png, contentSize: CGSize(width: cg.width, height: cg.height)) { _ in png }
        reply.title = request.fileURL.deletingPathExtension().lastPathComponent
        return reply
    }
}
