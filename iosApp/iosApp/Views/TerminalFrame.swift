/// Immutable, style-resolved snapshot of a live terminal screen, plus the
/// extraction that produces one from a SwiftTerm `Terminal` — the iOS port of
/// Android's `TerminalFrame.kt`.
///
/// A ``TerminalFrame`` is what a terminal thumbnail draws: the current screen
/// (never scrollback) as rows of same-style runs whose colours are already
/// resolved to RGB — palette lookups, bright-bold, inverse video and dim are
/// applied here, at snapshot time, so the renderer (``TerminalThumbnailView``)
/// is a dumb painter. Snapshots are value types and safe to hold anywhere; the
/// live emulator is only touched inside ``snapshotFrame(_:palette:cursorVisible:revision:)``,
/// which must run on the thread that feeds it (the main thread, for both the
/// overview's ``MiniTerminalRegistry`` and the full-screen terminal).
///
/// The run rules follow Android's (and the server's `GridSerializer.rowRuns`):
/// split when the cell attribute changes, keep wide glyphs and grapheme clusters
/// whole, and trim trailing default-styled blanks. The colour resolution is a
/// port of SwiftTerm's own `AppleTerminalView.getAttributes` / `mapColor`,
/// because SwiftTerm is a remote package whose renderer cannot be called
/// without a view — and a thumbnail that resolved colours differently from the
/// live terminal would visibly shift when the dive placeholder hands over.
///
/// The one thing SwiftTerm keeps private is the terminal's live 256-colour
/// table, so ``ThumbPalette`` rebuilds it the way SwiftTerm does by default
/// (its stock 16 colours, then the `.base16Lab` cube derived from the theme's
/// foreground and background). A program that rewrites palette entries with
/// OSC 4 therefore previews with the stock entry; Lunamux never installs a
/// palette of its own, so nothing else differs.
///
/// - SeeAlso: `MiniTerminalRegistry`
/// - SeeAlso: `TerminalThumbnailView`
import Foundation
import UIKit
import SwiftTerm
import Client

// MARK: - Model

/// A run of consecutive same-style cells within one screen row.
///
/// Produced by ``snapshotFrame(_:palette:cursorVisible:revision:)``; drawn by
/// ``TerminalThumbnailView``. Colours are fully resolved — no palette index
/// survives past extraction.
struct ThumbRun {
    /// 0-based grid column the run starts at. Background rects and text are
    /// both anchored here, so grid alignment survives any glyph-advance drift
    /// inside the run.
    let startCol: Int
    /// Number of grid cells the run covers (wide glyphs count their real width).
    let widthCols: Int
    /// The run's characters; empty for an SGR-invisible run, whose background
    /// still paints.
    let text: String
    /// Resolved `0xRRGGBB` foreground (bright-bold, inverse and dim applied).
    let fg: UInt32
    /// Resolved `0xRRGGBB` background (inverse applied).
    let bg: UInt32
    let bold: Bool
    let underline: Bool
    let italic: Bool
    let strikethrough: Bool
}

/// One immutable snapshot of a live terminal screen — the current buffer only,
/// so for an alt-screen TUI it is the alt screen, which is exactly what the
/// session looks like.
///
/// Equality is by ``revision`` and grid size: two frames from one session's
/// publisher never share a revision, so the stamp stands in for the content.
/// Valid only within one publisher's stream — never compare frames across
/// sessions or registry generations.
struct TerminalFrame: Equatable {
    /// The grid width the frame was captured at (the server's PTY width — a
    /// thumbnail never votes its own).
    let cols: Int
    /// The grid height the frame was captured at.
    let rows: Int
    /// Resolved `0xRRGGBB` default background; fills the letterbox and every
    /// cell no run covers.
    let defaultBg: UInt32
    /// Exactly ``rows`` entries; each row's runs ordered by start column with
    /// trailing default-styled blanks trimmed (an empty array is a blank row).
    let lines: [[ThumbRun]]
    /// Cursor row, or -1 when the cursor is hidden (DECTCEM).
    let cursorRow: Int
    /// Cursor column (meaningless when ``cursorRow`` is -1).
    let cursorCol: Int
    /// Resolved `0xRRGGBB` cursor colour.
    let cursorColor: UInt32
    /// Monotonic per-publisher counter.
    let revision: Int

