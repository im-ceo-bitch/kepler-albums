import Foundation

enum ImageMode: Sendable {
    case thumbnail
    case full
}

/// All sizing contracts are in physical pixels. Album covers and the grid use
/// aspect fill; the viewer must preserve the entire frame, including panoramas.
enum ImageSizing {
    static func target(_ pixels: CGSize, mode: ImageMode) -> CGSize {
        let cap: CGFloat = mode == .thumbnail ? 1024 : 3072
        guard pixels.width.isFinite, pixels.height.isFinite,
              pixels.width > 0, pixels.height > 0 else { return CGSize(width: 1, height: 1) }
        let ratio = min(1, cap / max(pixels.width, pixels.height))
        return CGSize(width: max(1, ceil(pixels.width * ratio)),
                      height: max(1, ceil(pixels.height * ratio)))
    }

    /// Input dimensions must already reflect EXIF orientation. Avoid inflating
    /// a tiny image or decoding the entire long edge of a panorama for a tile.
    static func maxImageEdge(source: CGSize, target: CGSize, mode: ImageMode) -> Int {
        let box = self.target(target, mode: mode)
        let side = max(box.width, box.height)
        guard source.width.isFinite, source.height.isFinite,
              source.width > 0, source.height > 0 else { return Int(side) }
        let x = box.width / source.width
        let y = box.height / source.height
        let ratio = mode == .thumbnail ? max(x, y) : min(x, y)
        let edge = max(source.width, source.height) * min(1, ratio)
        let limit = mode == .thumbnail ? min(1280, side * 2.5) : side
        return Int(max(1, ceil(min(limit, edge))))
    }
}
