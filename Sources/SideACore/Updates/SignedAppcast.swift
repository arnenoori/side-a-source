import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif

/// Cryptographic Ed25519 verification matching Sparkle 2's signed-appcast and enclosure formats.
public enum SparkleSignature: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case invalidPublicKey
        case missingSignatureBlock
        case malformedSignatureBlock
        case lengthMismatch(expected: Int, actual: Int)
        case invalidSignatureEncoding
        case signatureInvalid
    }

    private static let marker = Data("<!-- sparkle-signatures:".utf8)
    private static let closing = Data("-->".utf8)

    /// Verifies an Ed25519-signed Sparkle appcast XML document and returns the verified XML payload bytes.
    /// Fails closed on any missing, malformed, truncated, trailing, or invalid signature.
    public static func verifyAppcast(_ data: Data, publicKeyBase64: String) throws(Failure) -> Data {
        guard let keyBytes = Data(base64Encoded: publicKeyBase64),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyBytes) else {
            throw .invalidPublicKey
        }
        guard let markerRange = data.range(of: marker, options: .backwards) else {
            throw .missingSignatureBlock
        }
        let payload = Data(data[..<markerRange.lowerBound])
        let trailerSlice = data[markerRange.upperBound...]
        guard let endRange = trailerSlice.range(of: closing) else {
            throw .malformedSignatureBlock
        }
        // Reject trailing bytes after the signature comment (only ASCII whitespace permitted).
        let afterComment = trailerSlice[endRange.upperBound...]
        if afterComment.contains(where: { !Self.isASCIIWhitespace($0) }) {
            throw .malformedSignatureBlock
        }
        let block = String(decoding: trailerSlice[..<endRange.lowerBound], as: UTF8.self)
        var edSignature: String?
        var declaredLength: Int?
        for rawLine in block.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key == "edSignature" { edSignature = value }
            else if key == "length" { declaredLength = Int(value) }
        }
        guard let edSignature, let declaredLength else {
            throw .malformedSignatureBlock
        }
        guard declaredLength == payload.count else {
            throw .lengthMismatch(expected: declaredLength, actual: payload.count)
        }
        guard let signature = Data(base64Encoded: edSignature), signature.count == 64 else {
            throw .invalidSignatureEncoding
        }
        guard publicKey.isValidSignature(signature, for: payload) else {
            throw .signatureInvalid
        }
        return payload
    }

    /// Verifies an enclosure or delta artifact's raw Ed25519 signature and exact byte length.
    public static func verifyArtifact(_ data: Data, expectedLength: UInt64, signatureBase64: String, publicKeyBase64: String) throws(Failure) {
        guard UInt64(data.count) == expectedLength else {
            throw .lengthMismatch(expected: Int(clamping: expectedLength), actual: data.count)
        }
        guard let keyBytes = Data(base64Encoded: publicKeyBase64),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyBytes) else {
            throw .invalidPublicKey
        }
        guard let signature = Data(base64Encoded: signatureBase64), signature.count == 64 else {
            throw .invalidSignatureEncoding
        }
        guard publicKey.isValidSignature(signature, for: data) else {
            throw .signatureInvalid
        }
    }

    /// Signs a raw XML payload in Sparkle's exact signed-appcast trailer format (used in tests and tooling).
    public static func signAppcast(_ xmlPayload: Data, privateKey: Curve25519.Signing.PrivateKey) throws -> Data {
        let signature = try privateKey.signature(for: xmlPayload).base64EncodedString()
        let trailer = "<!-- sparkle-signatures:\nedSignature: \(signature)\nlength: \(xmlPayload.count)\n-->"
        var signed = xmlPayload
        signed.append(Data(trailer.utf8))
        return signed
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }
}

/// Host capabilities used to evaluate Sparkle appcast item eligibility.
public struct UpdateHostEnvironment: Equatable, Sendable {
    public var installedBuild: String
    public var osVersion: String
    public var isARM64: Bool
    public var allowedChannels: Set<String>
    public var sparkleExecutableSize: UInt64?