    /// Cheap equality via the revision stamp; see the type's note.
    ///
    /// - Parameters:
    ///   - lhs: one frame.
    ///   - rhs: the other.
    /// - Returns: true when both carry the same revision and grid size.
    static func == (lhs: TerminalFrame, rhs: TerminalFrame) -> Bool {
        lhs.revision == rhs.revision && lhs.cols == rhs.cols && lhs.rows == rhs.rows
    }
}

// MARK: - Palette

/// The colours a snapshot resolves against: the theme's three default slots and
/// the 256-entry ANSI table SwiftTerm would derive from them.
///
/// Built from the active `ResolvedTheme` — the same `text`/`bg` tokens the
/// full-screen terminal installs as its native colours, and `accent` for the
/// cursor, matching Android's `applyDefaultColors`. Cached per theme so the LAB
/// cube is computed once, not per snapshot.
final class ThumbPalette {
    /// Default foreground, `0xRRGGBB`.
    let fg: UInt32
    /// Default background, `0xRRGGBB`.
    let bg: UInt32
    /// Cursor colour, `0xRRGGBB`.
    let cursor: UInt32
    /// The 256-colour table, `0xRRGGBB` per index.
    let ansi: [UInt32]

    /// - Parameters:
    ///   - fg: default foreground.
    ///   - bg: default background.
    ///   - cursor: cursor colour.
    init(fg: UInt32, bg: UInt32, cursor: UInt32) {
        self.fg = fg
        self.bg = bg
        self.cursor = cursor
        self.ansi = ThumbPalette.base16Lab(fg: fg, bg: bg)
    }

    /// The palette for the theme currently in force, or the app default theme
    /// before the first fetch.
    ///
    /// Called by ``MiniTerminalRegistry`` before each publish and by
    /// `TerminalCoordinator` when it snapshots on the way out. Memoised on the
    /// three slot values, so calling it per snapshot costs a theme resolve and
    /// three comparisons.
    ///
    /// - Returns: the palette for the active theme slot.
    static func current() -> ThumbPalette {
        let theme = Palette.settings ?? Palette.resolved(
            isDark: UITraitCollection.current.userInterfaceStyle == .dark
        )
        let fg = rgb(theme.text)
        let bg = rgb(theme.bg)
        let cursor = rgb(theme.accent)
        if let cached, cached.fg == fg, cached.bg == bg, cached.cursor == cursor {
            return cached
        }
        let fresh = ThumbPalette(fg: fg, bg: bg, cursor: cursor)
        cached = fresh
        return fresh
    }

    /// The last palette built by ``current()``. Main-thread only.
    private static var cached: ThumbPalette?

    /// The low 24 bits of a Kotlin ARGB long.
    ///
    /// - Parameter argb: a theme token, `0xAARRGGBB` as a signed 64-bit value.
    /// - Returns: `0xRRGGBB`.
    static func rgb(_ argb: Int64) -> UInt32 {
        UInt32(truncatingIfNeeded: argb) & 0xFF_FFFF
    }

    /// SwiftTerm's stock 16 colours (`Color.defaultInstalledColors`), which it
    /// keeps internal.
    private static let installed: [UInt32] = [
        0x000000, 0x990001, 0x00A603, 0x999900, 0x0300B2, 0xB200B2, 0x00A5B2, 0xBFBFBF,
        0x8A898A, 0xE50001, 0x00D800, 0xE5E500, 0x0700FE, 0xE500E5, 0x00E5E5, 0xE5E5E5,
    ]

