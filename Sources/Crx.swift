// Adapted from Search for Mac, Sources/Search/Crx.swift (92ae8df).
// Copyright (c) 2026 Office Commun. Distributed under the MIT license in LICENSE.
import Foundation
import CryptoKit
import Security

enum Crx {
    enum Refused: LocalizedError {
        case notAnID, notCrx, unsignedOrWrong

        var errorDescription: String? {
            switch self {
            case .notAnID: return String(localized: "Paste a Chrome Web Store listing link or its 32-letter extension ID.")
            case .notCrx: return String(localized: "The store didn't return a supported Chrome extension.")
            case .unsignedOrWrong: return String(localized: "The package signature doesn't match this extension. Nothing was installed.")
            }
        }
    }

    static let chromeVersion = "156.0.0.0"

    static func validID(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (97...112).contains($0) }
    }

    /// Only use the listing ID. An arbitrary link, a query parameter or
    /// credentials in front of the store host can't select a different ID.
    static func id(in text: String) -> String? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if validID(input) { return input }
        guard let url = URL(string: input), url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return nil }
        var path = url.path.split(separator: "/")
        switch url.host?.lowercased() {
        case "chromewebstore.google.com": break
        case "chrome.google.com":
            guard path.first == "webstore" else { return nil }
            path.removeFirst()
        default: return nil
        }
        guard path.first == "detail", (2...3).contains(path.count), let id = path.last,
              validID(String(id)) else { return nil }
        return String(id)
    }

    static func downloadURL(for id: String) -> URL {
        var parts = URLComponents(string: "https://clients2.google.com/service/update2/crx")!
        parts.queryItems = [
            URLQueryItem(name: "response", value: "redirect"),
            URLQueryItem(name: "prodversion", value: chromeVersion),
            URLQueryItem(name: "acceptformat", value: "crx3"),
            URLQueryItem(name: "x", value: "id=\(id)&installsource=ondemand&uc"),
        ]
        return parts.url!
    }

    /// CRX3 signs a fixed prefix, the length-prefixed SignedData and the ZIP.
    /// The publisher's key must match the requested ID as well as the signature.
    static func verifiedZip(_ crx: Data, id: String) throws -> Data {
        guard validID(id) else { throw Refused.notAnID }
        return try verify(crx, expectedID: id).zip
    }

    /// A signed file identifies a publisher key, but does not prove that the
    /// file came from the store. The UI keeps those two sources distinct.
    static func verify(_ crx: Data, expectedID: String?) throws -> (id: String, zip: Data) {
        guard crx.count > 12, crx.starts(with: "Cr24".utf8) else { throw Refused.notCrx }
        let bytes = Array(crx.prefix(12))
        let headerSize = Int(le32(bytes, 8))
        guard le32(bytes, 4) == 3, headerSize <= 1_048_576, 12 + headerSize < crx.count else { throw Refused.notCrx }
        let header = protobuf(Array(crx.dropFirst(12).prefix(headerSize)))
        let signed = header.filter { $0.0 == 10000 }
        guard signed.count == 1, let signedHeader = signed.first?.1,
              let crxID = protobuf(signedHeader).first(where: { $0.0 == 1 })?.1,
              crxID.count == 16 else { throw Refused.unsignedOrWrong }
        let id = letters(crxID)
        if let expectedID, expectedID != id { throw Refused.unsignedOrWrong }

        let zip = crx.dropFirst(12 + headerSize)
        var hasher = SHA256()
        hasher.update(data: Data("CRX3 SignedData\0".utf8))
        var length = UInt32(signedHeader.count).littleEndian
        hasher.update(data: Data(bytes: &length, count: 4))
        hasher.update(data: Data(signedHeader))
        hasher.update(data: zip)
        let digest = hasher.finalize()

        for (type, data) in header where type == 2 || type == 3 {
            let proof = protobuf(data)
            guard let key = proof.first(where: { $0.0 == 1 })?.1,
                  let signature = proof.first(where: { $0.0 == 2 })?.1,
                  letters(Array(SHA256.hash(data: Data(key)).prefix(16))) == id else { continue }
            if type == 2, let rsa = rsaKey(key),
               SecKeyVerifySignature(rsa, .rsaSignatureDigestPKCS1v15SHA256,
                                     Data(digest) as CFData, Data(signature) as CFData, nil) {
                return (id, Data(zip))
            }
            if type == 3, let ec = try? P256.Signing.PublicKey(derRepresentation: Data(key)),
               let sig = try? P256.Signing.ECDSASignature(derRepresentation: Data(signature)),
               ec.isValidSignature(sig, for: digest) {
                return (id, Data(zip))
            }
        }
        throw Refused.unsignedOrWrong
    }

    /// Security on iOS imports PKCS#1. Unwrap the SubjectPublicKeyInfo
    /// sequence, RSA algorithm identifier and byte-aligned BIT STRING.
    private static func rsaKey(_ bytes: [UInt8]) -> SecKey? {
        var rest = bytes[...]
        func field(_ tag: UInt8) -> ArraySlice<UInt8>? {
            guard rest.popFirst() == tag, let first = rest.popFirst() else { return nil }
            var length = Int(first)
            if first >= 128 {
                let count = Int(first & 127)
                guard (1...3).contains(count), count <= rest.count else { return nil }
                length = rest.prefix(count).reduce(0) { ($0 << 8) | Int($1) }
                rest = rest.dropFirst(count)
            }
            guard length <= rest.count else { return nil }
            defer { rest = rest.dropFirst(length) }
            return rest.prefix(length)
        }
        guard let sequence = field(0x30), rest.isEmpty else { return nil }
        rest = sequence
        let rsaOID: [UInt8] = [0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01]
        guard let algorithm = field(0x30),
              algorithm.elementsEqual(rsaOID) || algorithm.elementsEqual(rsaOID + [5, 0]),
              let bits = field(0x03), bits.first == 0, bits.count > 1, rest.isEmpty else { return nil }
        let attributes = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        return SecKeyCreateWithData(Data(bits.dropFirst()) as CFData, attributes as CFDictionary, nil)
    }

    private static func le32(_ b: [UInt8], _ at: Int) -> UInt32 {
        UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24
    }

    /// The id's letters: each half-byte is a letter from a (0) to p (15).
    static func letters(_ bytes: [UInt8]) -> String {
        String(bytes.flatMap { [$0 >> 4, $0 & 0x0f] }.map { Character(UnicodeScalar(UInt8(97) + $0)) })
    }

    /// Length-delimited fields only, which is all a CRX header holds.
    private static func protobuf(_ b: [UInt8]) -> [(Int, [UInt8])] {
        var out: [(Int, [UInt8])] = []
        var i = 0
        func varint() -> Int? {
            var value = 0, shift = 0
            while i < b.count {
                let byte = Int(b[i]); i += 1
                value |= (byte & 0x7f) << shift
                if byte & 0x80 == 0 { return value }
                shift += 7
                if shift > 56 { return nil }
            }
            return nil
        }
        while i < b.count {
            guard out.count < 96, let key = varint(), key > 0 else { return [] }
            let field = key >> 3, wire = key & 7
            switch wire {
            case 2:
                // Compared without adding: a nine-byte length reads
                // up to 2^63 - 1, and `i + length` trapped rather than
                // refusing it.
                guard let length = varint(), length <= b.count - i else { return [] }
                out.append((field, Array(b[i..<(i + length)])))
                i += length
            case 0: guard varint() != nil else { return [] }
            case 1: i += 8
            case 5: i += 4
            default: return []
            }
        }
        return i == b.count ? out : []
    }
}
