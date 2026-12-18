/// Integer arithmetic that clamps instead of trapping.
///
/// Token counts and request counts come from callers (and, through `InferenceOutcome`, from
/// backends), so every sum and product on them goes through here. `Int` is 32-bit on some Apple
/// platforms, so the ceilings come from `Int.max` / `Int.min`, never from a 64-bit literal.
enum Saturating {
    static func add(_ a: Int, _ b: Int) -> Int {
        let (result, overflow) = a.addingReportingOverflow(b)
        guard overflow else { return result }
        return b > 0 ? Int.max : Int.min
    }

    static func subtract(_ a: Int, _ b: Int) -> Int {
        let (result, overflow) = a.subtractingReportingOverflow(b)
        guard overflow else { return result }
        return b < 0 ? Int.max : Int.min
    }

    static func multiply(_ a: Int, _ b: Int) -> Int {
        let (result, overflow) = a.multipliedReportingOverflow(by: b)
        guard overflow else { return result }
        return (a < 0) == (b < 0) ? Int.max : Int.min
    }

    /// `ceil(numerator / denominator)` for a positive denominator. Returns 0 for a numerator ≤ 0
    /// and `nil` for a denominator ≤ 0 (there is no answer to give).
    static func ceilDivide(_ numerator: Int, by denominator: Int) -> Int? {
        guard denominator > 0 else { return nil }
        guard numerator > 0 else { return 0 }
        // numerator > 0 and denominator > 0, so neither `/` nor `%` can trap, and
        // quotient + 1 ≤ numerator ≤ Int.max whenever the remainder is non-zero.
        let quotient = numerator / denominator
        return numerator % denominator == 0 ? quotient : quotient + 1
    }
}