    public init(
        installedBuild: String,
        osVersion: String,
        isARM64: Bool,
        allowedChannels: Set<String> = [],
        sparkleExecutableSize: UInt64? = nil
    ) {
        self.installedBuild = installedBuild
        self.osVersion = osVersion
        self.isARM64 = isARM64
        self.allowedChannels = allowedChannels
        self.sparkleExecutableSize = sparkleExecutableSize
    }
}

/// A verified downloadable payload (full archive or binary delta patch).
public struct UpdatePayload: Equatable, Hashable, Codable, Sendable {
    public enum Kind: String, Equatable, Hashable, Codable, Sendable {
        case delta
        case full
    }

    public let kind: Kind
    public let url: URL
    public let length: UInt64
    public let edSignature: String
    public let deltaFrom: String?
    public let deltaFromSparkleExecutableSize: UInt64?
    public let os: String?

    public init(
        kind: Kind,
        url: URL,
        length: UInt64,
        edSignature: String,
        deltaFrom: String? = nil,
        deltaFromSparkleExecutableSize: UInt64? = nil,
        os: String? = nil
    ) {
        self.kind = kind
        self.url = url
        self.length = length
        self.edSignature = edSignature
        self.deltaFrom = deltaFrom
        self.deltaFromSparkleExecutableSize = deltaFromSparkleExecutableSize
        self.os = os
    }
}

/// One parsed release entry from an Ed25519-verified Sparkle appcast.
public struct SignedAppcastItem: Equatable, Hashable, Codable, Sendable {
    public let build: String
    public let version: String
    public let minimumSystemVersion: String?
    public let maximumSystemVersion: String?
    public let minimumUpdateVersion: String?
    public let hardwareRequirements: Set<String>
    public let channel: String?
    public let isCritical: Bool
    public let isInformationalOnly: Bool
    public let releaseNotes: String?
    public let enclosure: UpdatePayload?
    public let deltas: [UpdatePayload]

    public init(
        build: String,
        version: String,
        minimumSystemVersion: String? = nil,
        maximumSystemVersion: String? = nil,
        minimumUpdateVersion: String? = nil,
        hardwareRequirements: Set<String> = [],
        channel: String? = nil,
        isCritical: Bool = false,
        isInformationalOnly: Bool = false,
        releaseNotes: String? = nil,
        enclosure: UpdatePayload? = nil,
        deltas: [UpdatePayload] = []
    ) {
        self.build = build
        self.version = version
        self.minimumSystemVersion = minimumSystemVersion
        self.maximumSystemVersion = maximumSystemVersion
        self.minimumUpdateVersion = minimumUpdateVersion
        self.hardwareRequirements = hardwareRequirements
        self.channel = channel
        self.isCritical = isCritical
        self.isInformationalOnly = isInformationalOnly
        self.releaseNotes = releaseNotes
        self.enclosure = enclosure
        self.deltas = deltas
    }

    /// Selects the minimal valid payload to upgrade `host` to this item:
    /// prefers a signed binary delta matching `installedBuild` (and executable size when declared),
    /// falling back to the primary full enclosure.
    public func bestPayload(for host: UpdateHostEnvironment) -> UpdatePayload? {
        if let delta = deltas.first(where: { candidate in
            guard candidate.deltaFrom == host.installedBuild else { return false }
            if let expected = candidate.deltaFromSparkleExecutableSize,
               let actual = host.sparkleExecutableSize,
               expected != actual {
                return false
            }
            return true
        }) {
            return delta
        }
        return enclosure
    }
}

/// Verified Sparkle appcast feed and eligibility resolver.
public struct SignedAppcast: Equatable, Sendable {
    public let rawSignedData: Data
    public let items: [SignedAppcastItem]

    public init(rawSignedData: Data, items: [SignedAppcastItem]) {
        self.rawSignedData = rawSignedData
        self.items = items
    }

    public enum ParseError: Error, Equatable, Sendable {
        case verification(SparkleSignature.Failure)
        case invalidXML
    }

