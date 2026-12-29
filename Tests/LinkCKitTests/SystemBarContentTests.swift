import XCTest
@testable import LinkCKit

/// What the system bar says, how wide it is, and what a narrow window leaves out.
final class SystemBarContentTests: XCTestCase {
    private let gb: UInt64 = 1_073_741_824

    private func figures(loads: [Double]? = [Double](repeating: 0, count: 14), used: Double? = 21.4, swap: Double? = 1.25,
                         pressure: MemoryPressure? = .normal, down: Double? = 1_200_000, up: Double? = 80_000,
                         cores: Double? = 1.9, memory: Double? = 3.2, gpuPercent: Int? = 24) -> SystemFigures {
        SystemFigures(coreLoads: loads, memoryUsed: used.map { UInt64($0 * Double(gb)) }, memoryTotal: 36 * gb,
                      swapUsed: swap.map { UInt64($0 * Double(gb)) }, pressure: pressure,
                      bytesInPerSecond: down, bytesOutPerSecond: up, linkCCores: cores,
                      linkCMemory: memory.map { UInt64($0 * Double(gb)) }, gpuPercent: gpuPercent)
    }

    private func content(_ figures: SystemFigures?, api: APIReach = .reached(milliseconds: 24)) -> SystemBarContent {
        SystemBarContent(figures: figures, api: api, coreCount: 14, memoryTotal: 36 * gb)
    }

    private func text(_ item: SystemBarContent.Item?) -> String {
        item?.spans.map(\.text).joined() ?? ""
    }

    private func item(_ kind: SystemBarContent.Item.Kind, in layout: SystemBarContent.Layout) -> SystemBarContent.Item? {
        (layout.leading + [layout.trailing].compactMap { $0 }).first { $0.kind == kind }
    }

    private func kinds(_ layout: SystemBarContent.Layout) -> [SystemBarContent.Item.Kind] {
        layout.leading.map(\.kind) + [layout.trailing].compactMap { $0?.kind }
    }

    private func wide(_ content: SystemBarContent) -> SystemBarContent.Layout { content.fitting(columns: 500) }

    /// Fourteen cores' blocks and their space, with nothing to draw in them.
    private let noBlocks = String(repeating: " ", count: 15)

    // MARK: - Words

