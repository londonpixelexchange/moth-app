import Foundation

// OSC 66 blocks share their layout across all occupied rows. Keep the extra
// storage off ordinary cells, including those retained in scrollback.
struct SizedText {
    let text: String
    let columns: Range<Int>
    let scale: Int
    let fraction: Double
    let horizontal: Int
    let vertical: Int
    let row: Int
}

extension Terminal {
    func sizedText(_ data: ArraySlice<UInt8>) {
        guard let separator = data.firstIndex(of:59), separator-data.startIndex <= 128 else { return }
        let bytes = data[(separator+1)...]
        guard (1...4096).contains(bytes.count), let text = String(bytes:bytes,encoding:.utf8),
              !text.unicodeScalars.contains(where:{ $0.value < 32 || $0.value == 127 }) else { return }
        var fields = [String:Int]()
        for pair in String(decoding:data[..<separator],as:UTF8.self).split(separator:":") {
            let parts = pair.split(separator:"=",maxSplits:1)
            guard parts.count == 2, let number = Int(parts[1]), (0...15).contains(number) else { return }
            fields[String(parts[0])] = number
        }
        let scale = fields["s"] ?? 1, width = fields["w"] ?? 0
        let n = fields["n"] ?? 0, d = fields["d"] ?? 0
        let h = fields["h"] ?? 0, v = fields["v"] ?? 0
        guard (1...7).contains(scale), width <= 7, h <= 2, v <= 2,
              (n == 0 && d == 0) || (n > 0 && n < d) else { return }
        let fraction = n > 0 ? Double(n)/Double(d) : 1
        let left = marginMode ? buffer.marginLeft : 0
        let right = marginMode ? buffer.marginRight + 1 : cols
        guard scale <= buffer.scrollBottom-buffer.scrollTop+1, buffer.y <= buffer.scrollBottom else { return }

        func place(_ string: String, cells: Int) {
            let span = cells * scale
            guard span <= right-left, let first = string.first else { return }
            while true {
                if buffer.x + span > right {
                    if wraparound {
                        buffer.x = left
                        if buffer.y == buffer.scrollBottom { scroll(isWrapped:true) }
                        else {
                            buffer.y += 1
                            buffer.lines[buffer.yBase+buffer.y].isWrapped = true
                        }
                    } else { buffer.x = right-span }
                }
                let line = buffer.lines[buffer.yBase+buffer.y]
                let target = buffer.x..<(buffer.x+span)
                guard let lower = line.sizedRuns?.first(where:{ $0.row > 0 && $0.columns.overlaps(target) }) else { break }
                if !wraparound && lower.columns.upperBound+span > right { return }
                buffer.x = lower.columns.upperBound
            }
            while buffer.y+scale-1 > buffer.scrollBottom {
                scroll()
                buffer.y -= 1
            }
            let x = buffer.x, y = buffer.y, columns = x..<(x+span)
            let attr = currentAttribute
            for row in 0..<scale {
                let line = buffer.lines[buffer.yBase+y+row]
                buffer.eraseSizedBlocks(row:buffer.yBase+y+row,columns:columns)
                for column in columns {
                    var cell = row == 0 && column == x
                        ? makeCharData(attribute:attr,char:first,size:Int8(span))
                        : CharData(attribute:attr,code:0,size:0)
                    cell.unused = 1
                    line[column] = cell
                }
                let run = SizedText(text:string,columns:columns,scale:scale,fraction:fraction,horizontal:h,vertical:v,row:row)
                if line.sizedRuns == nil { line.sizedRuns = [] }
                line.sizedRuns?.append(run)
            }
            buffer.lastBufferStorage = (buffer.yBase+y,x,cols,rows)
            buffer.x += span
            updateRange(startLine:y,endLine:y+scale-1)
        }
        if width > 0 { place(text,cells:width) }
        else {
            for character in text {
                let wide = character.unicodeScalars.contains { UnicodeUtil.columnWidth(rune:$0) == 2 || $0.value == 0xfe0f }
                place(String(character),cells:wide ? 2 : 1)
            }
        }
    }
}

extension Buffer {
    func eraseSizedBlocks(row: Int, columns: Range<Int>) {
        guard let runs = lines[row].sizedRuns else { return }
        for run in runs where run.columns.overlaps(columns) {
            let first = row-run.row
            for offset in 0..<run.scale where first+offset >= 0 && first+offset < lines.count {
                let line = lines[first+offset]
                if line.sizedRuns?.contains(where:{ $0.row == offset && $0.columns == run.columns }) == true {
                    line.eraseSizedText(in:run.columns)
                }
            }
        }
    }
}

extension BufferLine {
    func eraseSizedText(in range: Range<Int>) {
        guard let runs = sizedRuns, runs.contains(where:{ $0.columns.overlaps(range) }) else { return }
        let remaining = runs.filter { !$0.columns.overlaps(range) }
        sizedRuns = remaining.isEmpty ? nil : remaining
        for run in runs where run.columns.overlaps(range) {
            for column in run.columns where column < count {
                self[column] = CharData(attribute:self[column].attribute)
            }
        }
    }
}
