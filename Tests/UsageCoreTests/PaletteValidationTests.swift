import Foundation
import XCTest
@testable import UsageCore

/// Checks the chart colors with the dataviz validator's own math (OKLab distances ×100, color blindness simulated
/// with Machado 2009 at full strength, the worse of protan and deutan), so they're checked the way they were chosen.
final class PaletteValidationTests: XCTestCase {
    /// The weekly limits can share a chart, so every pair of their colors must stay apart, with and without
    /// color blindness.
    func testWeeklyLimitColorsStayDistinct() {
        for theme in ColorTheme.allCases {
            let palette = theme.palette
            let colors = [palette.allModels, palette.fable] + palette.models
            for i in colors.indices {
                for j in colors.indices where j > i {
                    let a = colors[i], b = colors[j]
                    XCTAssertGreaterThanOrEqual(ColorMath.normal(a, b), 15, "\(theme): \(a) and \(b) look alike")
                    XCTAssertGreaterThanOrEqual(ColorMath.colorBlind(a, b), 8,
                                                "\(theme): \(a) and \(b) look alike with color blindness")
                }
            }
        }
    }

    /// A model's color must not pass for a warning color or for the 5-hour session's.
    func testModelColorsDoNotLookLikeStatusColors() {
        for theme in ColorTheme.allCases {
            let palette = theme.palette
            for model in palette.models {
                for other in [palette.calm, palette.caution, palette.alert, palette.fiveHour] {
                    XCTAssertGreaterThanOrEqual(ColorMath.normal(model, other), 12, "\(theme): \(model) and \(other)")
                }
            }
        }
    }

    func testTheMathMatchesTheValidator() {
        // Pure red against pure green: well known to collapse for deuteranopes.
        let red = RGB(1, 0, 0), green = RGB(0, 1, 0)
        XCTAssertGreaterThan(ColorMath.normal(red, green), 50)
        XCTAssertLessThan(ColorMath.colorBlind(red, green), ColorMath.normal(red, green) / 2)
        XCTAssertEqual(ColorMath.normal(red, red), 0, accuracy: 1e-9)
    }
}

private enum ColorMath {
    static let protan: [[Double]] = [[0.152286, 1.052583, -0.204868], [0.114503, 0.786281, 0.099216],
                                     [-0.003882, -0.048116, 1.051998]]
    static let deutan: [[Double]] = [[0.367322, 0.860646, -0.227968], [0.280085, 0.672501, 0.047413],
                                     [-0.011820, 0.042940, 0.968881]]

    /// The validator reads hex colors, so each part is rounded to 8 bits first.
    static func linear(_ color: RGB) -> [Double] {
        [color.red, color.green, color.blue].map { value in
            let s = (min(max(value, 0), 1) * 255).rounded() / 255
            return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
    }

    static func simulate(_ rgb: [Double], _ m: [[Double]]) -> [Double] {
        m.map { row in min(1, max(0, row[0] * rgb[0] + row[1] * rgb[1] + row[2] * rgb[2])) }
    }

    static func oklab(_ rgb: [Double]) -> [Double] {
        let l = cbrt(0.4122214708 * rgb[0] + 0.5363325363 * rgb[1] + 0.0514459929 * rgb[2])
        let m = cbrt(0.2119034982 * rgb[0] + 0.6806995451 * rgb[1] + 0.1073969566 * rgb[2])
        let s = cbrt(0.0883024619 * rgb[0] + 0.2817188376 * rgb[1] + 0.6299787005 * rgb[2])
        return [0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s]
    }

    static func distance(_ a: [Double], _ b: [Double]) -> Double {
        100 * ((a[0] - b[0]) * (a[0] - b[0]) + (a[1] - b[1]) * (a[1] - b[1]) + (a[2] - b[2]) * (a[2] - b[2])).squareRoot()
    }

    static func normal(_ a: RGB, _ b: RGB) -> Double {
        distance(oklab(linear(a)), oklab(linear(b)))
    }

    static func colorBlind(_ a: RGB, _ b: RGB) -> Double {
        let x = linear(a), y = linear(b)
        return [protan, deutan].map { distance(oklab(simulate(x, $0)), oklab(simulate(y, $0))) }.min() ?? 0
    }
}
