import Foundation

// For d digits in base b the possible numbers lie in [b^(d-1), (b^d-1)/(b-1)].
// All three bases share a scale. Only unscaled, exact bounds can confirm a match.
private struct DigitRange<Value: BinaryInteger> {
    let base: Value
    var digits = 1
    var first: Value = 1
    var last: Value = 1

    mutating func grow() {
        first *= base
        // In scaled units the true increment is 2^(-k), at most 1.
        last = last * base + 1
        digits += 1
    }

    mutating func advance(to minimum: Value) {
        while last < minimum { grow() }
    }

    // Skip only gaps that are provably empty. With exact integers this returns
    // the smallest permitted number >= n; with rounding it is a lower bound.
    func nextPossible(_ n: Value) -> Value {
        if n <= first { return first }
        var low = first
        var high = last
        var place = first / base
        while place != Value.zero {
            // 'place' rounds down, so both child intervals round outwards.
            let zeroMax = high - place
            let oneMin = low + place
            if zeroMax >= oneMin { break }
            if n <= zeroMax {
                high = zeroMax
            } else if n < oneMin {
                return oneMin
            } else {
                low = oneMin
            }
            place /= base
        }
        return n
    }
}

private extension DigitRange where Value == UInt64 {
    mutating func rescale() {
        first >>= 3
        last = (last + 7) >> 3
    }
}

// A solution must reach the lower bound in every base. If no base can
// advance, we have a candidate (a confirmed match only in exact arithmetic).
private func intersection<T>(_ three: DigitRange<T>, _ four: DigitRange<T>,
                             _ five: DigitRange<T>, from start: T) -> T? {
    let first = max(start, three.first, four.first, five.first)
    let end = min(three.last, four.last, five.last)
    guard first <= end else { return nil }

    // Base 5 is sparsest. After either other base forces a jump, round up
    // in base 5 before inspecting the next candidate.
    var n = five.nextPossible(first)
    while n <= end {
        let next = max(three.nextPossible(n), four.nextPossible(n))
        if next == n { return n }
        if next > end { return nil }
        n = five.nextPossible(next)
    }
    return nil
}

// Bounds for base^(digits-1), in units of 2^shift. When a long search
// outgrows the machine-word filter, rebuild only the leading bits by
// repeated squaring. Always round outwards, including after each square.
private struct LeadingPower {
    let base: BInt
    let digits: Int
    private var low = BInt(1)
    private var high = BInt(1)
    private(set) var shift = 0

    var upperBitCount: Int {
        shift + high.bitWidth - high.limbs.last!.leadingZeroBitCount
    }

    init(base: Int, digits: Int, precision: Int) {
        self.base = BInt(base)
        self.digits = digits
        let exponent = digits - 1
        for bit in (0..<(Int.bitWidth - exponent.leadingZeroBitCount)).reversed() {
            low *= low
            high *= high
            shift *= 2
            if exponent & (1 << bit) != 0 {
                low *= self.base
                high *= self.base
            }
            let drop = high.bitWidth - precision
            if drop > 0 {
                low >>= drop
                high = (high >> drop) + 1
                shift += drop
            }
        }
    }

    func range(scale: Int) -> DigitRange<BInt> {
        let extra = scale - shift
        let last: BInt
        if scale == 0 {
            last = (high * base - 1) / (base - 1)
        } else {
            last = ((high * base / (base - 1)) >> extra) + 1
        }
        return DigitRange(base: base, digits: digits, first: low >> extra, last: last)
    }
}

