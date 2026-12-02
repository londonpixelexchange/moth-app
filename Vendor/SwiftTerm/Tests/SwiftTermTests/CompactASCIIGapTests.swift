import Testing
@testable import SwiftTerm

@Suite(.serialized)
struct CompactASCIIGapTests {
    func same(_ a: [CharData],_ b: [CharData]) -> Bool {
        a.count == b.count && zip(a,b).allSatisfy {
            $0.code == $1.code && $0.width == $1.width && $0.attribute == $1.attribute && $0.payload.code == $1.payload.code && $0.unused == $1.unused
        }
    }

    @Test func positionedWritesMatchDenseCellsIncludingErasedBackingStorage() {
        let attributes: [Attribute] = [.empty,Attribute(fg:.ansi256(code:2),bg:.ansi256(code:4),style:.bold)]
        for blank in attributes {
            for text in attributes {
                for rich in [false,true] {
                    let line = BufferLine(cols:32,fillData:CharData(attribute:blank))
                    var cells = line.getData()
                    if rich {
                        let glyph = CharData(attribute:text,code:0x754c,size:2)
                        line.writeCharacter(glyph,at:0,continuation:blank)
                        cells[0] = glyph;cells[1] = CharData(attribute:blank,code:0,size:0)
                    } else {
                        let bytes = Array("old stale contents".utf8)
                        line.writeASCII(bytes[...],at:0,attribute:text)
                        for (i,b) in bytes.enumerated() { cells[i] = CharData(attribute:text,code:Int32(b),size:1) }
                    }
                    let snapshot = line.snapshot(),snapshotCells = cells
                    line.replaceCells(start:2,end:32,fillData:CharData(attribute:blank))
                    for i in 2..<32 { cells[i] = CharData(attribute:blank) }
                    for (column,string) in [(9,"new"),(20,"tail"),(4,"gap"),(30,"!")] {
                        let reader = line.cellReader()
                        let before = cells
                        let bytes = Array(string.utf8)
                        line.writeASCII(bytes[...],at:column,attribute:blank)
                        for (i,b) in bytes.enumerated() { cells[column+i] = CharData(attribute:blank,code:Int32(b),size:1) }
                        #expect(same(line.getData(),cells))
                        #expect(same((0..<32).map { reader[$0] },before))
                        #expect(same(snapshot.getData(),snapshotCells))
                    }
                }
            }
        }
    }
}
