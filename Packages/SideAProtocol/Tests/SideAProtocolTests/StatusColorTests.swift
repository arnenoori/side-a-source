#if canImport(SwiftUI)
import SwiftUI
#else
import Foundation
#endif
@testable import SideAProtocol
import Testing

/// How far apart two colours are to the eye, as WCAG measures it: 1 for the same colour, 21 for black on white.
private func contrast(_ one: UInt32, _ other: UInt32) -> Double {
    func luminance(_ value: UInt32) -> Double {
        func linear(_ part: UInt32) -> Double {
            let part = Double(part & 255) / 255
            return part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(value >> 16) + 0.7152 * linear(value >> 8) + 0.0722 * linear(value)
    }
    let pair = [luminance(one), luminance(other)].sorted()
    return (pair[1] + 0.05) / (pair[0] + 0.05)
}

/// What a status is drawn on: the Mac's sidebar, a selected row in it, the window and the menu, then the phone's list,
/// a grouped page and a request's card. In dark the notch is black, like the phone's list.
private let lightGrounds: [UInt32] = [0xF6F6F6, 0xD6E6F7, 0xFFFFFF, 0xEDEDED, 0xF2F2F7, 0xEFE8E6]
private let darkGrounds: [UInt32] = [0x262628, 0x223244, 0x1E1E1E, 0x323234, 0x000000, 0x1C1C1E, 0x2C2C2E]

@Test func statusColorContrastIsMeasuredAsWCAGDoes() {
    #expect(abs(contrast(0x000000, 0xFFFFFF) - 21) < 0.001)
    #expect(abs(contrast(0x767676, 0xFFFFFF) - 4.54) < 0.01)
}

@Test(arguments: [("waiting", StatusColor.waiting, 3.0), ("waiting, words", StatusColor.waitingText, 4.5), ("ready", StatusColor.ready, 4.5), ("limited", StatusColor.limited, 4.5)])
func everyStatusCanBeReadOnWhatItIsDrawnOn(name: String, status: StatusColor, least: Double) {
    for (value, strong, grounds) in [(status.light, status.lightContrast, lightGrounds), (status.dark, status.darkContrast, darkGrounds)] {
        for ground in grounds {
            let plain = contrast(value, ground), more = contrast(strong, ground), pair = "\(name) on \(String(ground, radix: 16))"
            #expect(plain >= least, "\(pair) is \(plain)")
            #expect(more >= least * 1.5 && more > plain, "\(pair) is \(more) with Increase Contrast")
        }
    }
}

/// Allow is black on the fill.
@Test func blackShowsOnTheFill() {
    let fill = StatusColor.waitingFill
    for value in [fill.light, fill.dark, fill.lightContrast, fill.darkContrast] { #expect(contrast(value, 0x000000) >= 4.5) }
}

/// The phone cuts the sign out of the waiting mark: the page's white, or in dark its black or a sheet's gray.
@Test func theSignShowsOnTheWaitingMark() {
    let mark = StatusColor.waiting
    #expect(contrast(mark.light, 0xFFFFFF) >= 4)
    #expect(contrast(mark.lightContrast, 0xFFFFFF) >= 5.5)
    for value in [mark.dark, mark.darkContrast] { #expect(contrast(value, 0x1C1C1E) >= 7) }
}

@Test func eachAppearanceHasItsOwnValue() {
    let status = StatusColor(light: 1, dark: 2, lightContrast: 3, darkContrast: 4)
    #expect(status.value(isDark: false, strong: false) == 1)
    #expect(status.value(isDark: true, strong: false) == 2)
    #expect(status.value(isDark: false, strong: true) == 3)
    #expect(status.value(isDark: true, strong: true) == 4)
}

/// Limited must not look like waiting.
@Test func limitedIsGray() {
    for value in [StatusColor.limited.light, StatusColor.limited.dark, StatusColor.limited.lightContrast, StatusColor.limited.darkContrast] {
        let parts = [value >> 16 & 255, value >> 8 & 255, value & 255]
        #expect((parts.max() ?? 0) - (parts.min() ?? 0) <= 8)
    }
}

#if canImport(SwiftUI)
/// On the main actor: AppKit resolves a color there, and off it these waited for each other without end.
@MainActor @Test(arguments: [StatusColor.waiting, .waitingText, .waitingFill, .ready, .limited]) func eachAppearanceGetsItsOwnValue(status: StatusColor) {
    for (scheme, value) in [(ColorScheme.light, status.light), (.dark, status.dark)] {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        let drawn = status.color.resolve(in: environment)
        let parts = [drawn.red, drawn.green, drawn.blue].map { UInt32(($0 * 255).rounded()) }
        #expect(parts[0] << 16 | parts[1] << 8 | parts[2] == value)
    }
}
#endif
