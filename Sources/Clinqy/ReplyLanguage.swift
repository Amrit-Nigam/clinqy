import Foundation
import NaturalLanguage

/// Choose among voices already offered by macOS. Detection stays local. A short
/// or ambiguous reply falls back to the selected input language or system locale.
enum ReplyLanguage {
    static let key = "preferredReplyVoices"

    static func base(_ id: String) -> String {
        let code = id.replacingOccurrences(of: "_", with: "-").lowercased()
        if code.hasPrefix("zh-") {
            if ["hant", "-hk", "-tw", "-mo"].contains(where: code.contains) { return "zh-Hant" }
            return "zh-Hans"
        }
        return String(code.prefix { $0 != "-" })
    }

    static func fallback(input: String, system: String) -> String {
        switch input.lowercased() {
        case "auto", "": system
        case "hi": "hi-IN"
        case "hinglish": "en-IN"
        case "en": base(system) == "en" ? system : "en-US"
        default: input
        }
    }

    static func detect(_ text: String, fallback: String) -> String {
        let sample = String(text.prefix(1_200))
        let devanagari = sample.range(of: #"[\u0900-\u097F]"#, options: .regularExpression) != nil
        let letters = sample.filter(\.isLetter).count
        if letters >= 10 || devanagari {
            let recognizer = NLLanguageRecognizer()
            recognizer.processString(sample)
            let top = recognizer.languageHypotheses(withMaximum: 2).sorted { $0.value > $1.value }
            if let best = top.first, best.key != .undetermined, best.value >= 0.62,
               best.value - (top.dropFirst().first?.value ?? 0) >= 0.22 {
                let code = best.key.rawValue
                return base(code) == base(fallback) ? fallback : code
            }
        }
        if devanagari { return ["hi", "mr", "ne"].contains(base(fallback)) ? fallback : "hi-IN" }
        return fallback
    }

    static func choose(_ language: String, installed: [String], preferred: [String]) -> String? {
        let variants = installed.filter { base($0) == base(language) }
        for id in [language] + preferred {
            if let exact = variants.first(where: { $0.caseInsensitiveCompare(id.replacingOccurrences(of: "_", with: "-")) == .orderedSame }) {
                return exact
            }
        }
        return variants.first
    }

    static func sample(_ id: String) -> String {
        switch base(id) {
        case "hi": "नमस्ते। आपके नोट्स तैयार हैं। सबसे ज़रूरी बातें सबसे ऊपर हैं।"
        case "bn": "নমস্কার। আপনার নোট তৈরি হয়ে গেছে।"
        case "ta": "வணக்கம். உங்கள் குறிப்புகள் தயாராக உள்ளன."
        case "te": "నమస్కారం. మీ గమనికలు సిద్ధంగా ఉన్నాయి."
        case "mr": "नमस्कार. तुमच्या नोंदी तयार आहेत."
        case "es": "Hola. Tus notas están listas. Encontrarás lo más importante al principio."
        case "fr": "Bonjour. Vos notes sont prêtes. Les points importants sont au début."
        case "de": "Hallo. Deine Notizen sind fertig. Das Wichtigste steht ganz oben."
        case "it": "Ciao. I tuoi appunti sono pronti. Le cose più importanti sono all’inizio."
        case "pt": "Olá. Suas anotações estão prontas. Os pontos principais estão no início."
        case "ja": "こんにちは。メモができました。大切なポイントを最初にまとめました。"
        case "ko": "안녕하세요. 메모가 준비됐어요. 중요한 내용은 맨 위에 있어요."
        case "zh-Hans", "zh": "你好，你的笔记已经整理好了。重点内容放在最前面。"
        case "zh-Hant": "你好，你的筆記已經整理好了。重要的內容放在最前面。"
        case "ar": "مرحبًا. ملاحظاتك جاهزة. ستجد أهم النقاط في البداية."
        case "nl": "Hallo. Je notities zijn klaar. De belangrijkste punten staan bovenaan."
        case "ru": "Здравствуйте. Ваши заметки готовы. Самое важное в начале."
        case "tr": "Merhaba. Notların hazır. Önemli noktalar en başta."
        case "sv": "Hej. Dina anteckningar är klara. Det viktigaste står först."
        case "pl": "Cześć. Twoje notatki są gotowe. Najważniejsze informacje są na początku."
        case "id": "Halo. Catatanmu sudah siap. Poin penting ada di bagian awal."
        case "he": "שלום. ההערות שלך מוכנות. הנקודות החשובות נמצאות בהתחלה."
        case "th": "สวัสดี บันทึกของคุณพร้อมแล้ว ประเด็นสำคัญอยู่ด้านบน"
        case "vi": "Xin chào. Ghi chú của bạn đã sẵn sàng."
        case "uk": "Вітаю. Ваші нотатки готові. Найважливіше на початку."
        case "en": "Hi, it’s Clinqy. Your notes are ready. I’ve put the key decisions at the top."
        default: Locale(identifier: id).localizedString(forIdentifier: id) ?? id
        }
    }
}
