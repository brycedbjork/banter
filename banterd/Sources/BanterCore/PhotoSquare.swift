import Foundation

/// Square contact and group photos. A shared "Name and Photo" image, a Memoji or a monogram
/// often arrives as a circle: transparent outside it, or already flattened onto white or black.
/// banter draws photos square, so a circle left as it is shows as a disc with white or black
/// corners. This finds such a circle and fills the square:
///
/// - the ring just inside the circle is one colour or a smooth gradient (Memoji, monograms):
///   the corners carry the ring's colour outward, so a one-colour ring fills them with that
///   colour. The ring is read as far in as it stays smooth, past any border band at the edge;
/// - it's a photo: zoom in to the square inside the circle.
///
/// Anything else with transparency is flattened onto the colour of its own border, never onto
/// black. It works on 8-bit RGBA pixels, straight (not premultiplied) alpha, rows top to bottom.
public struct RGBAImage: Equatable {
    public var width: Int
    public var height: Int
    public var pixels: [UInt8]

    public init(width: Int, height: Int, pixels: [UInt8]) {
        precondition(pixels.count == width * height * 4)
        self.width = width; self.height = height; self.pixels = pixels
    }

    public init(width: Int, height: Int, fill: (UInt8, UInt8, UInt8, UInt8)) {
        self.width = width; self.height = height
        pixels = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            pixels[i * 4] = fill.0; pixels[i * 4 + 1] = fill.1; pixels[i * 4 + 2] = fill.2; pixels[i * 4 + 3] = fill.3
        }
    }

    public subscript(x: Int, y: Int) -> Pixel {
        get {
            let i = (y * width + x) * 4
            return Pixel(Double(pixels[i]), Double(pixels[i + 1]), Double(pixels[i + 2]), Double(pixels[i + 3]))
        }
        set {
            let i = (y * width + x) * 4
            pixels[i] = Pixel.byte(newValue.r); pixels[i + 1] = Pixel.byte(newValue.g)
            pixels[i + 2] = Pixel.byte(newValue.b); pixels[i + 3] = Pixel.byte(newValue.a)
        }
    }

    /// Bilinear sample at a point in pixel coordinates, clamped to the image.
    func sample(_ x: Double, _ y: Double) -> Pixel {
        let x = min(max(x, 0), Double(width - 1)), y = min(max(y, 0), Double(height - 1))
        let x0 = min(Int(x), width - 1), y0 = min(Int(y), height - 1)
        let x1 = min(x0 + 1, width - 1), y1 = min(y0 + 1, height - 1)
        let fx = x - Double(x0), fy = y - Double(y0)
        let a = self[x0, y0], b = self[x1, y0], c = self[x0, y1], d = self[x1, y1]
        return (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy
    }

    public var isOpaque: Bool { stride(from: 3, to: pixels.count, by: 4).allSatisfy { pixels[$0] == 255 } }
}

public struct Pixel: Equatable {
    public var r, g, b, a: Double
    public init(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 255) { self.r = r; self.g = g; self.b = b; self.a = a }

    static func byte(_ v: Double) -> UInt8 { UInt8(min(max(v.rounded(), 0), 255)) }
    static func + (l: Pixel, r: Pixel) -> Pixel { Pixel(l.r + r.r, l.g + r.g, l.b + r.b, l.a + r.a) }
    static func * (l: Pixel, k: Double) -> Pixel { Pixel(l.r * k, l.g * k, l.b * k, l.a * k) }

    /// The largest difference in any colour channel.
    func distance(_ o: Pixel) -> Double { max(abs(r - o.r), abs(g - o.g), abs(b - o.b)) }

    /// This pixel over an opaque background.
    func over(_ bg: Pixel) -> Pixel {
        let k = a / 255
        return Pixel(r * k + bg.r * (1 - k), g * k + bg.g * (1 - k), b * k + bg.b * (1 - k), 255)
    }

    static func mean(_ ps: [Pixel]) -> Pixel {
        guard !ps.isEmpty else { return Pixel(255, 255, 255) }
        let s = ps.reduce(Pixel(0, 0, 0, 0), +)
        return s * (1 / Double(ps.count))
    }
}

public enum PhotoSquare {
    public enum Fix: String, Equatable { case fill, extend, zoom }

    public struct Circle: Equatable {
        public var transparent: Bool    // outside is transparent, not a flat colour
        public var radius: Double       // in pixels, from the image's centre
        public var fix: Fix             // fill: the ring is one colour; extend: a smooth gradient
        public var fill: Pixel          // the ring's average colour
        var ringRadius: Double          // where the ring was read; everything outside it is replaced
        var ring: [Pixel]               // its colours by angle, smoothed
    }