    /// SwiftTerm's default 256-colour table: the 16 installed colours, a 6×6×6
    /// cube interpolated in LAB between the background, the base colours and the
    /// foreground, and a background-to-foreground grey ramp. A line-for-line
    /// port of `Color.generateBase16LabPalette`, the strategy
    /// `TerminalOptions.default` selects.
    ///
    /// - Parameters:
    ///   - fg: the terminal's foreground.
    ///   - bg: the terminal's background.
    /// - Returns: 256 entries.
    private static func base16Lab(fg: UInt32, bg: UInt32) -> [UInt32] {
        let base8 = installed.prefix(8).map(Lab.init(rgb:))
        let bgLab = Lab(rgb: bg)
        let fgLab = Lab(rgb: fg)
        var palette = installed
        palette.reserveCapacity(256)
        for r in 0..<6 {
            let tr = Double(r) / 5.0
            let c0 = Lab.lerp(tr, bgLab, base8[1])
            let c1 = Lab.lerp(tr, base8[2], base8[3])
            let c2 = Lab.lerp(tr, base8[4], base8[5])
            let c3 = Lab.lerp(tr, base8[6], fgLab)
            for g in 0..<6 {
                let tg = Double(g) / 5.0
                let c4 = Lab.lerp(tg, c0, c1)
                let c5 = Lab.lerp(tg, c2, c3)
                for b in 0..<6 {
                    palette.append(Lab.lerp(Double(b) / 5.0, c4, c5).rgb)
                }
            }
        }
        for i in 0..<24 {
            palette.append(Lab.lerp(Double(i + 1) / 25.0, bgLab, fgLab).rgb)
        }
        return palette
    }

    /// CIE LAB, with SwiftTerm's exact conversions (D65, sRGB companding).
    private struct Lab {
        let l: Double
        let a: Double
        let b: Double

        init(l: Double, a: Double, b: Double) {
            self.l = l
            self.a = a
            self.b = b
        }

        /// - Parameter rgb: `0xRRGGBB`.
        init(rgb: UInt32) {
            func linear(_ c: UInt32) -> Double {
                let v = Double(c) / 255.0
                return v > 0.04045 ? pow((v + 0.055) / 1.055, 2.4) : v / 12.92
            }
            let r = linear((rgb >> 16) & 0xFF)
            let g = linear((rgb >> 8) & 0xFF)
            let b = linear(rgb & 0xFF)
            var x = (r * 0.4124564 + g * 0.3575761 + b * 0.1804375) / 0.95047
            var y = r * 0.2126729 + g * 0.7151522 + b * 0.0721750
            var z = (r * 0.0193339 + g * 0.1191920 + b * 0.9503041) / 1.08883
            x = x > 0.008856 ? pow(x, 1.0 / 3.0) : 7.787 * x + 16.0 / 116.0
            y = y > 0.008856 ? pow(y, 1.0 / 3.0) : 7.787 * y + 16.0 / 116.0
            z = z > 0.008856 ? pow(z, 1.0 / 3.0) : 7.787 * z + 16.0 / 116.0
            self.init(l: 116.0 * y - 16.0, a: 500.0 * (x - y), b: 200.0 * (y - z))
        }

        /// Back to `0xRRGGBB`.
        var rgb: UInt32 {
            let y = (l + 16.0) / 116.0
            let x = a / 500.0 + y
            let z = y - b / 200.0
            let x3 = x * x * x, y3 = y * y * y, z3 = z * z * z
            let xf = (x3 > 0.008856 ? x3 : (x - 16.0 / 116.0) / 7.787) * 0.95047
            let yf = y3 > 0.008856 ? y3 : (y - 16.0 / 116.0) / 7.787
            let zf = (z3 > 0.008856 ? z3 : (z - 16.0 / 116.0) / 7.787) * 1.08883
            func gamma(_ v: Double) -> UInt32 {
                let c = v > 0.0031308 ? 1.055 * pow(v, 1.0 / 2.4) - 0.055 : 12.92 * v
                return UInt32(max(0.0, min(1.0, c)) * 255.0 + 0.5)
            }
            let r = gamma(xf * 3.2404542 - yf * 1.5371385 - zf * 0.4985314)
            let g = gamma(-xf * 0.9692660 + yf * 1.8760108 + zf * 0.0415560)
            let b = gamma(xf * 0.0556434 - yf * 0.2040259 + zf * 1.0572252)
            return (r << 16) | (g << 8) | b
        }