private func refine(_ ternary: Int, _ quaternary: Int, _ quinary: Int,
                    onMatch: (BInt) -> Void) {
    var precision = 256
    refineBounds: while true {
        let a = LeadingPower(base: 3, digits: ternary, precision: precision)
        let b = LeadingPower(base: 4, digits: quaternary, precision: precision)
        let c = LeadingPower(base: 5, digits: quinary, precision: precision)
        let scale = max(a.shift, b.shift, c.shift)
        let five = c.range(scale: scale)
        var three = a.range(scale: scale)
        var four = b.range(scale: scale)
        three.advance(to: five.first)
        four.advance(to: five.first)

        // At full precision, two successive lengths are separated by a
        // factor > base-1, while the base-5 range spans a factor < 5/4.
        // With rounding we must also rule out overlap by the next length.
        if three.first * 3 > five.last && four.first * 4 > five.last {
            var start = five.first
            while let match = intersection(three, four, five, from: start) {
                if scale != 0 {
                    precision *= 2
                    continue refineBounds
                }
                onMatch(match)
                start = match + 1
            }
            return
        }
        precision *= 2
    }
}

// The largest number with d allowed base-5 digits is (5^d - 1)/4.
// Split the decimal exponent before converting to Double to retain the
// fractional part even when the digit count reaches trillions.
private func scientificLimit(_ digits: Int) -> String {
    if digits < 16 {
        var limit = 0
        for _ in 0..<digits { limit = limit * 5 + 1 }
        return String(format: "%.4e", Double(limit))
    }
    let logFive = Decimal(string: "0.69897000433601880478626110527550697323",
                          locale: Locale(identifier: "en_US_POSIX"))!
    var logarithm = (Decimal(digits) + 2) * logFive - 2
    var whole = Decimal()
    NSDecimalRound(&whole, &logarithm, 0, .down)
    var exponent = NSDecimalNumber(decimal: whole).int64Value
    let fraction = NSDecimalNumber(decimal: logarithm - whole).doubleValue
    var mantissa = Int(pow(10.0, fraction + 4).rounded())
    if mantissa == 100_000 {
        mantissa = 10_000
        exponent += 1
    }
    let text = String(mantissa)
    return "\(text.prefix(1)).\(text.dropFirst())e+\(exponent)"
}

// Report only fully checked lengths. The independent timer keeps ticking
// even while the search is refining a difficult candidate.
private final class SearchProgress {
    private let lock = NSLock()
    private var completed = 0
    private let queue = DispatchQueue(label: "82000.progress")
    private lazy var timer = DispatchSource.makeTimerSource(queue: queue)
    private let interactive = isatty(STDOUT_FILENO) != 0

    func start() {
        timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1),
                       leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let digits = self.completed
            self.lock.unlock()
            print("Searched through \(scientificLimit(digits))", terminator: self.interactive ? "\r" : "\n")
            fflush(stdout)
        }
        timer.resume()
    }

    func update(_ digits: Int) {
        lock.lock()
        completed = digits
        lock.unlock()
    }

    func stop() {
        timer.cancel()
        // Finish any in-flight line before printing the result.
        queue.sync {
            if interactive { print() }
        }
    }
}

// Reconstruct the three intervals at an arbitrary base-5 length. All
// workers use their own common scale, with room for the next growth step.
private func initialRanges(at length: Int)
    -> (DigitRange<UInt64>, DigitRange<UInt64>, DigitRange<UInt64>) {
    if length == 1 {
        return (DigitRange(base: 3), DigitRange(base: 4), DigitRange(base: 5))
    }
    let power = LeadingPower(base: 5, digits: length, precision: 256)
    let scale = max(0, power.upperBitCount - (UInt64.bitWidth - 8))
    let five = power.range(scale: scale)

    func narrow(_ range: DigitRange<BInt>) -> DigitRange<UInt64> {
        DigitRange(base: UInt64(range.base), digits: range.digits,
                   first: UInt64(range.first), last: UInt64(range.last))
    }

    func seed(_ base: Int) -> DigitRange<UInt64> {
        // The logarithm is only a guess. Certify that the previous length
        // ends below the first possible base-5 value before discarding it.
        let estimate = Double(length - 1) * log(5.0) / log(Double(base))
        var digits = Int(estimate) + 1
        while true {
            let p = LeadingPower(base: base, digits: digits, precision: 256)
            if p.shift <= scale {
                let range = p.range(scale: scale)
                // Previous maximum = (current maximum - 1) / base.
                if digits == 1 || range.last < five.first * base {
                    return narrow(range)
                }
            }
            digits -= 1
        }
    }
    return (seed(3), seed(4), narrow(five))
}