    /// Where a circle is baked into a square image, and how to fill around it. nil when the
    /// image isn't a circle on a plain or transparent background.
    public static func findCircle(_ img: RGBAImage) -> Circle? {
        let n = min(img.width, img.height)
        guard n >= 16, img.width == img.height else { return nil }
        let c = Double(n - 1) / 2
        let offsets = [1, max(2, Int(0.03 * Double(n))), max(3, Int(0.06 * Double(n)))]
        let quadrants = [(0, 0, 1, 1), (n - 1, 0, -1, 1), (0, n - 1, 1, -1), (n - 1, n - 1, -1, -1)]
        var corners: [Pixel] = []
        for (cx, cy, sx, sy) in quadrants {
            for i in offsets { for j in offsets { corners.append(img[cx + sx * i, cy + sy * j]) } }
        }

        let transparent: Bool
        let base: Pixel
        if corners.allSatisfy({ $0.a < 24 }) {
            transparent = true; base = Pixel(0, 0, 0, 0)
        } else if corners.allSatisfy({ $0.a >= 230 }) {
            transparent = false; base = Pixel.mean(corners)
            guard corners.allSatisfy({ $0.distance(base) <= 12 }) else { return nil }
        } else {
            return nil
        }
        func inside(_ p: Pixel) -> Bool { transparent ? p.a >= 128 : p.distance(base) > 40 }
        func outsideLike(_ p: Pixel) -> Bool { transparent ? p.a < 24 : p.distance(base) <= 16 }

        // The edge along each diagonal, walking in from the corner.
        var radii: [Double] = []
        for (cx, cy, sx, sy) in quadrants {
            for k in 0..<(n / 2) where inside(img[cx + sx * k, cy + sy * k]) {
                radii.append(abs(c - Double(cx + sx * k)) * 2.0.squareRoot())
                break
            }
        }
        guard radii.count == 4 else { return nil }
        radii.sort()
        let r = (radii[1] + radii[2]) / 2
        guard r >= 0.35 * Double(n), r <= 0.53 * Double(n) else { return nil }

        let band = max(2, 0.04 * Double(n))
        let samples = 96
        func ring(_ radius: Double) -> [Pixel] {
            (0..<samples).compactMap { k in
                let t = 2 * Double.pi * Double(k) / Double(samples)
                let x = c + radius * cos(t), y = c + radius * sin(t)
                guard x >= 0, y >= 0, x <= Double(n - 1), y <= Double(n - 1) else { return nil }
                return img.sample(x, y)
            }
        }
        // Just outside the edge is background all the way round: it's a circle, not a shape.
        let outside = ring(r + band)
        if !outside.isEmpty, Double(outside.filter(outsideLike).count) < 0.9 * Double(outside.count) { return nil }
        // Just inside it, something other than the background.
        let inner = ring(r - band)
        if transparent {
            guard inner.filter({ $0.a < 200 }).count <= samples / 10 else { return nil }
        } else {
            guard Double(inner.filter({ $0.distance(base) > 40 }).count) >= 0.6 * Double(inner.count) else { return nil }
            // A logo on white has white inside too: that already looks right as a square.
            let step = max(1, n / 24)
            var grid = 0, like = 0
            for y in stride(from: 0, to: n, by: step) {
                for x in stride(from: 0, to: n, by: step) where hypot(Double(x) - c, Double(y) - c) < r - band {
                    grid += 1
                    if img[x, y].distance(base) <= 16 { like += 1 }
                }
            }
            guard Double(like) <= 0.25 * Double(grid) else { return nil }
        }

        // Read the ring as far in as it stays smooth (past a border band some monograms have),
        // but strictly there: one feature poking into it would streak out to the corners.
        let count = 180
        func ringSamples(_ radius: Double) -> [Pixel] {
            (0..<count).map { k in
                let t = 2 * Double.pi * Double(k) / Double(count)
                return img.sample(c + radius * cos(t), c + radius * sin(t))
            }
        }
        func smooth(_ ps: [Pixel], strict: Bool) -> Bool {
            let steps = ps.indices.map { ps[$0].distance(ps[($0 + ps.count - 1) % ps.count]) }
            return percentile(steps, 0.95) <= 8 && (!strict || (steps.max() ?? 0) <= 20)
        }
        var ringRadius = r - band
        var raw = ringSamples(ringRadius)
        var fix: Fix = .zoom
        if smooth(raw, strict: false) {
            fix = .extend
            for f in [0.80, 0.86] {
                let candidate = ringSamples(r * f)
                if smooth(candidate, strict: true) { ringRadius = r * f; raw = candidate; break }
            }
        }
        let mean = Pixel.mean(raw)
        if fix == .extend, percentile(raw.map { $0.distance(mean) }, 0.9) <= 20 { fix = .fill }
        let w = 4
        let ring = raw.indices.map { i in
            Pixel.mean((-w...w).map { raw[(i + $0 + raw.count) % raw.count] })
        }.map { Pixel($0.r, $0.g, $0.b, 255) }
        return Circle(transparent: transparent, radius: r, fix: fix, fill: Pixel(mean.r, mean.g, mean.b, 255),
                      ringRadius: ringRadius, ring: ring)
    }