        static func lerp(_ t: Double, _ from: Lab, _ to: Lab) -> Lab {
            Lab(l: from.l + t * (to.l - from.l), a: from.a + t * (to.a - from.a), b: from.b + t * (to.b - from.b))
        }
    }
}

// MARK: - Extraction

/// Snapshot `terminal`'s visible screen into an immutable ``TerminalFrame``.
///
/// Must be called on the thread that feeds `terminal`. Called by
/// ``MiniTerminalRegistry``'s throttled publisher and by `TerminalCoordinator`
/// as the user leaves a terminal (so the overview's card shows the screen they
/// were just looking at).
///
/// - Parameters:
///   - terminal: the emulator to read.
///   - palette: the colours to resolve against.
///   - cursorVisible: whether the program has the cursor shown. SwiftTerm keeps
///     DECTCEM private, so the caller tracks it (see `HeadlessTerminalDelegate`).
///   - revision: the stamp for the produced frame.
/// - Returns: the resolved snapshot. Rows the buffer cannot supply degrade to
///   blank rather than trapping — a read-only observer must never take the
///   preview down.
func snapshotFrame(
    _ terminal: SwiftTerm.Terminal,
    palette: ThumbPalette,
    cursorVisible: Bool,
    revision: Int
) -> TerminalFrame {
    let rows = terminal.rows
    let cols = terminal.cols
    var lines: [[ThumbRun]] = []
    lines.reserveCapacity(rows)
    for y in 0..<rows {
        if let line = terminal.getLine(row: y) {
            lines.append(rowRuns(line, cols: cols, terminal: terminal, palette: palette))
        } else {
            lines.append([])
        }
    }
    let cursor = terminal.getCursorLocation()
    return TerminalFrame(
        cols: cols,
        rows: rows,
        defaultBg: palette.bg,
        lines: lines,
        cursorRow: cursorVisible && cursor.y < rows ? cursor.y : -1,
        cursorCol: min(cursor.x, max(0, cols - 1)),
        cursorColor: palette.cursor,
        revision: revision
    )
}

/// Convert one buffer line into resolved runs in a single left-to-right pass:
/// split when the attribute changes, and emit each run only up to its last
/// content cell so trailing default-styled blanks are dropped. A styled
/// trailing space — a coloured status bar, say — is content.
///
/// - Parameters:
///   - line: the buffer line to read.
///   - cols: the terminal width, clamped to what the line actually holds.
///   - terminal: the owner, for grapheme-cluster lookup.
///   - palette: the colours to resolve against.
/// - Returns: the row's runs, empty for a blank row.
private func rowRuns(
    _ line: BufferLine,
    cols: Int,
    terminal: SwiftTerm.Terminal,
    palette: ThumbPalette
) -> [ThumbRun] {
    let width = min(cols, line.count)
    guard width > 0 else { return [] }
    var runs: [ThumbRun] = []
    var text = ""
    var runAttr = line[0].attribute
    var runIsDefault = isDefaultAttribute(runAttr)
    var runStartCol = 0
    // The current run's last content cell: its exclusive end column and the
    // matching prefix of `text`. Both stay 0 for an all-blank run, which is
    // then never emitted.
    var contentEndCol = 0
    var contentText = ""
    var col = 0
    while col < width {
        let cell = line[col]
        let cellWidth = max(1, Int(cell.width))
        if cell.attribute != runAttr {
            if !contentText.isEmpty {
                runs.append(resolveRun(
                    startCol: runStartCol, widthCols: contentEndCol - runStartCol,
                    text: contentText, attribute: runAttr, palette: palette
                ))
            }
            text = ""
            contentText = ""
            contentEndCol = 0
            runStartCol = col
            runAttr = cell.attribute
            runIsDefault = isDefaultAttribute(runAttr)
        }
        // A never-written cell holds code 0 (NUL); it renders as a space.
        let raw = terminal.getCharacter(for: cell)
        let isBlank = raw == "\u{0}"
        let ch: Character = isBlank ? " " : raw
        text.append(ch)
        col += cellWidth
        if !(isBlank || ch == " ") || !runIsDefault {
            contentEndCol = col
            contentText = text
        }
    }
    if !contentText.isEmpty {
        runs.append(resolveRun(
            startCol: runStartCol, widthCols: contentEndCol - runStartCol,
            text: contentText, attribute: runAttr, palette: palette
        ))
    }
    return runs
}

