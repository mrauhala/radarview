import Foundation

/// An 8-bit sRGB colour with straight (non-premultiplied) alpha.
public struct RGBA8: Hashable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8
    public var a: UInt8

    public init(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8 = 255) {
        self.r = r; self.g = g; self.b = b; self.a = a
    }

    /// `0xRRGGBB` with optional alpha.
    public init(hex: UInt32, alpha: UInt8 = 255) {
        self.init(UInt8((hex >> 16) & 0xff), UInt8((hex >> 8) & 0xff), UInt8(hex & 0xff), alpha)
    }

    /// Components in 0…1, sRGB-encoded.
    public var floats: SIMD4<Float> {
        SIMD4(Float(r), Float(g), Float(b), Float(a)) / 255
    }

    public init(floats f: SIMD4<Float>) {
        func q(_ x: Float) -> UInt8 { UInt8(max(0, min(255, (x * 255).rounded()))) }
        self.init(q(f.x), q(f.y), q(f.z), q(f.w))
    }

    public func withAlpha(_ alpha: UInt8) -> RGBA8 { RGBA8(r, g, b, alpha) }

    /// Linear interpolation in sRGB space (what matplotlib does for listed maps).
    public static func mix(_ a: RGBA8, _ b: RGBA8, _ t: Double) -> RGBA8 {
        let fa = a.floats, fb = b.floats
        return RGBA8(floats: fa + (fb - fa) * Float(t))
    }
}

/// Colour science helpers used to build and test colour maps.
public enum ColorMath {
    @inlinable static func srgbToLinear(_ c: Double) -> Double {
        c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    @inlinable static func linearToSrgb(_ c: Double) -> Double {
        c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055
    }

    /// CIE L* (D65) of an sRGB colour, 0…100.
    public static func lightness(_ c: RGBA8) -> Double {
        let r = srgbToLinear(Double(c.r) / 255)
        let g = srgbToLinear(Double(c.g) / 255)
        let b = srgbToLinear(Double(c.b) / 255)
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let f = y > 216.0 / 24389.0 ? cbrt(y) : (24389.0 / 27.0 * y + 16) / 116
        return 116 * f - 16
    }

    /// CIE L*a*b* (D65) of an sRGB colour.
    public static func lab(_ c: RGBA8) -> SIMD3<Double> {
        let r = srgbToLinear(Double(c.r) / 255)
        let g = srgbToLinear(Double(c.g) / 255)
        let b = srgbToLinear(Double(c.b) / 255)
        let x = (0.4124564 * r + 0.3575761 * g + 0.1804375 * b) / 0.95047
        let y = 0.2126729 * r + 0.7151522 * g + 0.0721750 * b
        let z = (0.0193339 * r + 0.1191920 * g + 0.9503041 * b) / 1.08883
        func f(_ t: Double) -> Double { t > 216.0 / 24389.0 ? cbrt(t) : (24389.0 / 27.0 * t + 16) / 116 }
        let fx = f(x), fy = f(y), fz = f(z)
        return SIMD3(116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }

    /// CIE 1976 colour difference (Euclidean distance in L*a*b*).
    public static func deltaE(_ a: RGBA8, _ b: RGBA8) -> Double {
        let d = lab(a) - lab(b)
        return (d * d).sum().squareRoot()
    }

    /// A neutral grey with the given CIE L*.
    public static func grey(lightness l: Double) -> RGBA8 {
        let fy = (l + 16) / 116
        let y = l > 8 ? fy * fy * fy : l / (24389.0 / 27.0)
        let v = UInt8(max(0, min(255, (linearToSrgb(y) * 255).rounded())))
        return RGBA8(v, v, v)
    }
}
