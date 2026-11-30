import Foundation
import SystemConfiguration

/// The Mac's own names, from configd, which keeps them in memory. These are read on the main thread for every hello;
/// `Host.current()` gives the same names only after resolving each of the Mac's addresses, with no limit of its own
/// on how long a stuck resolver may take.
enum MacNames {
    /// The name in Sharing settings, as Finder and AirDrop show it.
    static var computer: String? { SCDynamicStoreCopyComputerName(nil, nil) as String? }

    /// The Bonjour name, `name.local`.
    static var local: String? { (SCDynamicStoreCopyLocalHostName(nil) as String?).map { $0 + ".local" } }
}