/// Whether `attribute` is the untouched default (default colours, no style).
private func isDefaultAttribute(_ attribute: Attribute) -> Bool {
    attribute.fg == .defaultColor && attribute.bg == .defaultColor && attribute.style.isEmpty
}

/// Resolve one run's attribute into final colours. A port of SwiftTerm's
/// `getAttributes` + `mapColor`: inverse swaps fg/bg (a default end becoming
/// the *inverted* default), bold promotes the first seven ANSI colours to their
/// bright variants (`ansi < 7`, SwiftTerm's own bound), and dim blends the
/// foreground halfway to the background.
///
/// - Parameters:
///   - startCol: grid column the run starts at.
///   - widthCols: grid cells the run covers.
///   - text: the run's characters.
///   - attribute: the attribute shared by every cell in the run.
///   - palette: the colours to resolve against.
/// - Returns: the resolved run.
private func resolveRun(
    startCol: Int,
    widthCols: Int,
    text: String,
    attribute: Attribute,
    palette: ThumbPalette
) -> ThumbRun {
    let style = attribute.style
    var fg = attribute.fg
    var bg = attribute.bg
    if style.contains(.inverse) {
        swap(&fg, &bg)
        if fg == .defaultColor { fg = .defaultInvertedColor }
        if bg == .defaultColor { bg = .defaultInvertedColor }
    }
    let bold = style.contains(.bold)
    var fgRGB = mapColor(fg, isFg: true, isBold: bold, palette: palette)
    let bgRGB = mapColor(bg, isFg: false, isBold: false, palette: palette)
    if style.contains(.dim) {
        fgRGB = blendHalf(fgRGB, bgRGB)
    }
    return ThumbRun(
        startCol: startCol,
        widthCols: widthCols,
        text: style.contains(.invisible) ? "" : text,
        fg: fgRGB,
        bg: bgRGB,
        bold: bold,
        underline: style.contains(.underline),
        italic: style.contains(.italic),
        strikethrough: style.contains(.crossedOut)
    )
}

/// SwiftTerm's `mapColor`, against ``ThumbPalette``.
private func mapColor(_ color: Attribute.Color, isFg: Bool, isBold: Bool, palette: ThumbPalette) -> UInt32 {
    switch color {
    case .defaultColor:
        return isFg ? palette.fg : palette.bg
    case .defaultInvertedColor:
        return (isFg ? palette.fg : palette.bg) ^ 0xFF_FFFF
    case .ansi256(let code):
        let index = code < 7 ? Int(code) + (isBold ? 8 : 0) : Int(code)
        return palette.ansi[index]
    case .trueColor(let r, let g, let b):
        return (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
    }
}

/// The per-channel midpoint of two colours (SwiftTerm's `dimmedColor`).
private func blendHalf(_ a: UInt32, _ b: UInt32) -> UInt32 {
    func ch(_ v: UInt32, _ shift: UInt32) -> UInt32 { (v >> shift) & 0xFF }
    let r = (ch(a, 16) + ch(b, 16)) / 2
    let g = (ch(a, 8) + ch(b, 8)) / 2
    let bl = (ch(a, 0) + ch(b, 0)) / 2
    return (r << 16) | (g << 8) | bl
}
