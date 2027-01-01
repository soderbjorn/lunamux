/// Miniature "screenshot" renderer for a terminal screen snapshot — the iOS
/// port of Android's `TerminalThumbnail.kt`.
///
/// ``TerminalThumbnailView`` draws a ``TerminalFrame`` as the terminal's exact
/// coloured cell grid — the server's cols×rows, the session's real wrapping,
/// per-run ANSI colours and the cursor — scaled to *fill the height* with every
/// row, with the columns that do not fit cropped away on the right.
///
/// That fit is parity with the full-screen terminal, not a choice about looks. A
/// phone mirroring a laptop-width session fills its height with the session's
/// rows and pans over the overflowing columns (`MirrorWindow` in
/// `TerminalMirror.swift`); a thumbnail that fitted both axes would squeeze those
/// columns into a thin band of unreadable text. Cropping from the right matches
/// where the mirror's pan starts, so a preview and the terminal it opens show the
/// same window of the session.
///
/// Drawing goes straight to Core Graphics: the grid is laid out at a fixed
/// reference font size and a single context scale maps it into the box. Runs are
/// column-anchored (`startCol × cellWidth`), so grid alignment is exact at run
/// granularity even where glyph advances drift inside a run.
///
/// ``TerminalThumbnail`` is the SwiftUI wrapper the overview and the terminal
/// screen's dive placeholder compose.
///
/// - SeeAlso: `TerminalFrame`
/// - SeeAlso: `MiniTerminalRegistry`
import SwiftUI
import UIKit

/// Reference font size (points) the grid is laid out at before the uniform
/// scale-to-fit. Any value works — metrics and scale cancel out — but a moderate
/// size keeps glyphs crisp after downscaling.
private let thumbReferenceFontSize: CGFloat = 16

/// The exact geometry the live terminal draws its grid at, so a thumbnail can be
/// pinned to it instead of fitting the frame itself.
///
/// Used for the terminal screen's dive placeholder. Both renderings fill the
/// height, but not identically: the live terminal's font is an *integer* point
/// size chosen by `MirrorFit.solveFillHeightFont`, which leaves up to a line of
/// slack that `MirrorFit.centreOffsetY` then centres, while a fitted thumbnail
/// scales continuously and fills the box exactly. The couple of percent between
/// them would show as a shift and a resize at the handoff; pinned, the two are
/// the same pixels.
struct ThumbViewGeometry: Equatable {
    /// The live terminal's applied font size, in points.
    let fontSize: CGFloat
    /// SwiftTerm's cell at that size.
    let cell: CGSize
    /// The grid's vertical offset inside the host (the centring slack).
    let offsetY: CGFloat
    /// The horizontal pan; 0 for a freshly opened terminal, which is the only
    /// time a placeholder is on screen.
    let panX: CGFloat
}

/// Draws a ``TerminalFrame`` into its bounds.
///
/// Render-only: no gestures, no state beyond what it was last handed. Owned by
/// ``TerminalThumbnail``.
final class TerminalThumbnailView: UIView {
    /// The snapshot to draw; `nil` paints ``fallbackBackground`` only (before the
    /// first frame lands after attach).
    var snapshot: TerminalFrame? {
        didSet { if snapshot != oldValue { setNeedsDisplay() } }
    }

    /// Fill colour used until the first frame lands — normally the theme's
    /// background, so the placeholder matches the frame that replaces it.
    var fallbackBackground: UIColor = .black {
        didSet { if snapshot == nil { setNeedsDisplay() } }
    }

