import RecallCore
import SwiftUI

/// Where a piece of text is shown decides which characters could mislead the reader.
enum TextRole {
    /// One argument, path or name. Everything unusual is escaped, line breaks included.
    case single
    /// A shell command. Line breaks are real, everything else unusual is escaped.
    case code
    /// A prompt or description. Right-to-left languages stay readable, hidden characters are still escaped.
    case prose
}

/// Shows control, invisible and direction-changing characters as `\u{202E}`, so what is on screen is what runs.
enum Visible {
    static func mustEscape(_ scalar: Unicode.Scalar, _ role: TextRole) -> Bool {
        if scalar == "\n" { return role == .single }
        if scalar == "\t" { return role != .prose }
        if scalar.isASCII { return scalar.value < 0x20 || scalar.value == 0x7F }
        if scalar.properties.isDefaultIgnorableCodePoint || scalar.value == 0x2800 { return true }
        switch scalar.properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator,
            .paragraphSeparator, .spaceSeparator:
            return true
        default: break
        }
        // Plain right-to-left letters also reorder the digits and punctuation around them.
        let rightToLeft: [ClosedRange<UInt32>] = [
            0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF,
        ]
        return role != .prose && rightToLeft.contains { $0.contains(scalar.value) }
    }

    static func hasHidden(_ text: String, _ role: TextRole) -> Bool {
        runs(text, role).contains(where: \.escaped)
    }

    /// Checks every part of an action by the same rules `ActionDetails` uses to show it.
    static func hasHidden(_ action: Action) -> Bool {
        let single: [String?]
        let other: Bool
        switch action {
        case .reminder: (single, other) = ([], false)
        case .command(let a):
            (single, other) = (
                a.steps.flatMap { $0 } + [a.workingDirectory],
                a.shellCommand.map { hasHidden($0, .code) } ?? false
            )
        case .script(let a): (single, other) = ([a.path, a.workingDirectory] + a.arguments, false)
        case .ai(let a):
            (single, other) = (
                [a.workingDirectory, a.model, a.outputPath] + a.additionalDirectories
                    + a.allowedTools, hasHidden(a.prompt, .prose)
            )
        case .openApp(let a): (single, other) = ([a.app], false)
        case .openURL(let a): (single, other) = ([a.url], false)
        case .file(let a): (single, other) = ([a.path, a.destination], false)
        }
        return other
            || (single + action.environment.flatMap { [$0.name, $0.value] }).contains {
                $0.map { hasHidden($0, .single) } ?? false
            }
    }

    /// Alternating runs of ordinary text and escapes.
    static func runs(_ text: String, _ role: TextRole) -> [(text: String, escaped: Bool)] {
        var runs: [(text: String, escaped: Bool)] = []
        let scalars = Array(text.unicodeScalars)
        var newlines = 0
        var spaces = 0
        for (index, scalar) in scalars.enumerated() {
            // Enough blank space can push the rest of a command far out of sight, so it does not stay blank.
            spaces = scalar == " " ? spaces + 1 : 0
            if scalar == "\n" { newlines += 1 } else if scalar != " " { newlines = 0 }
            // A space at either end of an argument, or a second one in a row, cannot be seen but changes what runs.
            let straySpace =
                role == .single && scalar == " "
                && (index == 0 || index == scalars.count - 1 || scalars[index - 1] == " ")
            let padding = spaces > 24 || (scalar == "\n" && newlines > 3)
            let escaped = straySpace || padding || mustEscape(scalar, role)
            let piece =
                !escaped
                ? String(scalar)
                : scalar == "\n"
                    ? "\\n"
                    : scalar == "\t"
                        ? "\\t" : "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            if let last = runs.last, last.escaped == escaped {
                runs[runs.count - 1].text.unicodeScalars.append(contentsOf: piece.unicodeScalars)
            } else {
                runs.append((piece, escaped))
            }
        }
        return runs
    }

    /// Escapes stand out in colour, so real hidden characters differ from someone typing a backslash.
    static func text(_ text: String, _ role: TextRole) -> AttributedString {
        runs(text, role).reduce(into: AttributedString()) { result, run in
            var piece = AttributedString(run.text)
            if run.escaped {
                piece.foregroundColor = .white
                piece.backgroundColor = .red
            }
            result += piece
        }
    }

    /// Runs at launch in debug builds.
    static func selfCheck() {
        let plain = { (text: String, role: TextRole) in runs(text, role).map(\.text).joined() }
        assert(plain("rm \u{202E}fdp.sh", .code) == "rm \\u{202E}fdp.sh")
        assert(plain("a\nb", .code) == "a\nb" && plain("a\nb", .single) == "a\\nb")
        assert(plain("~/a b/ ", .single) == "~/a b/\\u{20}" && plain(" a  b ", .code) == " a  b ")
        assert(plain("a\r\nb", .code) == "a\\u{D}\nb")
        assert(
            plain("a\u{200B}\u{A0}\u{3164}\u{E0041}", .prose)
                == "a\\u{200B}\\u{A0}\\u{3164}\\u{E0041}")
        assert(
            hasHidden("ls" + String(repeating: "\n", count: 50) + "rm x", .code)
                && hasHidden("ls" + String(repeating: " ", count: 200) + "; rm x", .prose)
                && !hasHidden("a\n\n\nb", .code))
        assert(
            hasHidden(.command(CommandAction(steps: [["/bin/ls", "a\rb"]])))
                && !hasHidden(.command(CommandAction(shellCommand: "a\nb"))))
        assert(
            !hasHidden("Café – 日本 ~/x_y.sh", .single) && hasHidden("שלום", .code)
                && !hasHidden("שלום", .prose))
    }
}
