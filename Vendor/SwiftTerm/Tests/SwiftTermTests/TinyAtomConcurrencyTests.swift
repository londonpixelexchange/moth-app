import Foundation
import Dispatch
import Testing
@testable import SwiftTerm

struct TinyAtomConcurrencyTests {
    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [(TinyAtom,String)] = []
        func append(_ atom: TinyAtom,_ value: String) {
            lock.lock();values.append((atom,value));lock.unlock()
        }
        func snapshot() -> [(TinyAtom,String)] {
            lock.lock();defer { lock.unlock() };return values
        }
    }
    @Test func independentTerminalsCanCreateAndResolvePayloadsConcurrently() {
        let results = Results(),count = 512
        DispatchQueue.concurrentPerform(iterations:count) { index in
            let value = "https://atom.example/\(index)"
            if let atom = TinyAtom.lookup(value:value) { results.append(atom,value) }
        }
        let entries = results.snapshot()
        defer { for (atom,_) in entries { TinyAtom.release(code:atom.code) } }
        #expect(entries.count == count && Set(entries.map { $0.0.code }).count == count)
        for (atom,value) in entries { #expect(atom.target as? String == value) }
    }
}
