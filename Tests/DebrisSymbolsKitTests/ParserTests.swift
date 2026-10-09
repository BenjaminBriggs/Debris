import Foundation
import Testing

@testable import DebrisSymbolsKit

enum Fixture {
    static func text(_ name: String) throws -> String {
        let url = try #require(
            Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: "txt")
        )
        return try String(contentsOf: url, encoding: .utf8)
    }
}

@Suite struct NMParserTests {
    private let vmaddr: UInt64 = 0x1_0000_0000

    @Test func realShapedOutputKeepsOnlyTextSymbols() throws {
        let symbols = NMParser.parse(try Fixture.text("nm-arm64"), textSegmentVMAddr: vmaddr)
        #expect(symbols == [
            Symbol(offset: 0x0, name: "__mh_execute_header"),
            Symbol(offset: 0x3e50, name: "_helperFunction"),
            Symbol(offset: 0x3f10, name: "_main"),
            Symbol(offset: 0x4000, name: "_duplicateWinner"),
            Symbol(offset: 0x41a0, name: "_$s5MyApp4blowyyF"),
        ])
    }

    @Test func unorderedInputComesBackSortedAscending() {
        let output = """
            0000000100000200 T _second
            0000000100000100 T _first
            0000000100000300 t _third
            """
        let symbols = NMParser.parse(output, textSegmentVMAddr: vmaddr)
        #expect(symbols.map(\.name) == ["_first", "_second", "_third"])
        #expect(symbols.map(\.offset) == [0x100, 0x200, 0x300])
    }

    @Test func externalSymbolWinsOverLocalAtEqualOffsetRegardlessOfOrder() {
        let tFirst = """
            0000000100000100 t _local
            0000000100000100 T _external
            """
        let tSecond = """
            0000000100000100 T _external
            0000000100000100 t _local
            """
        for output in [tFirst, tSecond] {
            let symbols = NMParser.parse(output, textSegmentVMAddr: vmaddr)
            #expect(symbols == [Symbol(offset: 0x100, name: "_external")])
        }
    }

    @Test func equalOffsetSameVisibilityKeepsFirst() {
        let output = """
            0000000100000100 t _one
            0000000100000100 t _two
            """
        let symbols = NMParser.parse(output, textSegmentVMAddr: vmaddr)
        #expect(symbols == [Symbol(offset: 0x100, name: "_one")])
    }

    @Test func addressesBelowVMAddrAreDropped() {
        let output = """
            0000000000000100 t _below
            0000000100000100 T _above
            """
        let symbols = NMParser.parse(output, textSegmentVMAddr: vmaddr)
        #expect(symbols == [Symbol(offset: 0x100, name: "_above")])
    }

    @Test func vmaddrZeroForDylibsKeepsAbsoluteAddresses() {
        let output = "0000000000004000 T _dylibSymbol"
        let symbols = NMParser.parse(output, textSegmentVMAddr: 0)
        #expect(symbols == [Symbol(offset: 0x4000, name: "_dylibSymbol")])
    }

    @Test func localTextSymbolsDistinguishDSYMsFromStrippedBinaries() throws {
        #expect(NMParser.hasLocalTextSymbols(try Fixture.text("nm-arm64")))
        let stripped = """
            0000000100000000 T __mh_execute_header
            0000000100003f10 T _main
                             U _objc_msgSend
            0000000100008010 d __dyld_private
            """
        #expect(NMParser.hasLocalTextSymbols(stripped) == false)
    }

    @Test func namesWithSpacesSurvive() {
        let output = "0000000100004000 t +[Model description]"
        let symbols = NMParser.parse(output, textSegmentVMAddr: vmaddr)
        #expect(symbols == [Symbol(offset: 0x4000, name: "+[Model description]")])
    }
}

@Suite struct DwarfdumpParserTests {
    @Test func multiSliceOutputYieldsOnePairPerSlice() throws {
        let slices = DwarfdumpParser.parse(try Fixture.text("dwarfdump-two-slices"))
        #expect(slices == [
            BinarySlice(
                uuid: UUID(uuidString: "9F0DA0DE-3C7B-3E4F-8F6E-0102030405AB")!,
                arch: "arm64"
            ),
            BinarySlice(
                uuid: UUID(uuidString: "1A2B3C4D-5E6F-3A4B-8C9D-0E1F20304050")!,
                arch: "x86_64"
            ),
        ])
    }

    @Test func malformedLinesAreSkipped() {
        let output = """
            some preamble
            UUID: not-a-uuid (arm64) /path
            UUID: 9F0DA0DE-3C7B-3E4F-8F6E-0102030405AB missing-parens /path
            UUID: 9F0DA0DE-3C7B-3E4F-8F6E-0102030405AB (arm64) /path
            """
        let slices = DwarfdumpParser.parse(output)
        #expect(slices.count == 1)
        #expect(slices.first?.arch == "arm64")
    }
}

@Suite struct OtoolParserTests {
    @Test func extractsTextSegmentVMAddrIgnoringOtherSegments() throws {
        let vmaddr = OtoolParser.textSegmentVMAddr(try Fixture.text("otool-arm64"))
        // __PAGEZERO (0x0) and __DATA (0x100008000) must not win.
        #expect(vmaddr == 0x1_0000_0000)
    }

    @Test func missingTextSegmentYieldsNil() {
        let output = """
            Load command 0
                  cmd LC_SEGMENT_64
              cmdsize 72
              segname __DATA
               vmaddr 0x0000000100008000
            """
        #expect(OtoolParser.textSegmentVMAddr(output) == nil)
    }

    @Test func textSectionEndIsRelativeToTheSegment() throws {
        let output = try Fixture.text("otool-arm64")
        // __text: 0x100003e50 + 0x400 − vmaddr; __stubs must not win.
        #expect(OtoolParser.textSectionEnd(output, textSegmentVMAddr: 0x1_0000_0000) == 0x4250)
    }

    @Test func missingTextSectionYieldsNil() {
        let output = """
            Load command 1
                  cmd LC_SEGMENT_64
              segname __TEXT
               vmaddr 0x0000000100000000
            Section
              sectname __stubs
               segname __TEXT
                  addr 0x0000000100004250
                  size 0x0000000000000060
            """
        #expect(OtoolParser.textSectionEnd(output, textSegmentVMAddr: 0x1_0000_0000) == nil)
    }

    @Test func textSegnameOutsideSegment64IsIgnored() {
        let output = """
            Load command 0
                  cmd LC_ROUTINES_64
              segname __TEXT
               vmaddr 0x0000000000001000
            """
        #expect(OtoolParser.textSegmentVMAddr(output) == nil)
    }
}