private func searchBlock(_ lengths: ClosedRange<Int>) -> [BInt] {
    var (three, four, five) = initialRanges(at: lengths.lowerBound)
    var hits = [BInt]()
    while true {
        three.advance(to: five.first)
        four.advance(to: five.first)
        if three.first <= five.last / 3 || four.first <= five.last / 4 ||
            intersection(three, four, five, from: five.first) != nil {
            refine(three.digits, four.digits, five.digits) { hits.append($0) }
        }
        if five.digits == lengths.upperBound { return hits }

        // Leave room for growth by 5 followed by catch-up growth by 4.
        if five.last >= 1 << 58 {
            three.rescale()
            four.rescale()
            five.rescale()
        }
        five.grow()
    }
}

// The only shared writes are for actual matches, never for individual lengths.
private final class BatchMatches: @unchecked Sendable {
    private let lock = NSLock()
    private var values = [BInt]()

    func add(_ hits: [BInt]) {
        guard !hits.isEmpty else { return }
        lock.lock()
        values.append(contentsOf: hits)
        lock.unlock()
    }

    func ordered() -> [BInt] {
        lock.lock()
        defer { lock.unlock() }
        return values.sorted()
    }
}

private func search(
    limit: Int?, progress: SearchProgress, onMatch: (BInt) -> Bool
) {
    // More blocks than cores lets the faster cores pick up extra work.
    let cores = ProcessInfo.processInfo.activeProcessorCount
    let blockSize = limit.map { min(65_536, max(1_024, ($0 - 1) / cores + 1)) } ?? 65_536
    let batchSize = cores * 8 * blockSize
    var completed = 0
    while true {
        let first = completed + 1
        let end = min(limit ?? Int.max, completed + batchSize)
        let blocks = (end - first) / blockSize + 1
        let matches = BatchMatches()
        DispatchQueue.concurrentPerform(iterations: blocks) { index in
            let start = first + index * blockSize
            let finish = min(end, start + blockSize - 1)
            matches.add(searchBlock(start...finish))
        }

        // The barrier above ensures no earlier match or gap is outstanding.
        for match in matches.ordered() {
            if onMatch(match) { return }
        }
        completed = end
        progress.update(completed)
        if completed == limit { return }
    }
}

private func run(limit: Int?) {
    let progress = SearchProgress()
    let previous = BInt(82_000)
    var found: BInt?
    func record(_ n: BInt) -> Bool {
        if n > previous {
            found = n
            return true
        }
        if limit != nil {
            print(n, n.asString(radix: 5), n.asString(radix: 4), n.asString(radix: 3))
        }
        return false
    }

    if limit == nil {
        print("Searching above 82000 in bases 3, 4 and 5 with \(ProcessInfo.processInfo.activeProcessorCount) logical CPUs. Press Ctrl-C to stop.")
        fflush(stdout)
    }
    progress.start()
    search(limit: limit, progress: progress, onMatch: record)
    progress.stop()
    if let match = found {
        print("New match", match)
        for base in 3...5 { print("Base \(base)", match.asString(radix: base)) }
    } else if let digits = limit {
        print("Searched through", ((BInt(5) ** digits) - 1) >> 2)
    }
}

// No argument runs until a new match. Keep an optional bounded run for testing.
let arguments = CommandLine.arguments.dropFirst()
if arguments.isEmpty {
    run(limit: nil)
} else if arguments.count == 1, let arg = arguments.first, let digits = Int(arg), digits > 0 {
    run(limit: digits)
} else {
    FileHandle.standardError.write(Data("Usage: 82000 [positive-base5-digit-count]\n".utf8))
    exit(2)
}
