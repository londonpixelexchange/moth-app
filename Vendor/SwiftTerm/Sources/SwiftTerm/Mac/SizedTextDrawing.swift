#if os(macOS)
import AppKit
import CoreText

extension TerminalView {
    func drawSizedText(_ runs: [SizedText], line: BufferLine, row: Int, origin: CGPoint, context: CGContext) {
        // Core Text advances the text matrix outside the saved graphics state.
        // Restore it before drawing ordinary glyphs on subsequent rows.
        let matrix = context.textMatrix
        defer { context.textMatrix = matrix }
        let selection = selectedColumnsRange(row:row,cols:terminal.cols)
        for run in runs where run.columns.upperBound <= line.count {
            let cell = line[run.columns.lowerBound]
            guard cell.unused == 1, !cell.attribute.style.contains(.blink) || textBlinkVisible,
                  var attributes = getAttributes(cell.attribute,withUrl:cell.hasPayload) else { continue }
            attributes.removeValue(forKey:.backgroundColor)
            if let selectionInk, selection?.overlaps(run.columns) == true { attributes[.foregroundColor] = selectionInk }
            let text = CTLineCreateWithAttributedString(NSAttributedString(string:run.text,attributes:attributes))
            let width = CGFloat(run.columns.count) * cellDimension.width
            let height = CGFloat(run.scale) * cellDimension.height
            let x = origin.x + CGFloat(run.columns.lowerBound) * cellDimension.width
            let y = origin.y - CGFloat(run.scale-1-run.row) * cellDimension.height
            let size = CGFloat(run.scale) * CGFloat(run.fraction)
            let advance = CGFloat(CTLineGetTypographicBounds(text,nil,nil,nil))
            let scale = min(size,width/max(1,advance))
            let extraX = max(0,width-advance*scale), extraY = height-cellDimension.height*scale
            let dx = run.horizontal == 1 ? extraX : (run.horizontal == 2 ? extraX/2 : 0)
            let dy = run.vertical == 1 ? 0 : (run.vertical == 2 ? extraY/2 : extraY)
            context.saveGState()
            context.clip(to:CGRect(x:x,y:origin.y,width:width,height:cellDimension.height))
            context.translateBy(x:x+dx,y:y+dy)
            context.scaleBy(x:scale,y:scale)
            context.textMatrix = .identity
            context.textPosition = CGPoint(x:0,y:textBaseline)
            CTLineDraw(text,context)
            context.restoreGState()
        }
    }
}
#endif
