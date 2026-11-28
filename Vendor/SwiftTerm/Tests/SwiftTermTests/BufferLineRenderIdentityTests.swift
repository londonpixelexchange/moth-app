#if os(macOS)
import Foundation
import Testing
@testable import SwiftTerm

@MainActor
@Suite(.serialized)
struct BufferLineRenderIdentityTests {
    @Test func identitiesAreLazyAndFollowFirstCaptureAcrossCaptureInstances() {
        let firstCreated = BufferLine(cols:4),secondCreated = BufferLine(cols:4)
        let snapshot = firstCreated.snapshot()
        firstCreated[0] = CharData(attribute:.empty,code:65)
        firstCreated.resize(cols:6,fillData:.Null)
        firstCreated.clear(with:.empty)
        #expect(firstCreated.renderIdentity == 0 && secondCreated.renderIdentity == 0)
        #expect(snapshot.renderIdentity == 0)
        let capture = MetalRenderFrameCapture(),other = MetalRenderFrameCapture()
        let revision = firstCreated.renderRevision
        let secondID = capture.identity(for:secondCreated)
        let firstID = other.identity(for:firstCreated)
        #expect(secondID > 0 && firstID > secondID)
        #expect(capture.identity(for:firstCreated) == firstID)
        #expect(other.identity(for:secondCreated) == secondID)
        #expect(firstCreated.renderRevision == revision)
    }

    @Test func copiedObjectsGetFreshIdentitiesButCopyingCellsRetainsDestinationIdentity() {
        let capture = MetalRenderFrameCapture(),source = BufferLine(cols:4)
        source[0] = CharData(attribute:.empty,code:65)
        source.isWrapped = true
        let sourceID = capture.identity(for:source)
        let copy = BufferLine(from:source)
        #expect(copy.renderIdentity == 0)
        #expect(copy[0].code == source[0].code && copy[0].attribute == source[0].attribute && copy.isWrapped == source.isWrapped)
        let copyID = capture.identity(for:copy)
        #expect(copyID > sourceID)

        let destination = BufferLine(cols:4),destinationID = capture.identity(for:destination)
        let revision = destination.renderRevision
        destination.copyFrom(line:source)
        #expect(capture.identity(for:destination) == destinationID)
        #expect(destination.renderRevision > revision && destination[0].code == source[0].code && destination[0].attribute == source[0].attribute)
        source[1] = CharData(attribute:.empty,code:66)
        destination.copyFrom(source,srcCol:1,dstCol:2,len:1)
        #expect(capture.identity(for:destination) == destinationID)
        #expect(destination[2].code == source[1].code && destination[2].attribute == source[1].attribute)
        #expect(capture.identity(for:source) == sourceID && capture.identity(for:copy) == copyID)
    }

    @Test func cachedAndReplacedSnapshotsKeepDistinctOwnedIdentitiesAndContents() {
        let capture = MetalRenderFrameCapture(),source = BufferLine(cols:4)
        source[0] = CharData(attribute:.empty,code:65)
        let sourceID = capture.identity(for:source),old = source.snapshot()
        #expect(old.renderIdentity == 0)
        let oldID = capture.identity(for:old)
        #expect(oldID > sourceID)
        #expect(source.snapshot() === old)
        #expect(capture.identity(for:source.snapshot()) == oldID)
        source[0] = CharData(attribute:.empty,code:66)
        let replacement = source.snapshot()
        #expect(replacement !== old && replacement.renderIdentity == 0)
        let nextID = capture.identity(for:replacement)
        #expect(nextID > oldID && capture.identity(for:source) == sourceID)
        #expect(old[0].code == 65 && replacement[0].code == 66)
        source.isWrapped = true
        let rewrapped = source.snapshot()
        #expect(rewrapped !== replacement && rewrapped.renderIdentity == 0)
        #expect(capture.identity(for:rewrapped) > nextID)
        #expect(capture.identity(for:replacement) == nextID)
    }

    @Test func circularRecycleKeepsObjectIdentityWhileRevisionAndContentsChange() {
        let capture = MetalRenderFrameCapture(),row = BufferLine(cols:4)
        row[0] = CharData(attribute:.empty,code:65)
        let ring = CircularBufferLineList(maxLength:1)
        ring.push(row)
        let identity = capture.identity(for:row),revision = row.renderRevision
        let frozen = row.snapshot(),snapshotID = capture.identity(for:frozen)
        ring.recycle(attribute:.empty,isWrapped:true)
        #expect(ring[0] === row && capture.identity(for:ring[0]) == identity)
        #expect(row.renderRevision > revision && row[0].code == 0 && row.isWrapped)
        #expect(frozen[0].code == 65 && capture.identity(for:frozen) == snapshotID)

        let uncaptured = BufferLine(cols:4),otherRing = CircularBufferLineList(maxLength:1)
        otherRing.push(uncaptured)
        otherRing.recycle(attribute:.empty)
        #expect(uncaptured.renderIdentity == 0)
        #expect(capture.identity(for:uncaptured) > snapshotID)
    }
}
#endif
