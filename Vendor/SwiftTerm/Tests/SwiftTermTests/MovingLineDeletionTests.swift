import Testing
@testable import SwiftTerm

@Suite(.serialized)
struct MovingLineDeletionTests {
    private func identities(_ rows: [BufferLine?]) -> [ObjectIdentifier?] {
        rows.map { $0.map { ObjectIdentifier($0) } }
    }
    @Test func boundedDeletionMatchesSplicesAcrossWrappedAndPartialStorage() {
        for pushes in [8,16,40] {
            let count = min(pushes,16)
            for start in [0,1,count-1] {
                for bottom in Set([start,min(count-1,start+4),count-1]) {
                    let height = bottom-start+1
                    for n in Set([1,min(3,height),height]) {
                        let fast = CircularBufferLineList(maxLength:16),slow = CircularBufferLineList(maxLength:16)
                        for i in 0..<pushes {
                            let line = BufferLine(cols:12,fillData:CharData(attribute:.empty))
                            line.writeASCII(Array("row\(i)".utf8)[...],at:0,attribute:.empty)
                            fast.push(line);slow.push(line)
                        }
                        let captured = fast.getArray(),before = identities(captured)
                        let blanks = (0..<n).map { _ in BufferLine(cols:12,fillData:CharData(attribute:.empty)) }
                        fast.deleteLinesMovingOwnership(start:start,bottom:bottom,blanks:blanks)
                        slow.splice(start:start,deleteCount:n,items:[],change:{ _ in })
                        slow.splice(start:bottom-n+1,deleteCount:0,items:blanks,change:{ _ in })
                        #expect(fast.count == slow.count && fast.getStartIndex() == slow.getStartIndex())
                        #expect(identities(fast.getArray()) == identities(slow.getArray()))
                        #expect(identities(captured) == before)
                    }
                }
            }
        }
    }
    private final class DestructionImage: TerminalImage {
        var pixelWidth = 2,pixelHeight = 2,col = 0
        let onDestruction: () -> Void
        init(_ callback: @escaping () -> Void) { onDestruction = callback }
        deinit { onDestruction() }
    }
    @Test func deletedImagesObserveFullyRestoredStorage() {
        let rows = CircularBufferLineList(maxLength:4)
        for _ in 0..<4 { rows.push(BufferLine(cols:12)) }
        let blanks = [BufferLine(cols:12),BufferLine(cols:12)]
        var destroyed = false
        rows[0].attach(image:DestructionImage {
            destroyed = true
            #expect(rows.count == 4)
            #expect(rows[2] === blanks[0] && rows[3] === blanks[1])
            rows[0].writeASCII(Array("safe".utf8)[...],at:0,attribute:.empty)
        })
        rows.deleteLinesMovingOwnership(start:0,bottom:3,blanks:blanks)
        #expect(destroyed && rows[0][0].code == 115)
    }

    @Test func repeatedWrappedMovesReleaseEveryRetiredRowAndImage() {
        var destroyed = 0,created = 0
        var rows: CircularBufferLineList? = CircularBufferLineList(maxLength:7)
        weak var first: BufferLine?
        func imageRow() -> BufferLine {
            let line = BufferLine(cols:12)
            line.attach(image:DestructionImage { destroyed += 1 })
            created += 1
            return line
        }
        for _ in 0..<21 { rows!.push(imageRow()) }
        #expect(destroyed == created-7)
        first = rows![0]
        for _ in 0..<100 {
            let blanks = (0..<3).map { _ in imageRow() }
            rows!.deleteLinesMovingOwnership(start:0,bottom:6,blanks:blanks)
            #expect(destroyed == created-7)
        }
        #expect(first == nil)
        rows = nil
        #expect(destroyed == created)
    }

}
