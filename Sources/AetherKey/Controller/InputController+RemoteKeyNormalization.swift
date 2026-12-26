import AppKit
import Foundation

// MARK: - Remote Desktop / Synthetic Key Normalization
extension AetherInputController {
    static let ansiKeyCodeToCharacter: [UInt16: (normal: String, shifted: String)] = [
        0: ("a", "A"), 1: ("s", "S"), 2: ("d", "D"), 3: ("f", "F"),
        4: ("h", "H"), 5: ("g", "G"), 6: ("z", "Z"), 7: ("x", "X"),
        8: ("c", "C"), 9: ("v", "V"), 11: ("b", "B"), 12: ("q", "Q"),
        13: ("w", "W"), 14: ("e", "E"), 15: ("r", "R"), 16: ("y", "Y"),
        17: ("t", "T"), 18: ("1", "!"), 19: ("2", "@"), 20: ("3", "#"),
        21: ("4", "$"), 22: ("6", "^"), 23: ("5", "%"), 24: ("=", "+"),
        25: ("9", "("), 26: ("7", "&"), 27: ("-", "_"), 28: ("8", "*"),
        29: ("0", ")"), 30: ("]", "}"), 31: ("o", "O"), 32: ("u", "U"),
        33: ("[", "{"), 34: ("i", "I"), 35: ("p", "P"), 36: ("\r", "\r"),
        37: ("l", "L"), 38: ("j", "J"), 39: ("'", "\""), 40: ("k", "K"),
        41: (";", ":"), 42: ("\\", "|"), 43: (",", "<"), 44: ("/", "?"),
        45: ("n", "N"), 46: ("m", "M"), 47: (".", ">"), 48: ("\t", "\u{19}"),
        49: (" ", " "), 50: ("`", "~"), 51: ("\u{7F}", "\u{7F}"), 53: ("\u{1B}", "\u{1B}"),
        65: (".", "."), 67: ("*", "*"), 69: ("+", "+"), 75: ("/", "/"),
        76: ("\r", "\r"), 78: ("-", "-"), 81: ("=", "="),
        82: ("0", "0"), 83: ("1", "1"), 84: ("2", "2"), 85: ("3", "3"),
        86: ("4", "4"), 87: ("5", "5"), 88: ("6", "6"), 89: ("7", "7"),
        91: ("8", "8"), 92: ("9", "9")
    ]

    static let shiftPunctuationMap: [Character: String] = [
        "1": "!", "2": "@", "3": "#", "4": "$", "5": "%",
        "6": "^", "7": "&", "8": "*", "9": "(", "0": ")",
        "-": "_", "=": "+", "[": "{", "]": "}", "\\": "|",
        ";": ":", "'": "\"", ",": "<", ".": ">", "/": "?", "`": "~"
    ]

    static let numpadKeyCodes: Set<UInt16> = [65, 67, 69, 75, 78, 81, 82, 83, 84, 85, 86, 87, 88, 89, 91, 92]
    static let numpadOperatorKeyCodes: Set<UInt16> = [65, 67, 69, 75, 78, 81]

    static func effectiveCharacters(for event: NSEvent) -> String? {
        if let chars = event.characters, !chars.isEmpty {
            return chars
        }
        let flags = event.modifierFlags
        guard flags.intersection([.command, .control, .option]).isEmpty else {
            return nil
        }
        let isShift = flags.contains(.shift)
        let isCaps = flags.contains(.capsLock)
        if let base = event.charactersIgnoringModifiers, !base.isEmpty {
            if base.count == 1, let ch = base.first, ch.isASCII {
                if ch.isLetter {
                    let uppercase = (isShift != isCaps)
                    return uppercase ? String(ch).uppercased() : String(ch).lowercased()
                }
                if isShift, let shifted = shiftPunctuationMap[ch] {
                    return shifted
                }
            }
            return base
        }
        if let mapped = ansiKeyCodeToCharacter[event.keyCode] {
            if mapped.normal.count == 1, let ch = mapped.normal.first, ch.isASCII && ch.isLetter {
                let uppercase = (isShift != isCaps)
                return uppercase ? mapped.shifted : mapped.normal
            }
            return isShift ? mapped.shifted : mapped.normal
        }
        return nil
    }

    static func effectiveKeyCode(for event: NSEvent, characters: String?) -> UInt16 {
        if let chars = characters, !chars.isEmpty {
            if chars == " " { return 49 }
            if chars == "\r" || chars == "\n" || chars == "\u{03}" { return 36 }
            if chars == "\u{7F}" || chars == "\u{08}" { return 51 }
            if chars == "\u{1B}" { return 53 }
            if chars == "\t" || chars == "\u{19}" { return 48 }
            if chars.unicodeScalars.count == 1, let scalar = chars.unicodeScalars.first {
                switch scalar.value {
                case 0xF700: return 126 // Up
                case 0xF701: return 125 // Down
                case 0xF702: return 123 // Left
                case 0xF703: return 124 // Right
                case 0xF728: return 117 // Forward Delete
                case 0xF729: return 115 // Home
                case 0xF72B: return 119 // End
                case 0xF72C: return 116 // Page Up
                case 0xF72D: return 121 // Page Down
                default: break
                }
            }
        }
        if event.keyCode == 0 {
            if let chars = characters, chars.count == 1, let ch = chars.first {
                switch ch {
                case "-": return 27
                case "=": return 24
                case ",": return 43
                case ".": return 47
                case ";": return 41
                case "[": return 33
                case "]": return 30
                default: break
                }
            }
            let flags = event.modifierFlags
            if flags.contains(.control) || flags.contains(.option),
               let base = event.charactersIgnoringModifiers?.lowercased() {
                switch base {
                case ".": return 47
                case "f": return 3
                case "v": return 9
                case "e": return 14
                case "p": return 35
                case "u": return 32
                default: break
                }
            }
        }
        return event.keyCode
    }

    static func isPrivateUseFunctionKey(_ text: String) -> Bool {
        let scalars = text.unicodeScalars
        return !scalars.isEmpty && scalars.allSatisfy { (0xF700...0xF8FF).contains($0.value) }
    }

    static func isValidSelectionRange(_ selection: NSRange) -> Bool {
        selection.location != NSNotFound
            && selection.location >= 0
            && selection.location < 10_000_000
            && selection.length >= 0
    }
}
