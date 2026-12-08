import XCTest
@testable import AearCore

final class TranscriptTextTests: XCTestCase {
    private func piece(_ text: String, _ startMS: Int64, _ endMS: Int64) -> TimedPiece {
        TimedPiece(text: text, startMS: startMS, endMS: endMS)
    }

    // MARK: - normalize

    func testNormalizeDropsSpacesNextToChinese() {
        XCTAssertEqual(TranscriptText.normalize("今天下午 3点开会 ，讨论一下项目的进度。"), "今天下午3点开会，讨论一下项目的进度。")
    }

    func testNormalizeDropsSpacesNextToFullWidthPunctuation() {
        XCTAssertEqual(TranscriptText.normalize("价格： 100元 ， 对吧？"), "价格：100元，对吧？")
    }

    func testNormalizeKeepsSingleSpaceBetweenLatinWords() {
        XCTAssertEqual(TranscriptText.normalize("hello   world"), "hello world")
    }

    func testNormalizeTrimsEnds() {
        XCTAssertEqual(TranscriptText.normalize(" \n 你好 \n"), "你好")
    }

    // MARK: - spokenText

    func testSpokenTextLeavesOutPunctuation() {
        XCTAssertEqual(TranscriptText.spokenText("你好，world！ 3:00"), "你好world300")
        XCTAssertEqual(TranscriptText.spokenText("，。！"), "")
    }

    // MARK: - sentences

    /// Run timings as SpeechTranscriber reports them for 「今天下午三点开会，讨论一下项目的进度，记得…」.
    /// A comma inside an ordinary-length sentence does not split it.
    func testKeepsOrdinarySentenceWhole() {
        let pieces = [
            piece("今", 0, 240), piece("天", 240, 420), piece("下", 420, 600), piece("午", 600, 780),
            piece(" 3点", 780, 1440), piece("开会", 1440, 2100), piece("，", 2100, 2220),
            piece("讨论", 2220, 2760), piece("一下", 2760, 3300), piece("项目", 3300, 3840),
            piece("的", 3840, 3900), piece("进度", 3900, 4080), piece(" 。", 4080, 4380),
            piece("记", 4380, 4560), piece("得", 4560, 4740), piece("把", 4740, 4920),
            piece("设计", 4920, 5460), piece("文档", 5460, 6000), piece("发", 6000, 6180),
            piece("给", 6180, 6360), piece("大家", 6360, 6660), piece("。", 6660, 6820),
        ]

        let sentences = TranscriptText.sentences(from: pieces, endMS: 6820)

        XCTAssertEqual(sentences.count, 2)
        XCTAssertEqual(sentences[0], TranscribedSegment(startMS: 0, endMS: 4380, text: "今天下午3点开会，讨论一下项目的进度。"))
        XCTAssertEqual(sentences[1], TranscribedSegment(startMS: 4380, endMS: 6820, text: "记得把设计文档发给大家。"))
    }

    func testKeepsShortCommaInsideOneSentence() {
        let pieces = [piece("先聊到这里", 0, 1200), piece("，", 1200, 1320), piece("下午见", 1320, 2400), piece("。", 2400, 2500)]

        let sentences = TranscriptText.sentences(from: pieces, endMS: 2500)

        XCTAssertEqual(sentences, [TranscribedSegment(startMS: 0, endMS: 2500, text: "先聊到这里，下午见。")])
    }

    func testCutsAtCommaOnceSentenceIsLong() {
        let length = Int64(TranscriptText.commaSplitLength)
        var pieces: [TimedPiece] = []
        for index in 0..<length {
            pieces.append(piece("字", index * 100, index * 100 + 100))
        }
        let commaStart = length * 100
        pieces += [piece("，", commaStart, commaStart + 100), piece("后面还有", commaStart + 100, commaStart + 500), piece("。", commaStart + 500, commaStart + 600)]

        let sentences = TranscriptText.sentences(from: pieces, endMS: commaStart + 600)

        XCTAssertEqual(sentences.map(\.text), [String(repeating: "字", count: TranscriptText.commaSplitLength) + "，", "后面还有。"])
        XCTAssertEqual(sentences[0].startMS, 0)
        XCTAssertEqual(sentences[0].endMS, commaStart + 100)
        XCTAssertEqual(sentences[1].endMS, commaStart + 600)
    }

    func testPunctuationOnlyDraftIsSkipped() {
        let pieces = [piece("。", 0, 100), piece("你好", 100, 600), piece("。", 600, 700)]

        let sentences = TranscriptText.sentences(from: pieces, endMS: 700)

        XCTAssertEqual(sentences, [TranscribedSegment(startMS: 100, endMS: 700, text: "你好。")])
    }

    func testSentenceWithoutTerminatorRunsToEndTime() {
        let pieces = [piece("啊", 1000, 1100)]

        let sentences = TranscriptText.sentences(from: pieces, endMS: 900)

        XCTAssertEqual(sentences, [TranscribedSegment(startMS: 1000, endMS: 1100, text: "啊")])
    }

    func testEmptyInputGivesNoSentences() {
        XCTAssertEqual(TranscriptText.sentences(from: [], endMS: 1000), [])
        XCTAssertEqual(TranscriptText.sentences(from: [piece("，", 0, 100)], endMS: 1000), [])
    }

    func testSentencesTileTheUtterance() {
        let pieces = [piece("第一句。", 500, 1500), piece("第二句！", 1500, 2600), piece("第三句？", 2600, 3900)]

        let sentences = TranscriptText.sentences(from: pieces, endMS: 3900)

        XCTAssertEqual(sentences.map(\.text), ["第一句。", "第二句！", "第三句？"])
        XCTAssertEqual(sentences.map(\.startMS), [500, 1500, 2600])
        XCTAssertEqual(sentences.map(\.endMS), [1500, 2600, 3900])
    }

