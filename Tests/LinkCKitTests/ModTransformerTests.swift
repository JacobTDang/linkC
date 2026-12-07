import JavaScriptCore
import XCTest
@testable import LinkCKit

/// The TypeScript step: Sucrase, run in a JavaScriptCore context of its own, turns a mod's `.ts` into
/// plain CommonJS that keeps every line where it was.
@MainActor
final class ModTransformerTests: XCTestCase {
    private func transformer() throws -> ModTransformer { try ModTransformer.bundled() }

    /// Runs transformed code the way a mod's module does, and returns what it exported.
    private func run(_ code: String) -> JSValue? {
        let context = JSContext()!
        context.evaluateScript("var exports = {}; var module = { exports: exports };")
        context.evaluateScript(code)
        XCTAssertNil(context.exception, "\(String(describing: context.exception))")
        return context.evaluateScript("module.exports")
    }

    func testTypesInterfacesAndGenericsAreStripped() throws {
        let code = try transformer().transform("""
        interface Item<T> { id: string; value: T }
        type Pair<A, B> = [A, B]
        enum Level { Low, High }
        function first<T extends { id: string }>(items: Item<T>[]): Item<T> | undefined {
          return items[0] as Item<T> | undefined
        }
        export function register($: LinkC): number {
          const items: Item<number>[] = [{ id: "a", value: 7 }]
          const pair: Pair<string, number> = ["x", 1]
          return (first(items)!.value as number) + pair[1] + Level.High
        }
        """, file: "index.ts")
        let exports = run(code)
        XCTAssertEqual(exports?.forProperty("register")?.call(withArguments: [])?.toInt32(), 9)
    }

    func testEveryLineStaysWhereItWas() throws {
        let code = try transformer().transform("""
        import { helper } from "./helper"
        interface Shape { sides: number }
        export function register($: LinkC): void {
          const shape: Shape = { sides: 3 }
          throw new Error("on line " + (shape.sides + helper))
        }
        """, file: "index.ts")
        let lines = code.components(separatedBy: "\n")
        XCTAssertTrue(lines[2].contains("function register"), "register moved: \(lines)")
        XCTAssertTrue(lines[4].contains("throw new Error"), "the throw moved: \(lines)")
    }

    func testImportsAndExportsBecomeCommonJS() throws {
        let code = try transformer().transform("""
        import { helper } from "./helper"
        import def, * as ns from "./other"
        export const value = helper + def + ns.x
        export default value
        """, file: "index.ts")
        XCTAssertTrue(code.contains("require(\"./helper\")") || code.contains("require('./helper')"), code)
        XCTAssertTrue(code.contains("exports.value"), code)
        XCTAssertFalse(code.contains("import "), code)
    }

    func testModernSyntaxPassesThrough() throws {
        let code = try transformer().transform("export const v = (null as any)?.a ?? 5", file: "index.ts")
        XCTAssertTrue(code.contains("?.") && code.contains("??"), "ES transforms are off: \(code)")
    }

    func testASyntaxErrorNamesTheFileAndLine() throws {
        do {
            _ = try transformer().transform("const a = 1\nconst b = 2\nexport function (\n", file: "util.ts")
            XCTFail("expected a syntax error")
        } catch let failure as ModFailure {
            XCTAssertEqual(failure.file, "util.ts")
            XCTAssertEqual(failure.line, 3)
            XCTAssertFalse(failure.message.contains("Error transforming"), failure.message)
            XCTAssertFalse(failure.message.hasSuffix(")"), "the (line:column) is carried in the failure: \(failure.message)")
        }
    }

    func testAMissingBundleIsReportedNotCrashedOn() {
        XCTAssertThrowsError(try ModTransformer(sucraseSource: "this is not javascript (")) { error in
            XCTAssertTrue((error as? ModFailure)?.message.hasPrefix("the TypeScript transform could not start") == true, "\(error)")
        }
        XCTAssertThrowsError(try ModTransformer(sucraseSource: "var other = 1;")) { error in
            XCTAssertTrue((error as? ModFailure)?.message.hasPrefix("the TypeScript transform could not start") == true, "\(error)")
        }
    }
}
