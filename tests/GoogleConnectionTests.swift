import Foundation

@main struct GoogleConnectionTests {
    static func main() throws {
        var checks = 0
        func check(_ ok: Bool, _ message: String) { precondition(ok, message); checks += 1 }
        for (name, args, host) in [
            ("gmail_search", ["query": "from:me+work & subject:news"], "gmail.googleapis.com"),
            ("gmail_read", ["id": "abc123"], "gmail.googleapis.com"),
            ("drive_list", ["query": "name contains 'food'"], "www.googleapis.com"),
            ("sheets_read", ["id": "abc-A_3", "range": "Sales 2026!A1:B7"], "sheets.googleapis.com")
        ] {
            let request = try GoogleConnectionTools.request(tool: name, arguments: args)
            check(request.httpMethod == "GET" && request.url?.host == host && request.url?.scheme == "https", "read-only fixed endpoint")
            check(request.value(forHTTPHeaderField: "Authorization") == nil, "credential-free route")
            if name == "gmail_search" {
                let rawQuery = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.percentEncodedQuery
                check(rawQuery?.contains("%2Bwork%20%26%20") == true, "literal plus and ampersand survive query encoding")
            }
            if name == "drive_list" {
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
                check(query?.contains(.init(name: "orderBy", value: "modifiedTime desc,name")) == true, "Drive list sorts recent files first")
            }
        }
        for (name, args) in [("gmail_read", ["id": "../profile"]), ("sheets_read", ["id": "x", "range": "../myfile"]),
                             ("gmail_search", ["query": "sales", "url": "other"]), ("drive_list", ["cursor": "\n"]), ("gmail_send", [:])] {
            check((try? GoogleConnectionTools.request(tool: name, arguments: args)) == nil, "reject invalid tool arguments")
        }
        let part: [String: Any] = ["mimeType": "text/plain", "body": ["data": "SGVsbG8"]]
        let email: [String: Any] = ["id": "abc", "payload": [
            "headers": [["name": "Subject", "value": "Welcome"]], "parts": [part]]]
        let result = try GoogleConnectionTools.output(tool: "gmail_read", arguments: ["id": "abc"], response: email)
        check(result["subject"] as? String == "Welcome" && result["text"] as? String == "Hello", "MIME text and subject")
        check((try? GoogleConnectionTools.output(tool: "gmail_read", arguments: ["id": "elsewhere"], response: email)) == nil,
              "Gmail response must identify the requested message")
        let excess = String(repeating: "📧/\n", count: 6000)
        let large: [String: Any] = ["id": "large", "payload": [:], "snippet": excess]
        let visible = try GoogleConnectionTools.output(tool: "gmail_read", arguments: ["id": "large"], response: large)
        check(visible["snippetTruncated"] as? Bool == true, "long preview discloses truncation")
        check(excess.hasPrefix(visible["snippet"] as? String ?? "") && !(visible["snippet"] as? String ?? "").isEmpty,
              "bounded preview contains original text")
        let bytes = try JSONSerialization.data(withJSONObject: visible).count
        check(bytes <= 10_000, "preview stays under the JSON result budget")
        print("PASS: \(checks) Google tool checks")
    }
}
