import CoreGraphics
import Foundation
import simd

public enum ScalingMode: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Whole remote screen visible, letterboxed.
    case fit
    /// Viewport filled, edges cropped.
    case fill
    /// One remote pixel per device pixel (pan to see the rest).
    case native

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fit: "Fit"
        case .fill: "Fill"
        case .native: "Native (1:1)"
        }
    }
}

/// Pure geometry shared by rendering and input mapping, so the pixel you see is exactly the pixel
/// you click. All coordinates are drawable pixels with a top-left origin.
public struct ViewportLayout: Equatable, Sendable {
    public var contentSize: CGSize
    public var drawableSize: CGSize
    public var mode: ScalingMode
    /// Additional user zoom on top of the mode's base scale (≥ 1).
    public var zoom: CGFloat
    /// Content offset from centered position, drawable pixels.
    public var pan: CGPoint
    /// Drawable pixels at the top and bottom covered by controls or the keyboard. The image is fitted,
    /// centered and clamped inside the uncovered part, so every edge of it can be brought into view.
    public var obscuredTop: CGFloat
    public var obscuredBottom: CGFloat

    public init(
        contentSize: CGSize,
        drawableSize: CGSize,
        mode: ScalingMode,
        zoom: CGFloat = 1,
        pan: CGPoint = .zero,
        obscuredTop: CGFloat = 0,
        obscuredBottom: CGFloat = 0
    ) {
        self.contentSize = contentSize
        self.drawableSize = drawableSize
        self.mode = mode
        self.zoom = max(zoom, 1)
        self.pan = pan
        self.obscuredTop = max(obscuredTop, 0)
        self.obscuredBottom = max(obscuredBottom, 0)
    }

    public var isValid: Bool {
        contentSize.width > 0 && contentSize.height > 0 && drawableSize.width > 0 && drawableSize.height > 0
    }

    /// The part of the drawable that is not covered, in drawable pixels.
    public var visibleRect: CGRect {
        let top = obscuredTop, bottom = obscuredBottom
        // Ignore insets that would leave (almost) nothing visible.
        guard drawableSize.height - top - bottom >= drawableSize.height * 0.2 else {
            return CGRect(origin: .zero, size: drawableSize)
        }
        return CGRect(x: 0, y: top, width: drawableSize.width, height: drawableSize.height - top - bottom)
    }

    /// Remote pixels → drawable pixels scale.
    public var scale: CGFloat {
        guard isValid else { return 1 }
        let visible = visibleRect
        let sx = visible.width / contentSize.width
        let sy = visible.height / contentSize.height
        let base: CGFloat = switch mode {
        case .fit: min(sx, sy)
        case .fill: max(sx, sy)
        case .native: 1
        }
        return base * zoom
    }

    /// Maximum pan magnitude per axis that keeps content covering the viewport.
    public var panLimit: CGSize {
        let s = scale
        let visible = visibleRect
        return CGSize(
            width: max((contentSize.width * s - visible.width) / 2, 0),
            height: max((contentSize.height * s - visible.height) / 2, 0)
        )
    }

    public func clamped(pan p: CGPoint) -> CGPoint {
        let limit = panLimit
        return CGPoint(x: min(max(p.x, -limit.width), limit.width), y: min(max(p.y, -limit.height), limit.height))
    }

    /// Where the remote frame is drawn.
    public var contentRect: CGRect {
        guard isValid else { return .zero }
        let s = scale
        let w = contentSize.width * s
        let h = contentSize.height * s
        let p = clamped(pan: pan)
        let visible = visibleRect
        return CGRect(x: visible.midX - w / 2 + p.x, y: visible.midY - h / 2 + p.y, width: w, height: h)
    }

    /// Destination rect in NDC: (left, bottom, right, top).
    public var ndcRect: SIMD4<Float> {
        let r = contentRect
        guard isValid else { return SIMD4(-1, -1, 1, 1) }
        let dw = drawableSize.width, dh = drawableSize.height
        return SIMD4(
            Float(r.minX / dw * 2 - 1),
            Float(1 - r.maxY / dh * 2),
            Float(r.maxX / dw * 2 - 1),
            Float(1 - r.minY / dh * 2)
        )
    }

    /// Whether a drawable point lies on the remote image.
    public func contains(drawablePoint p: CGPoint) -> Bool {
        contentRect.contains(p)
    }

    /// Maps a drawable point to normalized remote coordinates (0…1), clamped to the image edges
    /// so drags that leave the image still track the border.
    public func normalizedPoint(fromDrawable p: CGPoint) -> CGPoint {
        let r = contentRect
        guard r.width > 0, r.height > 0 else { return .zero }
        let x = (p.x - r.minX) / r.width
        let y = (p.y - r.minY) / r.height
        return CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    }

    /// Inverse of `normalizedPoint`.
    public func drawablePoint(fromNormalized n: CGPoint) -> CGPoint {
        let r = contentRect
        return CGPoint(x: r.minX + n.x * r.width, y: r.minY + n.y * r.height)
    }

    /// Bicubic resampling only pays off when magnifying.
    public var prefersBicubic: Bool { scale > 1.05 }
}