    static func percentile(_ xs: [Double], _ p: Double) -> Double {
        guard !xs.isEmpty else { return 0 }
        let s = xs.sorted()
        return s[min(s.count - 1, Int(p * Double(s.count)))]
    }

    /// A square, opaque version of the image: its centre square, with any circle filled out to
    /// the corners and any other transparency flattened.
    public static func squared(_ input: RGBAImage) -> RGBAImage {
        let img = centreSquare(input)
        guard let circle = findCircle(img) else { return flatten(img) }
        let n = img.width
        let c = Double(n - 1) / 2
        let band = max(2, 0.04 * Double(n))
        var out = RGBAImage(width: n, height: n, fill: (0, 0, 0, 255))
        switch circle.fix {
        case .zoom:
            let half = (circle.radius - band) / 2.0.squareRoot()
            let scale = 2 * half / Double(n)
            for y in 0..<n {
                for x in 0..<n {
                    let p = img.sample(c - half + (Double(x) + 0.5) * scale - 0.5, c - half + (Double(y) + 0.5) * scale - 0.5)
                    out[x, y] = circle.transparent ? p.over(circle.fill) : Pixel(p.r, p.g, p.b, 255)
                }
            }
        case .fill, .extend:
            let rr = circle.ringRadius
            let ring = circle.ring
            for y in 0..<n {
                for x in 0..<n {
                    let dx = Double(x) - c, dy = Double(y) - c
                    let d = hypot(dx, dy)
                    var a = atan2(dy, dx) / (2 * Double.pi)
                    if a < 0 { a += 1 }
                    let pos = a * Double(ring.count)
                    let i0 = Int(pos) % ring.count, i1 = (i0 + 1) % ring.count
                    let fr = pos - Double(Int(pos))
                    let edge = ring[i0] * (1 - fr) + ring[i1] * fr
                    let p = img[x, y]
                    let src = circle.transparent ? p.over(edge) : Pixel(p.r, p.g, p.b, 255)
                    let t = min(max(d - (rr - 1), 0), 1)
                    out[x, y] = src * (1 - t) + edge * t
                }
            }
        }
        return out
    }

    /// The largest centred square.
    static func centreSquare(_ img: RGBAImage) -> RGBAImage {
        guard img.width != img.height else { return img }
        let n = min(img.width, img.height)
        let ox = (img.width - n) / 2, oy = (img.height - n) / 2
        var out = RGBAImage(width: n, height: n, fill: (0, 0, 0, 0))
        for y in 0..<n { for x in 0..<n { out[x, y] = img[x + ox, y + oy] } }
        return out
    }

    /// Transparency onto the colour of the image's own opaque border, or white.
    static func flatten(_ img: RGBAImage) -> RGBAImage {
        if img.isOpaque { return img }
        let w = img.width, h = img.height
        let b = max(1, Int(0.06 * Double(min(w, h))))
        var edge: [Pixel] = []
        for y in 0..<h {
            for x in 0..<w where x < b || y < b || x >= w - b || y >= h - b {
                let p = img[x, y]
                if p.a >= 200 { edge.append(p) }
            }
        }
        let bg = edge.isEmpty ? Pixel(255, 255, 255) : Pixel.mean(edge)
        var out = img
        for y in 0..<h { for x in 0..<w { out[x, y] = img[x, y].over(Pixel(bg.r, bg.g, bg.b, 255)) } }
        return out
    }

    /// Whether an image still looks like a disc on a square: uniform corners that differ from
    /// the ring inside. What `squared` should never leave behind.
    public static func hasCircleCorners(_ img: RGBAImage) -> Bool {
        let sq = centreSquare(img)
        if !sq.isOpaque { return true }
        return findCircle(sq) != nil
    }
}
