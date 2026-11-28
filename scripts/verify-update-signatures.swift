// Copyright (c) 2026 T E Vaughan.
// SPDX-License-Identifier: GPL-3.0-or-later
// Verifies Sparkle's signed-feed format using only the public Ed25519 key.
import Foundation
import CryptoKit
import Darwin

enum VerificationFailure: Error { case invalidKey, unsignedFeed, malformedFeed, badLength, badSignature }

func verify(_ content: Data, signature: Data, key: Data, length: Int) throws {
    guard key.count == 32 else { throw VerificationFailure.invalidKey }
    guard content.count == length else { throw VerificationFailure.badLength }
    guard signature.count == 64,
          try Curve25519.Signing.PublicKey(rawRepresentation:key).isValidSignature(signature,for:content) else {
        throw VerificationFailure.badSignature
    }
}

func verifyFeed(_ data: Data,key: Data) throws {
    let prefix = Data("<!-- sparkle-signatures:\n".utf8),suffix = Data("-->".utf8)
    guard let start = data.range(of:prefix,options:.backwards),
          let end = data.range(of:suffix,in:start.upperBound..<data.endIndex) else { throw VerificationFailure.unsignedFeed }
    guard let header = String(data:data[start.upperBound..<end.lowerBound],encoding:.utf8),
          data[end.upperBound...].allSatisfy({ [9,10,13,32].contains($0) }) else { throw VerificationFailure.malformedFeed }
    var fields: [String:String] = [:]
    for line in header.split(separator:"\n") {
        let parts = line.split(separator:":",maxSplits:1)
        guard parts.count == 2,fields[String(parts[0])] == nil else { throw VerificationFailure.malformedFeed }
        fields[String(parts[0])] = parts[1].trimmingCharacters(in:.whitespaces)
    }
    guard let encoded = fields["edSignature"],let signature = Data(base64Encoded:encoded),
          let textLength = fields["length"],let length = Int(textLength) else { throw VerificationFailure.malformedFeed }
    try verify(Data(data[..<start.lowerBound]),signature:signature,key:key,length:length)
}

do {
    let arguments = Array(CommandLine.arguments.dropFirst())
    if arguments == ["--self-test"] {
        let privateKey = Curve25519.Signing.PrivateKey(),other = Curve25519.Signing.PrivateKey()
        let content = Data("<?xml version=\"1.0\"?><rss><channel><title>Moth</title></channel></rss>\n".utf8)
        let signature = try privateKey.signature(for:content),key = privateKey.publicKey.rawRepresentation
        let block = "<!-- sparkle-signatures:\nedSignature: \(signature.base64EncodedString())\nlength: \(content.count)\n-->\n"
        let feed = content+Data(block.utf8)
        try verifyFeed(feed,key:key)
        try verify(content,signature:signature,key:key,length:content.count)
        var rejected = 0
        let bad: [(Data,Data)] = [(content,key),(feed,other.publicKey.rawRepresentation),
                                 (Data("x".utf8)+feed,key),(feed+Data("unsigned".utf8),key),
                                 (Data((String(data:feed,encoding:.utf8)!.replacingOccurrences(of:"length: \(content.count)",with:"length: 1")).utf8),key)]
        for (input,publicKey) in bad {
            do { try verifyFeed(input,key:publicKey) } catch { rejected += 1 }
        }
        guard rejected == bad.count else { throw VerificationFailure.badSignature }
        print("7/7 update-signature checks passed")
    } else {
        func value(_ option: String) -> String? {
            guard let index = arguments.firstIndex(of:option),index+1 < arguments.count else { return nil }
            return arguments[index+1]
        }
        guard let encoded = value("--public-key"),let key = Data(base64Encoded:encoded) else { throw VerificationFailure.invalidKey }
        if let path = value("--feed") {
            try verifyFeed(Data(contentsOf:URL(fileURLWithPath:path)),key:key)
        } else if let path = value("--archive"),let encodedSignature = value("--signature"),
                  let signature = Data(base64Encoded:encodedSignature),let textLength = value("--length"),let length = Int(textLength) {
            try verify(Data(contentsOf:URL(fileURLWithPath:path),options:.mappedIfSafe),signature:signature,key:key,length:length)
        } else { throw VerificationFailure.malformedFeed }
        print("Update signature verified")
    }
} catch {
    fputs("Update signature verification failed: \(error)\n",stderr)
    exit(1)
}
