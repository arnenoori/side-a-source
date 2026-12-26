import Foundation
import SideAProtocol

/// What a paired device is, from the model it sent at pairing ("iPhone18,1"). An iOS app gets that identifier and no
/// name: `UIDevice.name` is "iPhone" on every iPhone without Apple's entitlement.
public struct DeviceModel: Hashable, Sendable {
    public enum Kind: Sendable { case phone, tablet, computer }

    public let kind: Kind
    /// "iPhone 17 Pro"; just "iPhone" or "iPad" for one newer than the table.
    public let name: String

    public init(_ identifier: String) {
        if identifier.hasPrefix("iPad") {
            kind = .tablet
            name = Self.names[identifier] ?? "iPad"
        } else if identifier.hasPrefix("Mac") || identifier == "Computer" {
            kind = .computer
            name = identifier
        } else {
            kind = .phone
            name = Self.names[identifier] ?? "iPhone"
        }
    }

    private static let names: [String: String] = Dictionary(uniqueKeysWithValues: released.flatMap { name, identifiers in
        identifiers.split(separator: " ").map { (String($0), name) }
    })

    /// Every iPhone and iPad since 2018, as Apple names them (Xcode's device_traits.db and appledb.dev, December 2026).
    private static let released: [(String, String)] = [
        ("iPhone XS", "iPhone11,2"),
        ("iPhone XS Max", "iPhone11,4 iPhone11,6"),
        ("iPhone XR", "iPhone11,8"),
        ("iPhone 11", "iPhone12,1"),
        ("iPhone 11 Pro", "iPhone12,3"),
        ("iPhone 11 Pro Max", "iPhone12,5"),
        ("iPhone SE (2nd generation)", "iPhone12,8"),
        ("iPhone 12 mini", "iPhone13,1"),
        ("iPhone 12", "iPhone13,2"),
        ("iPhone 12 Pro", "iPhone13,3"),
        ("iPhone 12 Pro Max", "iPhone13,4"),
        ("iPhone 13 Pro", "iPhone14,2"),
        ("iPhone 13 Pro Max", "iPhone14,3"),
        ("iPhone 13 mini", "iPhone14,4"),
        ("iPhone 13", "iPhone14,5"),
        ("iPhone SE (3rd generation)", "iPhone14,6"),
        ("iPhone 14", "iPhone14,7"),
        ("iPhone 14 Plus", "iPhone14,8"),
        ("iPhone 14 Pro", "iPhone15,2"),
        ("iPhone 14 Pro Max", "iPhone15,3"),
        ("iPhone 15", "iPhone15,4"),
        ("iPhone 15 Plus", "iPhone15,5"),
        ("iPhone 15 Pro", "iPhone16,1"),
        ("iPhone 15 Pro Max", "iPhone16,2"),
        ("iPhone 16 Pro", "iPhone17,1"),
        ("iPhone 16 Pro Max", "iPhone17,2"),
        ("iPhone 16", "iPhone17,3"),
        ("iPhone 16 Plus", "iPhone17,4"),
        ("iPhone 16e", "iPhone17,5"),
        ("iPhone 17 Pro", "iPhone18,1"),
        ("iPhone 17 Pro Max", "iPhone18,2"),
        ("iPhone 17", "iPhone18,3"),
        ("iPhone Air", "iPhone18,4"),
        ("iPhone 17e", "iPhone18,5"),
        ("iPhone 18 Pro", "iPhone19,2"),
        ("iPhone 18 Pro Max", "iPhone19,3 iPhone19,7"),
        ("iPhone Duo", "iPhone19,4"),
        ("iPad (6th generation)", "iPad7,5 iPad7,6"),
        ("iPad (7th generation)", "iPad7,11 iPad7,12"),
        ("iPad (8th generation)", "iPad11,6 iPad11,7"),
        ("iPad (9th generation)", "iPad12,1 iPad12,2"),
        ("iPad (10th generation)", "iPad13,18 iPad13,19"),
        ("iPad (A16)", "iPad15,7 iPad15,8"),
        ("iPad mini (5th generation)", "iPad11,1 iPad11,2"),
        ("iPad mini (6th generation)", "iPad14,1 iPad14,2"),
        ("iPad mini (A17 Pro)", "iPad16,1 iPad16,2"),
        ("iPad mini (A20 Pro)", "iPad19,1 iPad19,2"),
        ("iPad Air (3rd generation)", "iPad11,3 iPad11,4"),
        ("iPad Air (4th generation)", "iPad13,1 iPad13,2"),
        ("iPad Air (5th generation)", "iPad13,16 iPad13,17"),
        ("iPad Air 11-inch (M2)", "iPad14,8 iPad14,9"),
        ("iPad Air 13-inch (M2)", "iPad14,10 iPad14,11"),
        ("iPad Air 11-inch (M3)", "iPad15,3 iPad15,4"),
        ("iPad Air 13-inch (M3)", "iPad15,5 iPad15,6"),
        ("iPad Air 11-inch (M4)", "iPad16,8 iPad16,9"),
        ("iPad Air 13-inch (M4)", "iPad16,10 iPad16,11"),
        ("iPad Pro 11-inch (1st generation)", "iPad8,1 iPad8,2 iPad8,3 iPad8,4"),
        ("iPad Pro 11-inch (2nd generation)", "iPad8,9 iPad8,10"),
        ("iPad Pro 11-inch (3rd generation)", "iPad13,4 iPad13,5 iPad13,6 iPad13,7"),
        ("iPad Pro 11-inch (4th generation)", "iPad14,3 iPad14,4"),
        ("iPad Pro 11-inch (M4)", "iPad16,3 iPad16,4"),
        ("iPad Pro 11-inch (M5)", "iPad17,1 iPad17,2"),
        ("iPad Pro 12.9-inch (3rd generation)", "iPad8,5 iPad8,6 iPad8,7 iPad8,8"),
        ("iPad Pro 12.9-inch (4th generation)", "iPad8,11 iPad8,12"),
        ("iPad Pro 12.9-inch (5th generation)", "iPad13,8 iPad13,9 iPad13,10 iPad13,11"),
        ("iPad Pro 12.9-inch (6th generation)", "iPad14,5 iPad14,6"),
        ("iPad Pro 13-inch (M4)", "iPad16,5 iPad16,6"),
        ("iPad Pro 13-inch (M5)", "iPad17,3 iPad17,4"),
    ]
}

/// What a computer calls a device paired with it, in its lists, its notices and its answers to other phones.
public enum DeviceName {
    public static let limit = 40

    /// The device's own name, or its model's where that name is only "iPhone" or "iPad".
    public static func shown(own: String, model: String) -> String {
        let own = cleaned(own)
        return ["", "iPhone", "iPad"].contains(own) ? DeviceModel(model).name : own
    }

    /// One line of characters a person can see: the name comes from another device and is shown beside this one's own
    /// words, so nothing in it may hide, or turn round the text after it. The joiners that emoji and some scripts need stay.
    public static func cleaned(_ name: String) -> String {
        let joiners: Set<Unicode.Scalar> = ["\u{200C}", "\u{200D}"]
        let line = name.split(whereSeparator: \.isWhitespace).joined(separator: " ").unicodeScalars
            .filter { !DisplayText.hidden($0) || joiners.contains($0) }
        guard line.contains(where: { !DisplayText.blank($0) && !joiners.contains($0) }) else { return "" }
        return String(String(String.UnicodeScalarView(line)).prefix(limit)).trimmingCharacters(in: .whitespaces)
    }
}

extension DeviceInfo {
    public var shownName: String { DeviceName.shown(own: name, model: model) }
}
