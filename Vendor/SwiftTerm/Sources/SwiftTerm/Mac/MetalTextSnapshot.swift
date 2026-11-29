#if os(macOS)
import AppKit
import CoreText

enum MetalTextSnapshotResult {
    case text(MetalTextSnapshot)
    case fallback
    case rejected
}

/// Main-thread style reuse within a validated capture state. Published packets
/// own their data; appearance, paint, font and geometry changes discard entries.
final class MetalTextCaptureStyles<Key: Hashable> {
    struct Entry {
        let original: [NSAttributedString.Key:Any]
        let frozen: [NSAttributedString.Key:Any]
        let originalComparison: NSDictionary
        let frozenComparison: NSDictionary
    }
    let maximumEntries: Int
    var entries: [Key:Entry] = [:]
    init(maximumEntries: Int = 1024) { self.maximumEntries = max(0,maximumEntries) }
}

/// A value-only row packet. Scalar cells never become Character/String on
/// main. Compound strings are owned copies resolved while the model is main-
/// confined; neither its grapheme table nor payload atoms cross this boundary.
struct MetalTextSnapshot {
    struct Cell {
        let scalar: UInt32
        let column: Int
        let width: Int
        let style: Int
        /// -1 for a scalar; otherwise an index into owned compounds.
        let compound: Int
    }
    struct Style {
        /// Immutable fonts/numbers and concrete main-resolved sRGB paints.
        let attributes: [NSAttributedString.Key:Any]
    }
    let cells: [Cell]
    let compounds: [String]
    let styles: [Style]
    let cellWidth: CGFloat
    let utf16Count: Int
    let estimatedBytes: Int
    let cellBackgrounds: [MetalRenderBackground]
    let uniformBackground: SIMD4<Float>?

    /// The serial renderer constructs one complete shaping context. It does
    /// not shape individual styles or cells, and preserves Foundation's full
    /// effective-attribute boundaries (validated before paint freezing).
    func makeInputs() -> [ViewLineSegmentInput]? {
        guard let first = cells.first else { return [] }
        let (minimumBytes,overflow) = utf16Count.multipliedReportingOverflow(by:2+2*MemoryLayout<Int>.stride)
        guard utf16Count > 0,!overflow,estimatedBytes >= minimumBytes,
              estimatedBytes <= MetalRenderFrame.maximumTextBytes,cells.count <= utf16Count,
              styles.count <= cells.count,cellWidth.isFinite,cellWidth > 0 else { return nil }
        var units: [UInt16] = [],columns: [Int] = [],widths: [Int] = []
        units.reserveCapacity(utf16Count);columns.reserveCapacity(utf16Count);widths.reserveCapacity(utf16Count)
        var spans: [(style:Int,range:NSRange)] = []
        var currentStyle = -1,spanStart = 0
        for cell in cells {
            guard styles.indices.contains(cell.style),cell.column >= 0,cell.width > 0 else { return nil }
            if cell.style != currentStyle {
                if currentStyle >= 0 { spans.append((currentStyle,NSRange(location:spanStart,length:units.count-spanStart))) }
                currentStyle = cell.style;spanStart = units.count
            }
            let start = units.count
            if cell.compound >= 0 {
                guard compounds.indices.contains(cell.compound) else { return nil }
                guard compounds[cell.compound].utf16.count <= utf16Count-units.count else { return nil }
                units.append(contentsOf:compounds[cell.compound].utf16)
            } else if cell.scalar < 0x10000 {
                guard units.count < utf16Count,!(0xD800...0xDFFF).contains(cell.scalar) else { return nil }
                units.append(UInt16(cell.scalar))
            } else {
                guard cell.scalar <= 0x10FFFF,utf16Count-units.count >= 2 else { return nil }
                let value = cell.scalar-0x10000
                units.append(UInt16(0xD800+(value>>10)));units.append(UInt16(0xDC00+(value&0x3FF)))
            }
            let count = units.count-start
            guard count > 0,units.count <= utf16Count else { return nil }
            columns.append(contentsOf:repeatElement(cell.column,count:count))
            widths.append(contentsOf:repeatElement(cell.width,count:count))
        }
        guard units.count == utf16Count,currentStyle >= 0 else { return nil }
        spans.append((currentStyle,NSRange(location:spanStart,length:units.count-spanStart)))
        // Exactly one string and attributed context, without per-cell String
        // or per-span NSAttributedString construction/append on main.
        let text = NSMutableAttributedString(string:String(decoding:units,as:UTF16.self),attributes:styles[spans[0].style].attributes)
        for span in spans.dropFirst() { text.setAttributes(styles[span.style].attributes,range:span.range) }
        return [ViewLineSegmentInput(column:first.column,characterCount:cells.count,
                                     attributedString:text.copy() as! NSAttributedString,
                                     utf16Columns:columns,utf16Widths:widths,cellWidth:cellWidth)]
    }

    /// Shared with capture; the hidden-blink transformation changes only
    /// foreground decoration, leaving background and selection intact.
    static func attributes(_ source: [NSAttributedString.Key:Any],selected: Bool,
                           selectionColor: NSColor,hidden: Bool) -> [NSAttributedString.Key:Any] {
        var result = source
        if selected { result[.selectionBackgroundColor] = selectionColor }
        if hidden {
            result.removeValue(forKey:.underlineStyle)
            result.removeValue(forKey:.strikethroughStyle)
        }
        return result
    }
}
#endif