    /// When set, draw at exactly this live-terminal geometry instead of fitting
    /// the box. See ``ThumbViewGeometry``.
    var pinnedTo: ThumbViewGeometry? {
        didSet { if pinnedTo != oldValue { setNeedsDisplay() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let box = bounds
        let bg = snapshot.map { UIColor(rgb: $0.defaultBg) } ?? fallbackBackground
        ctx.setFillColor(bg.cgColor)
        ctx.fill(box)
        guard let frame = snapshot, frame.cols > 0, frame.rows > 0, box.height > 0 else { return }

        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: box)

        if let pin = pinnedTo {
            // The live view's own origin: pan and centring slack. SwiftTerm draws
            // row r's cell at r × cellHeight from its frame's top.
            ctx.translateBy(x: -pin.panX, y: pin.offsetY)
            Self.drawFrame(frame, in: ctx, fontSize: pin.fontSize, cell: pin.cell)
        } else {
            let cell = Self.referenceCell
            let gridW = CGFloat(frame.cols) * cell.width
            let gridH = CGFloat(frame.rows) * cell.height
            // Every row, filling the height — the full-screen mirror's own fit.
            let scale = box.height / gridH
            let scaledW = gridW * scale
            // Wider than the box: keep the left edge and crop the overflow, which
            // is the window the mirror's pan opens on. Narrower (a session at this
            // phone's own width): centre it, so the letterbox is symmetric.
            let dx = scaledW <= box.width ? (box.width - scaledW) / 2 : 0
            ctx.translateBy(x: dx, y: 0)
            ctx.scaleBy(x: scale, y: scale)
            Self.drawFrame(frame, in: ctx, fontSize: thumbReferenceFontSize, cell: cell)
        }
    }

    /// The reference cell, measured once with the same arithmetic SwiftTerm uses.
    private static let referenceCell = SwiftTermCellMetrics.cellDimension(fontSize: thumbReferenceFontSize)

    /// Per-size font cache; the pinned path draws at whatever size the live view
    /// uses, the fitted path always at the reference size.
    private static var fonts: [CGFloat: UIFont] = [:]

    /// The terminal face at `size`, cached.
    private static func font(_ size: CGFloat) -> UIFont {
        if let font = fonts[size] { return font }
        let font = TerminalFont.uiFont(size: size)
        fonts[size] = font
        return font
    }

    /// Paint `frame` in cell units (the caller has applied the fit or pin
    /// transform): non-default background rects, the cursor block, then glyph
    /// runs.
    ///
    /// - Parameters:
    ///   - frame: the snapshot to paint.
    ///   - ctx: the transformed context.
    ///   - fontSize: the font size the cell was measured at.
    ///   - cell: one cell's size in the context's current units.
    private static func drawFrame(_ frame: TerminalFrame, in ctx: CGContext, fontSize: CGFloat, cell: CGSize) {
        // Background rects first, only where a run's bg differs from the default
        // (the box fill already painted the default everywhere).
        for (rowIndex, runs) in frame.lines.enumerated() {
            let top = CGFloat(rowIndex) * cell.height
            for run in runs where run.bg != frame.defaultBg {
                ctx.setFillColor(UIColor(rgb: run.bg).cgColor)
                ctx.fill(CGRect(
                    x: CGFloat(run.startCol) * cell.width, y: top,
                    width: CGFloat(run.widthCols) * cell.width, height: cell.height
                ))
            }
        }

        // Cursor block under the text, like a block cursor. Splitting a run to
        // invert the one glyph inside it is not worth it at thumbnail scale.
        if frame.cursorRow >= 0, frame.cursorRow < frame.rows {
            ctx.setFillColor(UIColor(rgb: frame.cursorColor).cgColor)
            ctx.fill(CGRect(
                x: CGFloat(frame.cursorCol) * cell.width, y: CGFloat(frame.cursorRow) * cell.height,
                width: cell.width, height: cell.height
            ))
        }

        // Glyph runs, column-anchored so grid alignment survives advance drift.
        // UIKit text drawing needs the context pushed as current.
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }
        let font = font(fontSize)
        for (rowIndex, runs) in frame.lines.enumerated() {
            let top = CGFloat(rowIndex) * cell.height
            for run in runs where !run.text.isEmpty {
                let fg = UIColor(rgb: run.fg)
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: font,
                    .foregroundColor: fg,
                ]
                if run.bold {
                    // Fake bold, like Android's: a negative stroke width fills
                    // and outlines, thickening the regular face.
                    attrs[.strokeWidth] = -3.0
                    attrs[.strokeColor] = fg
                }
                if run.italic { attrs[.obliqueness] = 0.2 }
                if run.underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                if run.strikethrough { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                NSAttributedString(string: run.text, attributes: attrs)
                    .draw(at: CGPoint(x: CGFloat(run.startCol) * cell.width, y: top))
            }
        }
    }
}

/// SwiftUI host for ``TerminalThumbnailView``.
///
/// Composed by the overview's `MiniTerminalPane` (fitted) and by
/// `TerminalScreen`'s dive placeholder (pinned to the live view's geometry).
struct TerminalThumbnail: UIViewRepresentable {
    /// The snapshot to draw, or `nil` before one exists.
    let frame: TerminalFrame?
    /// Fill used until the first frame lands.
    let fallbackBackground: Color
    /// Pin to a live terminal's geometry instead of fitting; see
    /// ``ThumbViewGeometry``.
    var pinnedTo: ThumbViewGeometry? = nil

    func makeUIView(context: Context) -> TerminalThumbnailView {
        TerminalThumbnailView(frame: .zero)
    }

    func updateUIView(_ view: TerminalThumbnailView, context: Context) {
        view.fallbackBackground = UIColor(fallbackBackground)
        view.pinnedTo = pinnedTo
        view.snapshot = frame
    }
}

extension UIColor {
    /// An opaque colour from `0xRRGGBB`.
    ///
    /// - Parameter rgb: the packed colour, as ``TerminalFrame`` stores it.
    convenience init(rgb: UInt32) {
        self.init(
            red: CGFloat((rgb >> 16) & 0xFF) / 255.0,
            green: CGFloat((rgb >> 8) & 0xFF) / 255.0,
            blue: CGFloat(rgb & 0xFF) / 255.0,
            alpha: 1
        )
    }
}
