import Foundation

enum ReplySpeechTests {
    static func run(_ check: (Bool, String) -> Void) {
        let triple = String(repeating: "\u{60}", count: 3)
        let quadruple = triple + "\u{60}"
        let fenced = "Before.\r\n~~~text\r\nOMIT-TILDE\r\n~~~\r\nBetween.\n\(quadruple)swift\nOMIT-LONG\n\(triple)\nOMIT-AFTER-SHORTER-CLOSER\n\(quadruple)\nAfter."
        let spoken = ReplySpeech.prepare(fenced, automatic: false)
        check(spoken == "Before. Between. After.", "Speech skips both fence styles and honors opening fence length")
        let unfinished = ReplySpeech.prepare("Visible text.\n~~~\nOMIT-UNFINISHED", automatic: false)
        check(unfinished == "Visible text.", "Speech skips an unfinished code fence")
        check(ReplySpeech.prepare("\(triple)\nsample code\n\(triple)", automatic: false).isEmpty,
              "A reply with only code does not create an English interjection")

        let markup = "Read [the guide](https://example.test/path(a)) and [local notes](/private/example). See <https://example.test/autolink> or https://example.test/simple."
        let links = ReplySpeech.prepare(markup, automatic: false)
        check(links.contains("the guide") && links.contains("local notes"), "Keep the visible labels of Markdown links")
        check(!links.contains("example.test") && !links.contains("/private/"), "Skip nested, relative and bare link destinations")
        let reference = ReplySpeech.prepare("Find [the guide][g].\n\n[g]: https://example.test/hidden", automatic: false)
        check(reference.contains("the guide") && !reference.contains("example.test"), "Reference links keep the spoken label only")

        let table = "## Scores\n\n| Team | Score |\n| --- | ---: |\n| Blue | 40 |\n| Green | 35 |"
        let scores = ReplySpeech.prepare(table, automatic: false)
        check(scores == "Scores. Team, Score. Blue, 40. Green, 35.", "Read Markdown tables with column and row pauses")
        let incomplete = ReplySpeech.prepare("| Team | Score |\n| --- | --- |\n| Green | 35 | pending |", automatic: false)
        check(incomplete == "Team, Score. Green, 35, pending.", "Read malformed table rows without separator syntax or dropped values")
        let protected = ReplySpeech.prepare("Public summary.\n~~~\npassword=EXAMPLEVALUE\n~~~", automatic: false)
        check(protected.contains("private information") && !protected.contains("EXAMPLEVALUE"),
              "The privacy guard runs before excluding code")
        let formatted = ReplySpeech.prepare("Your **verification** code is 123456.", automatic: false)
        check(formatted.contains("private information") && !formatted.contains("123456"),
              "Markdown styling cannot hide a private-information indicator")

        let hindi = "पहला वाक्य पूरा है। " + String(repeating: "अगली जानकारी ", count: 70)
        let shortened = ReplySpeech.prepare(hindi, automatic: true)
        check(shortened == "पहला वाक्य पूरा है।…", "Trim using a Hindi sentence boundary without adding English words")
        let japanese = "ここまで説明しました。 " + String(repeating: "次の長い説明です", count: 65)
        check(ReplySpeech.prepare(japanese, automatic: true) == "ここまで説明しました。…",
              "Truncate Japanese at full-width sentence punctuation")
        let decimal = "The first sentence is complete. The rest describes 12.5 items in " + String(repeating: "another scenario ", count: 55)
        check(ReplySpeech.prepare(decimal, automatic: true) == "The first sentence is complete.…",
              "A decimal period does not become a sentence boundary")
    }
}