    func testAWideBarSaysEverything() {
        let loads = [0.3, 0, 0, 1, 0.2, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        let layout = wide(content(figures(loads: loads)))
        XCTAssertEqual(layout.leading.map(\.kind), [.cpu, .gpu, .memory, .network, .api])
        XCTAssertEqual(layout.trailing?.kind, .linkC)
        XCTAssertEqual(text(item(.cpu, in: layout)), "cpu  11% ▃▁▁█▂▁▁▁▁▁▁▁▁▁  1.5/14 cores")
        XCTAssertEqual(text(item(.gpu, in: layout)), "gpu  24%")
        XCTAssertEqual(text(item(.memory, in: layout)), "mem 21.4/36 GB")
        XCTAssertEqual(text(item(.network, in: layout)), "net ↓ 1.2 MB/s ↑  80 KB/s")
        XCTAssertEqual(text(item(.api, in: layout)), "api 24 ms      ")
        XCTAssertEqual(text(item(.linkC, in: layout)), "app  1.9 cores  3.2 GB")
    }

    func testABlockPerCoreRunsFromTheLowestToTheFull() {
        let loads = [0, 0.124, 0.125, 0.25, 0.375, 0.5, 0.625, 0.75, 0.875, 0.999, 1, 0, 0, 0]
        XCTAssertTrue(text(item(.cpu, in: wide(content(figures(loads: loads))))).contains("▁▁▂▃▄▅▆▇███▁▁▁"))
    }

    func testEveryValueKeepsItsWidthFromSmallToLarge() {
        let small = wide(content(figures(loads: [Double](repeating: 0, count: 14), used: 0.1, down: 0, up: 0,
                                         cores: 0, memory: 0.1, gpuPercent: 0), api: .reached(milliseconds: 1)))
        let large = wide(content(figures(loads: [Double](repeating: 1, count: 14), used: 36, down: 1.25e9, up: 999_499,
                                         cores: 14, memory: 36, gpuPercent: 100), api: .reached(milliseconds: 4999)))
        for kind in SystemBarContent.Item.Kind.allCases {
            let (a, b) = (item(kind, in: small), item(kind, in: large))
            XCTAssertEqual(text(a).count, text(b).count, "\(kind): '\(text(a))' and '\(text(b))'")
            XCTAssertEqual(a?.columns, text(a).count, "\(kind) takes the cells it says it takes")
            XCTAssertEqual(b?.columns, text(b).count, "\(kind) takes the cells it says it takes")
        }
        XCTAssertEqual(text(item(.cpu, in: large)), "cpu 100% ██████████████ 14.0/14 cores")
        XCTAssertEqual(text(item(.network, in: small)), "net ↓   0 KB/s ↑   0 KB/s")
        XCTAssertEqual(text(item(.network, in: large)), "net ↓ 1.2 GB/s ↑ 999 KB/s")
    }

    func testARateIsAlwaysEightCells() {
        let cases: [(Double, String)] = [
            (0, "  0 KB/s"), (499, "  0 KB/s"), (80_000, " 80 KB/s"), (999_499, "999 KB/s"), (999_500, "1.0 MB/s"),
            (1_200_000, "1.2 MB/s"), (9_949_999, "9.9 MB/s"), (9_950_000, " 10 MB/s"), (999_499_999, "999 MB/s"),
            (999_500_000, "1.0 GB/s"), (1_250_000_000, "1.2 GB/s"), (12_000_000_000, " 12 GB/s"),
        ]
        for (bytes, expected) in cases {
            let line = text(item(.network, in: wide(content(figures(down: bytes, up: 0)))))
            XCTAssertEqual(line, "net ↓ \(expected) ↑   0 KB/s", "\(bytes) bytes a second")
        }
    }

    func testTheAPIsStatesAreAllAsWideAsItsLongest() {
        for (api, expected) in [(APIReach.checking, "api …          "), (.reached(milliseconds: 24), "api 24 ms      "),
                                (.unreachable, "api unreachable")] {
            XCTAssertEqual(text(item(.api, in: wide(content(figures(), api: api)))), expected)
        }
    }

    func testBeforeTheFirstReadingTheValuesArePendingAtTheirFullWidth() {
        let pending = wide(content(nil, api: .checking))
        XCTAssertEqual(text(item(.cpu, in: pending)), "cpu    … \(noBlocks)   …/14 cores", "the blocks' cells are held")
        XCTAssertEqual(text(item(.gpu, in: pending)), "gpu    …")
        XCTAssertEqual(text(item(.memory, in: pending)), "mem    …/36 GB")
        XCTAssertEqual(text(item(.network, in: pending)), "net ↓        … ↑        …")
        XCTAssertEqual(text(item(.linkC, in: pending)), "app    … cores    … GB")
        let measured = wide(content(figures()))
        for kind in [SystemBarContent.Item.Kind.cpu, .gpu, .memory, .network, .linkC] {
            XCTAssertEqual(item(kind, in: pending)?.columns, item(kind, in: measured)?.columns, "\(kind)")
        }
    }

    func testARefusedReadingShowsADash() {
        let refused = wide(content(figures(loads: nil, used: nil, down: nil, up: nil, cores: nil, memory: nil, gpuPercent: nil)))
        XCTAssertEqual(text(item(.cpu, in: refused)), "cpu    – \(noBlocks)   –/14 cores")
        XCTAssertEqual(text(item(.gpu, in: refused)), "gpu    –")
        XCTAssertEqual(text(item(.memory, in: refused)), "mem    –/36 GB")
        XCTAssertEqual(text(item(.network, in: refused)), "net ↓        – ↑        –")
        XCTAssertEqual(text(item(.linkC, in: refused)), "app    – cores    – GB")
    }

    // MARK: - Mods' lines

    func testAModsLineTakesItsRoomBeforeTheNetworkAndTheAPI() {
        let content = content(figures())
        let all = content.fitting(columns: 500, beside: 37)
        XCTAssertTrue(all.showsModLines)
        XCTAssertEqual(kinds(all), [.cpu, .gpu, .memory, .network, .api, .linkC])
        let own = kinds(all).reduce(0) { $0 + (item($1, in: all)?.columns ?? 0) + SystemBarContent.gap }
        let exact = content.fitting(columns: own + 37, beside: 37)
        XCTAssertEqual(kinds(exact), [.cpu, .gpu, .memory, .network, .api, .linkC])
        XCTAssertEqual(text(item(.cpu, in: exact)), text(item(.cpu, in: all)), "with the cores' blocks")
        let narrower = content.fitting(columns: own + 36, beside: 37)
        XCTAssertTrue(narrower.showsModLines)
        XCTAssertFalse(text(item(.cpu, in: narrower)).contains("▁"))
    }

    func testAModsLineGoesWhereTheMacsProcessorAndMemoryWouldNotFitBesideIt() {
        let content = content(figures())
        let layout = wide(content)
        let blocks = noBlocks.count
        let least = (item(.cpu, in: layout)?.columns ?? 0) - blocks + SystemBarContent.gap
            + (item(.memory, in: layout)?.columns ?? 0) + SystemBarContent.gap + 37
        XCTAssertEqual(kinds(content.fitting(columns: least, beside: 37)), [.cpu, .memory])
        XCTAssertTrue(content.fitting(columns: least, beside: 37).showsModLines)
        let without = content.fitting(columns: least - 1, beside: 37)
        XCTAssertFalse(without.showsModLines)
        XCTAssertEqual(without, content.fitting(columns: least - 1), "its room goes back to linkC's own items")
    }

    func testNoModsLineTakesNoRoom() {
        XCTAssertFalse(content(figures()).fitting(columns: 500).showsModLines)
    }

    // MARK: - Help

    func testTheHelpSaysWhatEachItemCounts() {
        let layout = wide(content(figures(swap: 1.25, pressure: .warning)))
        XCTAssertTrue(item(.memory, in: layout)?.help.contains("Swap used: 1.2 GB") == true, item(.memory, in: layout)?.help ?? "")
        XCTAssertTrue(item(.memory, in: layout)?.help.contains("Memory pressure: warning") == true)
        XCTAssertTrue(item(.network, in: layout)?.help.contains("all traffic on this Mac, not only linkC's") == true)
        XCTAssertEqual(item(.linkC, in: layout)?.help, "linkC and everything it started")
        XCTAssertTrue(item(.cpu, in: layout)?.help.isEmpty == false)
        XCTAssertTrue(item(.api, in: layout)?.help.isEmpty == false)
        let refused = wide(content(figures(swap: nil, pressure: nil)))
        XCTAssertTrue(item(.memory, in: refused)?.help.contains("Swap used: –") == true)
        XCTAssertTrue(item(.memory, in: refused)?.help.contains("Memory pressure: –") == true)
    }

    // MARK: - Tones

    private func tones(_ kind: SystemBarContent.Item.Kind, _ content: SystemBarContent) -> Set<SystemBarContent.Tone> {
        Set(item(kind, in: wide(content))?.spans.map(\.tone) ?? [])
    }

    func testLabelsAreDimAndValuesAreNot() {
        for kind in SystemBarContent.Item.Kind.allCases {
            XCTAssertEqual(tones(kind, content(figures())), [.label, .value], "\(kind)")
        }
        XCTAssertEqual(item(.memory, in: wide(content(figures())))?.spans.first,
                       SystemBarContent.Span(text: "mem ", tone: .label))
    }

    func testABusyMacWarnsFromNinetyPercent() {
        let at = { (load: Double) in self.content(self.figures(loads: [Double](repeating: load, count: 14))) }
        XCTAssertEqual(tones(.cpu, at(0.894)), [.label, .value])
        XCTAssertEqual(tones(.cpu, at(0.896)), [.label, .warning], "it reads 90%")
        XCTAssertEqual(tones(.cpu, at(1)), [.label, .warning])
    }

    func testMemoryIsColouredByPressureNotByHowFullItIs() {
        XCTAssertEqual(tones(.memory, content(figures(used: 35.9, pressure: .normal))), [.label, .value])
        XCTAssertEqual(tones(.memory, content(figures(used: 8, pressure: .warning))), [.label, .warning])
        XCTAssertEqual(tones(.memory, content(figures(used: 8, pressure: .critical))), [.label, .error])
    }

    func testAnUnreachableAPIIsAnError() {
        XCTAssertEqual(tones(.api, content(figures(), api: .unreachable)), [.label, .error])
    }

    // MARK: - Width

    func testANarrowBarDropsWholeItemsByImportanceAndTheBlocksFirst() {
        let content = content(figures())
        let everything = wide(content)
        let columns = { (kind: SystemBarContent.Item.Kind) in self.item(kind, in: everything)!.columns }
        let blocks = 14 + 1
        let cpu = columns(.cpu) - blocks
        let gap = 3
        let steps: [(Int, [SystemBarContent.Item.Kind])] = [
            (cpu, [.cpu]),
            (cpu + gap + columns(.memory), [.cpu, .memory]),
            (cpu + gap + columns(.memory) + gap + columns(.network), [.cpu, .memory, .network]),
            (cpu + gap + columns(.memory) + gap + columns(.network) + gap + columns(.linkC),
             [.cpu, .memory, .network, .linkC]),
            (cpu + gap + columns(.memory) + gap + columns(.network) + gap + columns(.linkC) + gap + columns(.api),
             [.cpu, .memory, .network, .api, .linkC]),
            (cpu + gap + columns(.memory) + gap + columns(.network) + gap + columns(.linkC) + gap + columns(.api) + gap + columns(.gpu),
             [.cpu, .gpu, .memory, .network, .api, .linkC]),
        ]
        var previous: [SystemBarContent.Item.Kind] = []
        for (width, expected) in steps {
            XCTAssertEqual(kinds(content.fitting(columns: width)), expected, "\(width) columns")
            XCTAssertEqual(kinds(content.fitting(columns: width - 1)), previous, "\(width - 1) columns")
            XCTAssertFalse(text(item(.cpu, in: content.fitting(columns: width))).contains("▁"), "no blocks yet")
            previous = expected
        }
        let all = steps.last!.0
        XCTAssertFalse(text(item(.cpu, in: content.fitting(columns: all + blocks - 1))).contains("▁"))
        XCTAssertTrue(text(item(.cpu, in: content.fitting(columns: all + blocks))).contains("▁"))
    }

    func testWhatFitsNeverTakesMoreCellsThanTheBarHas() {
        let content = content(figures())
        for columns in 0...160 {
            let layout = content.fitting(columns: columns)
            let items = layout.leading + [layout.trailing].compactMap { $0 }
            let used = items.map(\.columns).reduce(0, +) + 3 * max(items.count - 1, 0)
            XCTAssertLessThanOrEqual(used, columns, "\(columns) columns")
            for item in items { XCTAssertEqual(item.columns, text(item).count, "\(item.kind) at \(columns)") }
        }
    }

    func testTheSmallestWindowStillShowsTheProcessorAndMemory() {
        // 300 pt less the bar's padding holds about 40 cells of the small font.
        XCTAssertEqual(kinds(content(figures()).fitting(columns: 40)), [.cpu, .memory])
    }

    func testAWindowAtItsFirstSizeShowsTheNetworkToo() {
        // 480 pt less the bar's padding holds 69 cells of the small font.
        XCTAssertEqual(kinds(content(figures()).fitting(columns: 69)), [.cpu, .memory, .network])
    }

    func testTheLinkCItemsHelpSaysHowMuchIsLinkCItself() throws {
        let figures = SystemFigures(coreLoads: nil, memoryUsed: nil, memoryTotal: nil, swapUsed: nil, pressure: nil,
                                    bytesInPerSecond: nil, bytesOutPerSecond: nil, linkCCores: 3.9,
                                    linkCMemory: 11 << 30, appCores: 0.12, appMemory: 1 << 29)
        let content = SystemBarContent(figures: figures, api: .checking, coreCount: 8, memoryTotal: 1 << 34)
        let help = try XCTUnwrap(content.fitting(columns: 500).trailing?.help)
        XCTAssertTrue(help.contains("linkC itself: 0.1 cores, 0.5 GB"), help)
    }
}