    #if canImport(Darwin)
    /// Verifies the Ed25519 signature FIRST, then parses the verified XML payload.
    /// Kept Darwin-only so Linux builds (`sidead`) do not pull in `FoundationXML` / `libxml2.so.2`.
    public static func verifyAndParse(_ signedData: Data, publicKeyBase64: String) throws(ParseError) -> SignedAppcast {
        let verifiedXML: Data
        do {
            verifiedXML = try SparkleSignature.verifyAppcast(signedData, publicKeyBase64: publicKeyBase64)
        } catch {
            throw .verification(error)
        }
        let delegate = AppcastXMLDelegate()
        let parser = XMLParser(data: verifiedXML)
        parser.delegate = delegate
        guard parser.parse() else { throw .invalidXML }
        return SignedAppcast(rawSignedData: signedData, items: delegate.items)
    }
    #endif

    /// Numeric dotted-version comparator matching Sparkle's standard comparator (`"14.0.0"` == `"14.0"`).
    public static func compareVersion(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let leftParts = lhs.split(separator: ".")
        let rightParts = rhs.split(separator: ".")
        let leftInts = leftParts.compactMap { Int($0) }
        let rightInts = rightParts.compactMap { Int($0) }
        guard leftInts.count == leftParts.count, rightInts.count == rightParts.count,
              !leftInts.isEmpty, !rightInts.isEmpty else {
            return lhs.compare(rhs, options: .numeric)
        }
        let count = max(leftInts.count, rightInts.count)
        for index in 0..<count {
            let a = index < leftInts.count ? leftInts[index] : 0
            let b = index < rightInts.count ? rightInts[index] : 0
            if a != b { return a < b ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    /// Returns the highest eligible downloadable update newer than `host.installedBuild`,
    /// skipping any build in `blacklistedBuilds`.
    public func bestEligibleUpdate(for host: UpdateHostEnvironment, blacklistedBuilds: Set<String> = []) -> SignedAppcastItem? {
        items
            .filter { isEligible($0, for: host, blacklistedBuilds: blacklistedBuilds) }
            .max { Self.compareVersion($0.build, $1.build) == .orderedAscending }
    }

    /// Whether a verified feed offers a strictly newer eligible build than `stagedBuild`.
    public func supersedes(stagedBuild: String, for host: UpdateHostEnvironment, blacklistedBuilds: Set<String> = []) -> SignedAppcastItem? {
        guard let best = bestEligibleUpdate(for: host, blacklistedBuilds: blacklistedBuilds) else { return nil }
        return Self.compareVersion(best.build, stagedBuild) == .orderedDescending ? best : nil
    }

    private func isEligible(_ item: SignedAppcastItem, for host: UpdateHostEnvironment, blacklistedBuilds: Set<String>) -> Bool {
        guard !item.isInformationalOnly, let enclosure = item.enclosure else { return false }
        if let os = enclosure.os, os.lowercased() != "macos" { return false }
        guard Self.compareVersion(item.build, host.installedBuild) == .orderedDescending else { return false }
        guard !blacklistedBuilds.contains(item.build) else { return false }
        if let channel = item.channel, !channel.isEmpty, !host.allowedChannels.contains(channel) { return false }
        if let minOS = item.minimumSystemVersion, Self.compareVersion(host.osVersion, minOS) == .orderedAscending { return false }
        if let maxOS = item.maximumSystemVersion, Self.compareVersion(host.osVersion, maxOS) == .orderedDescending { return false }
        if let minUpdate = item.minimumUpdateVersion, Self.compareVersion(host.installedBuild, minUpdate) == .orderedAscending { return false }
        if item.hardwareRequirements.contains("arm64"), !host.isARM64 { return false }
        return true
    }
}

#if canImport(Darwin)
private final class AppcastXMLDelegate: NSObject, XMLParserDelegate {
    var items: [SignedAppcastItem] = []

    private var inItem = false
    private var inDeltas = false
    private var currentElement: String?
    private var text = ""

    private var build: String?
    private var shortVersion: String?
    private var minOS: String?
    private var maxOS: String?
    private var minUpdate: String?
    private var hardware: Set<String> = []
    private var channel: String?
    private var isCritical = false
    private var isInformational = false
    private var notes: String?
    private var enclosure: UpdatePayload?
    private var deltas: [UpdatePayload] = []

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if elementName == "item" {
            inItem = true
            inDeltas = false
            build = nil
            shortVersion = nil
            minOS = nil
            maxOS = nil
            minUpdate = nil
            hardware = []
            channel = nil
            isCritical = false
            isInformational = false
            notes = nil
            enclosure = nil
            deltas = []
            return
        }
        guard inItem else { return }
        if elementName == "sparkle:deltas" {
            inDeltas = true
            return
        }
        if elementName == "sparkle:criticalUpdate" {
            isCritical = true
            return
        }
        if elementName == "sparkle:informationalUpdate" {
            isInformational = true
            return
        }
        if elementName == "enclosure" {
            parseEnclosure(attributeDict)
            return
        }
        currentElement = elementName
        text = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inItem, currentElement != nil else { return }
        text.append(string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard inItem, currentElement == "description" else { return }
        text.append(String(decoding: CDATABlock, as: UTF8.self))
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "sparkle:deltas" {
            inDeltas = false
            return
        }
        if elementName == "item" {
            inItem = false
            if let build, !build.isEmpty {
                items.append(SignedAppcastItem(
                    build: build,
                    version: shortVersion ?? build,
                    minimumSystemVersion: minOS,
                    maximumSystemVersion: maxOS,
                    minimumUpdateVersion: minUpdate,
                    hardwareRequirements: hardware,
                    channel: channel,
                    isCritical: isCritical,
                    isInformationalOnly: isInformational || enclosure == nil,
                    releaseNotes: notes,
                    enclosure: enclosure,
                    deltas: deltas
                ))
            }
            return
        }
        guard inItem, currentElement == elementName else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "sparkle:version": if !trimmed.isEmpty { build = trimmed }
        case "sparkle:shortVersionString": if !trimmed.isEmpty { shortVersion = trimmed }
        case "sparkle:minimumSystemVersion": if !trimmed.isEmpty { minOS = trimmed }
        case "sparkle:maximumSystemVersion": if !trimmed.isEmpty { maxOS = trimmed }
        case "sparkle:minimumUpdateVersion": if !trimmed.isEmpty { minUpdate = trimmed }
        case "sparkle:hardwareRequirements":
            hardware.formUnion(trimmed.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
        case "sparkle:channel": if !trimmed.isEmpty { channel = trimmed }
        case "description": if !trimmed.isEmpty { notes = trimmed }
        default: break
        }
        currentElement = nil
        text = ""
    }

    private func parseEnclosure(_ attributes: [String: String]) {
        guard let urlString = attributes["url"], let url = URL(string: urlString),
              Self.isAllowedDownloadURL(url),
              let lengthString = attributes["length"], let length = UInt64(lengthString),
              let signature = attributes["sparkle:edSignature"], !signature.isEmpty else {
            return
        }
        if !inDeltas {
            if let attrBuild = attributes["sparkle:version"], !attrBuild.isEmpty, build == nil { build = attrBuild }
            if let attrShort = attributes["sparkle:shortVersionString"], !attrShort.isEmpty, shortVersion == nil { shortVersion = attrShort }
            enclosure = UpdatePayload(
                kind: .full,
                url: url,
                length: length,
                edSignature: signature,
                os: attributes["sparkle:os"]
            )
        } else if let deltaFrom = attributes["sparkle:deltaFrom"], !deltaFrom.isEmpty {
            deltas.append(UpdatePayload(
                kind: .delta,
                url: url,
                length: length,
                edSignature: signature,
                deltaFrom: deltaFrom,
                deltaFromSparkleExecutableSize: attributes["sparkle:deltaFromSparkleExecutableSize"].flatMap(UInt64.init),
                os: attributes["sparkle:os"]
            ))
        }
    }

    private static func isAllowedDownloadURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        if scheme == "https" { return url.host != nil }
        if scheme == "http" {
            let host = url.host?.lowercased()
            return host == "127.0.0.1" || host == "localhost"
        }
        return false
    }
}
#endif
