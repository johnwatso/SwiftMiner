import Foundation
import XCTest

/// Release-only compiler regressions must preserve the identity paired with each
/// async result. Swift 6.3/6.4's LLVM DSE can zero these keys at -O.
final class SwiftConcurrencyOptimizerTests: XCTestCase {
    func testThrowingTaskGroupChildrenPreserveKeysAndPayloads() async {
        let expected = [7, 31, 63, 127]
        let results = await withTaskGroup(of: (Int, [String]?).self) { group in
            for key in expected {
                group.addTask {
                    do {
                        return (key, try await Self.payload(for: key))
                    } catch {
                        return (key, nil)
                    }
                }
            }
            var collected: [(Int, [String]?)] = []
            for await result in group { collected.append(result) }
            return collected.sorted { $0.0 < $1.0 }
        }
        XCTAssertEqual(results.map { $0.0 }, expected)
        for (key, payload) in results {
            XCTAssertEqual(payload, [String(key)])
        }
    }

    private static func payload(for key: Int) async throws -> [String] {
        try await Task.sleep(for: .milliseconds(2))
        return [String(key)]
    }
}