    // MARK: - long stretches without punctuation

    func testAPauseEndsASentenceWithoutPunctuation() {
        var pieces: [TimedPiece] = []
        for index in 0..<20 {
            pieces.append(piece("字", Int64(index) * 200, Int64(index) * 200 + 200))
        }
        let silence = Int64(20 * 200)
        for index in 0..<20 {
            let start = silence + 1000 + Int64(index) * 200
            pieces.append(piece("话", start, start + 200))
        }

        let sentences = TranscriptText.sentences(from: pieces, endMS: silence + 1000 + 4000)

        XCTAssertEqual(sentences.map(\.text), [String(repeating: "字", count: 20), String(repeating: "话", count: 20)])
        XCTAssertEqual(sentences[1].startMS, silence + 1000)
    }

    func testShortGapsInsideTalkDoNotSplit() {
        let pieces = [piece("今天", 0, 400), piece("下午", 900, 1300), piece("开会", 1700, 2200)]

        let sentences = TranscriptText.sentences(from: pieces, endMS: 2200)

        XCTAssertEqual(sentences.map(\.text), ["今天下午开会"])
    }

    func testLongUnpunctuatedRunIsCutAtTheLimit() {
        var pieces: [TimedPiece] = []
        for index in 0..<120 {
            pieces.append(piece("字", Int64(index) * 100, Int64(index) * 100 + 100))
        }
        let limit = TranscriptText.maxSentenceLength

        let sentences = TranscriptText.sentences(from: pieces, endMS: 12_000)

        XCTAssertEqual(sentences.map(\.text.count), [limit, limit, 120 - 2 * limit])
        XCTAssertEqual(sentences[1].startMS, Int64(limit) * 100)
        XCTAssertEqual(sentences[2].startMS, Int64(2 * limit) * 100)
    }

    // MARK: - pauses found in the audio

    /// Timings as SpeechTranscriber reports 「安全培训。大家记得」: the silence sits inside 大.
    func testPauseHandedToTheNextCharacterCutsBeforeIt() {
        let pieces = [
            piece("两点有一个安全", 0, 3000), piece("培", 3000, 3180), piece("训", 3180, 3360),
            piece("大", 3360, 4020), piece("家", 4020, 4200), piece("记得留时间", 4200, 5000),
        ]

        let sentences = TranscriptText.sentences(from: pieces, endMS: 5000, pauses: [PauseSpan(startMS: 3460, endMS: 3760)])

        XCTAssertEqual(sentences.map(\.text), ["两点有一个安全培训", "大家记得留时间"])
        XCTAssertEqual(sentences[1].startMS, 3360)
    }

    /// 「我刚才我刚才」 said softly: the recogniser stretches 才 into the silence after it.
    func testPieceEndingInsideThePauseStaysBeforeIt() {
        let pieces = [
            piece("我", 0, 300), piece("刚", 300, 600), piece("才", 600, 960),
            piece("我", 960, 1440), piece("刚", 1440, 1800), piece("才", 1800, 2100),
        ]

        let sentences = TranscriptText.sentences(from: pieces, endMS: 2100, pauses: [PauseSpan(startMS: 700, endMS: 1580)])

        XCTAssertEqual(sentences.map(\.text), ["我刚才", "我刚才"])
    }

    func testPauseInsidePunctuationStaysWithWhatPrecedesIt() {
        let pieces = [piece("各位同事大家上午好", 0, 2000), piece("，", 2000, 2480), piece("今天开会", 2480, 3400)]

        let sentences = TranscriptText.sentences(from: pieces, endMS: 3400, pauses: [PauseSpan(startMS: 2160, endMS: 2460)])

        XCTAssertEqual(sentences.map(\.text), ["各位同事大家上午好，", "今天开会"])
        XCTAssertEqual(sentences[1].startMS, 2480)
    }

    func testShortClauseBeforeAPauseIsNotCutOff() {
        // 「第二，这周的重点是重做设置页」: 「第二」 must not become a line of its own.
        let pieces = [piece("第二", 0, 400), piece("这周的重点", 400, 1200), piece("是重做设置页", 1200, 2200)]

        let sentences = TranscriptText.sentences(from: pieces, endMS: 2200, pauses: [PauseSpan(startMS: 420, endMS: 700)])

        XCTAssertEqual(sentences.map(\.text), ["第二这周的重点是重做设置页"])
    }

    func testLongPauseCutsWhateverCameBefore() {
        let pieces = [piece("第二", 0, 400), piece("这周的重点", 400, 1200), piece("是重做设置页", 1200, 2200)]

        let sentences = TranscriptText.sentences(from: pieces, endMS: 2200, pauses: [PauseSpan(startMS: 420, endMS: 1020)])

        XCTAssertEqual(sentences.map(\.text), ["第二", "这周的重点是重做设置页"])
        XCTAssertEqual(sentences[1].startMS, 400)
    }

    func testPunctuationStillCutsWithPausesAround() {
        let pieces = [piece("先聊到这里", 0, 1200), piece("，", 1200, 1320), piece("下午见", 1320, 2400), piece("。", 2400, 2500)]

        // A pause after the full stop has nothing to cut: the next piece is a new utterance anyway.
        let sentences = TranscriptText.sentences(from: pieces, endMS: 2500, pauses: [PauseSpan(startMS: 2500, endMS: 3000)])

        XCTAssertEqual(sentences, [TranscribedSegment(startMS: 0, endMS: 2500, text: "先聊到这里，下午见。")])
    }
}
