import Foundation

struct MicroAssertionError: Error, CustomStringConvertible {
    let message: String
    let file: StaticString
    let line: UInt

    var description: String {
        "\(file):\(line): \(message)"
    }
}

func expect(
    _ condition: @autoclosure () -> Bool,
    _ message: @autoclosure () -> String = "Assertion failed",
    file: StaticString = #filePath,
    line: UInt = #line
) throws {
    if !condition() {
        throw MicroAssertionError(message: message(), file: file, line: line)
    }
}

func expectEqual<T: Equatable>(
    _ lhs: T,
    _ rhs: T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) throws {
    if lhs != rhs {
        let extra = message()
        let suffix = extra.isEmpty ? "" : " (\(extra))"
        throw MicroAssertionError(message: "Expected \(lhs) == \(rhs)\(suffix)", file: file, line: line)
    }
}

func expectApprox(
    _ lhs: Double,
    _ rhs: Double,
    tolerance: Double,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) throws {
    let diff = abs(lhs - rhs)
    if !diff.isFinite || diff > tolerance {
        let extra = message()
        let suffix = extra.isEmpty ? "" : " (\(extra))"
        throw MicroAssertionError(
            message: "Expected \(lhs) ≈ \(rhs) within ±\(tolerance), diff=\(diff)\(suffix)",
            file: file,
            line: line
        )
    }
}

func expectApprox(
    _ lhs: Float,
    _ rhs: Float,
    tolerance: Float,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) throws {
    try expectApprox(Double(lhs), Double(rhs), tolerance: Double(tolerance), message(), file: file, line: line)
}

final class MicroTestRunner {
    private let suiteName: String
    private var passed = 0
    private var skipped = 0
    private var failed = 0
    private let startNs = DispatchTime.now().uptimeNanoseconds

    init(suite: String) {
        self.suiteName = suite
    }

    func test(_ name: String, _ body: () throws -> Void) {
        let t0 = DispatchTime.now().uptimeNanoseconds
        do {
            try body()
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            passed += 1
            print(String(format: "  [PASS] %@.%@ (%.2f ms)", suiteName, name, ms))
        } catch let skip as MicroSkip {
            skipped += 1
            print("  [SKIP] \(suiteName).\(name): \(skip.reason)")
        } catch {
            failed += 1
            fputs("  [FAIL] \(suiteName).\(name): \(error)\n", stderr)
        }
    }

    func finishAndExit() -> Never {
        let totalMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
        let skipNote = skipped > 0 ? ", \(skipped) skipped" : ""
        if failed == 0 {
            print(String(format: "[MicroTests][OK] %@: %d passed%@ (%.1f ms)", suiteName, passed, skipNote, totalMs))
            exit(0)
        } else {
            fputs(String(format: "[MicroTests][FAIL] %@: %d passed, %d failed%@ (%.1f ms)\n", suiteName, passed, failed, skipNote, totalMs), stderr)
            exit(1)
        }
    }
}

struct MicroSkip: Error {
    let reason: String
}
