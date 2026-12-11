import Foundation

/// Squarified treemap layout (Bruls, Huizing, van Wijk): rectangles whose areas are proportional
/// to the values and whose sides are as close to square as the order allows.
public enum Treemap {
    /// One rectangle per value, in the order given. `values` must be sorted largest first;
    /// values that are not positive get an empty rectangle.
    public static func layout(_ values: [Double], in rect: CGRect) -> [CGRect] {
        var out = [CGRect](repeating: .zero, count: values.count)
        let total = values.reduce(0) { $0 + max($1, 0) }
        guard total > 0, rect.width > 0, rect.height > 0 else { return out }
        // Work in area units, so a row's thickness is its area divided by the side it lies along.
        let scale = Double(rect.width * rect.height) / total
        let areas = values.map { max($0, 0) * scale }
        var free = rect
        var start = 0
        while start < areas.count, areas[start] > 0 {
            let side = Double(min(free.width, free.height))
            guard side > 0 else { break }
            // Grow the row while its worst aspect ratio improves.
            var end = start + 1
            var sum = areas[start]
            var best = worst(sum: sum, largest: areas[start], smallest: areas[start], side: side)
            while end < areas.count, areas[end] > 0 {
                let next = worst(sum: sum + areas[end], largest: areas[start], smallest: areas[end], side: side)
                if next > best { break }
                best = next; sum += areas[end]; end += 1
            }
            // Lay the row along the shorter side of what is left.
            let thickness = sum / side
            var offset = 0.0
            for i in start..<end {
                let length = areas[i] / thickness
                if free.width >= free.height {
                    out[i] = CGRect(x: Double(free.minX), y: Double(free.minY) + offset, width: thickness, height: length)
                } else {
                    out[i] = CGRect(x: Double(free.minX) + offset, y: Double(free.minY), width: length, height: thickness)
                }
                offset += length
            }
            if free.width >= free.height {
                free = CGRect(x: Double(free.minX) + thickness, y: Double(free.minY), width: max(0, Double(free.width) - thickness), height: Double(free.height))
            } else {
                free = CGRect(x: Double(free.minX), y: Double(free.minY) + thickness, width: Double(free.width), height: max(0, Double(free.height) - thickness))
            }
            start = end
        }
        return out
    }

    /// The worst aspect ratio in a row of the given total area laid along `side`.
    private static func worst(sum: Double, largest: Double, smallest: Double, side: Double) -> Double {
        let s2 = side * side, sum2 = sum * sum
        return max(s2 * largest / sum2, sum2 / (s2 * smallest))
    }
}
