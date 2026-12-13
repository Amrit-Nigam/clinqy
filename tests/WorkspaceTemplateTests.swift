import Foundation

enum WorkspaceTemplateTests {
    static func run(_ check: (Bool, String) -> Void) {
        let plain = try! WorkspaceTemplate("Explain f(x) = {x + 1}.")
        check(plain.fields.isEmpty && plain.preview(values: [:]).text == "Explain f(x) = {x + 1}.",
              "any plain saved note can be used as a template")

        let template = try! WorkspaceTemplate("Hi {{ name }}.\nDraw {{चित्र-विषय}} for {{name}}.")
        check(template.fields == ["name", "चित्र-विषय"], "fields are unique and retain first appearance order")
        let missing = template.preview(values: ["name": "Sam", "चित्र-विषय": "  "])
        check(missing.issue == .missing("चित्र-विषय") && missing.text == "Hi Sam.\nDraw {{चित्र-विषय}} for Sam.",
              "show repeated substitutions and the missing field before use")
        let literal = template.preview(values: ["name": " $1 {{another}} ", "चित्र-विषय": "/schedule\n🌻"])
        check(literal.issue == nil && literal.text == "Hi  $1 {{another}} .\nDraw /schedule\n🌻 for  $1 {{another}} .",
              "field content is literal, including newlines, dollar signs and template syntax")

        for text in ["{{unterminated", "stray }}", "{{outer{{inner}}}}", "{{ }}", "{{9field}}", "{{first\nlast}}", "{{a.b}}"] {
            do {
                _ = try WorkspaceTemplate(text)
                check(false, "reject malformed template markers")
            } catch {
                check(error as? WorkspaceTemplate.Failure == .malformed, "reject malformed template markers")
            }
        }
        check((try? WorkspaceTemplate(" \n\t ")) == nil, "reject an empty template")
        check((try? WorkspaceTemplate(String(repeating: "x", count: WorkspaceTemplate.limit + 1))) == nil,
              "bound the source before parsing")
        let repeatField = try! WorkspaceTemplate("{{value}}{{value}}")
        check(repeatField.preview(values: ["value": String(repeating: "x", count: WorkspaceTemplate.limit / 2 + 1)]).issue == .oversize,
              "count every repeated substitution toward the expanded size")

        let sensitive = try! WorkspaceTemplate("password={{key}}")
        let blocked = sensitive.preview(values: ["key": "not-a-real-secret"])
        check(blocked.issue == .credentials && blocked.text == nil, "validate credentials assembled in the expanded request")
        let blockedField = repeatField.preview(values: ["value": "token=fixture-only-secret"])
        check(blockedField.issue == .credentials && blockedField.text == nil, "hide unsafe values from the preview")
        check((try? WorkspaceTemplate("password=fixture-only-secret")) == nil, "reject a credential already in the source")
    }
}
