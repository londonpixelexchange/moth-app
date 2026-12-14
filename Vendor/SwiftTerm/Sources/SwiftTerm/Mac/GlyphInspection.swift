#if os(macOS)
import AppKit
import CoreText

public struct InspectedGlyph {
    public let font: NSFont
    public let id: CGGlyph
    public let position: CGPoint
    public let advance: CGFloat
    public let box: CGRect
}

public struct InspectedCell {
    public let character: String
    public let column, row, width: Int
    public let span: Range<Int>
    public let font: NSFont
    public let foreground, background: NSColor
    public let style: CharacterStyle
    public let size: CGSize
    public let baseline: CGFloat
    public let glyphs: [InspectedGlyph]
}

extension TerminalView {
    /// Recreate source indices only on demand. Use the prepared renderer's
    /// glyphs, grid-fitted positions and actual fonts for the inspection.
    public func inspectCell(at point: CGPoint? = nil) -> InspectedCell? {
        guard let cellDimension else { return nil }
        let buffer = terminal.displayBuffer
        let hit = point.map { calculateMouseHit(at:$0).grid }
        let row = hit?.row ?? buffer.yBase + buffer.y
        guard row >= 0, row < buffer.lines.count else { return nil }
        let line = buffer.lines[row]
        let columns = min(buffer.cols,line.count)
        guard columns > 0 else { return nil }
        var col = min(hit?.col ?? buffer.x,columns-1)
        guard col >= 0 else { return nil }
        if col > 0 && line[col-1].width == 2 { col -= 1 }
        let cell = line[col], width = max(1,Int(cell.width))
        let visual = bidiLayout(line:line,cols:columns)?.visual(col) ?? col
        let info = buildAttributedString(row:row,line:line,cols:columns)
        var left = visual, right = visual + width
        var glyphs: [InspectedGlyph] = []
        let size = CGSize(width:cellDimension.width,height:cellDimension.height)
        for segment in info.segments where segment.utf16Columns.contains(visual) {
            let shaped = CTLineCreateWithAttributedString(segment.attributedString)
            let runs = (CTLineGetGlyphRuns(shaped) as? [CTRun] ?? []).filter { CTRunGetGlyphCount($0) > 0 }
            for (raw,run) in zip(runs,segment.runs) where CTRunGetGlyphCount(raw) == run.glyphs.count {
                var sources = [CFIndex](repeating:0,count:run.glyphs.count)
                CTRunGetStringIndices(raw,CFRange(),&sources)
                let range = CTRunGetStringRange(raw)
                let boundaries = Set(sources+[range.location+range.length]).sorted()
                let ends = Dictionary(uniqueKeysWithValues:zip(boundaries,boundaries.dropFirst()))
                for (i,start) in sources.enumerated() {
                    guard let end = ends[start], start >= 0, end <= segment.utf16Columns.count else { continue }
                    let indices = start..<end
                    guard indices.contains(where:{ segment.utf16Columns[$0] == visual }) else { continue }
                    for j in indices {
                        left = min(left,segment.utf16Columns[j])
                        right = max(right,segment.utf16Columns[j]+segment.utf16Widths[j])
                    }
                    var id = run.glyphs[i], advance = CGSize.zero
                    let box = CTFontGetBoundingRectsForGlyphs(run.font,.horizontal,&id,nil,1)
                    CTFontGetAdvancesForGlyphs(run.font,.horizontal,&id,&advance,1)
                    glyphs.append(InspectedGlyph(font:run.font,id:id,position:run.positions[i],advance:advance.width,box:box))
                }
            }
        }
        let attrs = getAttributes(cell.attribute,withUrl:false) ?? [:]
        let descent = CTFontGetDescent(fontSet.normal)+CTFontGetLeading(fontSet.normal)
        let baseline = ceil(descent)+floor((size.height-ceil(CTFontGetAscent(fontSet.normal)+descent))/2)
        return InspectedCell(character:cell.code == 0 ? " " : String(terminal.getCharacter(for:cell)),
            column:col,row:row-buffer.yDisp,width:width,span:left..<right,
            font:attrs[.font] as? NSFont ?? fontSet.normal,
            foreground:attrs[.foregroundColor] as? NSColor ?? nativeForegroundColor,
            background:attrs[.backgroundColor] as? NSColor ?? nativeBackgroundColor,
            style:cell.attribute.style,size:size,baseline:baseline,glyphs:glyphs)
    }
}
#endif
