import Foundation

/// A JSON value with the distinctions a rule pack needs: integers apart from other numbers, booleans apart from
/// numbers, object keys in file order.
indirect enum PackJSON: Equatable {
    case object([(key: String, value: PackJSON)])
    case array([PackJSON])
    case string(String)
    case integer(Int64)
    /// Any other number (a fraction, an exponent, or an integer that does not fit `Int64`).
    case number(String)
    case bool(Bool)
    case null

    static func == (a: PackJSON, b: PackJSON) -> Bool {
        switch (a, b) {
        case (.object(let x), .object(let y)):
            x.count == y.count && zip(x, y).allSatisfy { $0.key == $1.key && $0.value == $1.value }
        case (.array(let x), .array(let y)): x == y
        case (.string(let x), .string(let y)): x == y
        case (.integer(let x), .integer(let y)): x == y
        case (.number(let x), .number(let y)): x == y
        case (.bool(let x), .bool(let y)): x == y
        case (.null, .null): true
        default: false
        }
    }

    var typeName: String {
        switch self {
        case .object: "object"
        case .array: "array"
        case .string: "string"
        case .integer, .number: "number"
        case .bool: "boolean"
        case .null: "null"
        }
    }

    struct ParseError: Error, Equatable {
        let message: String
        /// JSON path of the value being read when parsing stopped.
        let path: String
    }

    /// Parses RFC 8259 JSON strictly: one value, nothing after it, no duplicate key in an object (the file must say
    /// one thing to its reviewer and to the loader), at most 32 levels deep.
    static func parse(_ bytes: [UInt8]) throws(ParseError) -> PackJSON {
        var p = Parser(bytes: bytes)
        p.skipSpace()
        let value = try p.value(path: "$", depth: 0)
        p.skipSpace()
        guard p.i == bytes.count else { throw ParseError(message: "unexpected text after the JSON value", path: "$") }
        return value
    }

    private struct Parser {
        let bytes: [UInt8]
        var i = 0

        mutating func skipSpace() {
            while i < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[i]) { i += 1 }
        }

        func fail(_ message: String, _ path: String) -> ParseError {
            // 1-based line number of the current offset helps an author find the spot.
            let line = bytes[..<min(i, bytes.count)].filter { $0 == 0x0A }.count + 1
            return ParseError(message: "\(message) (line \(line))", path: path)
        }

        mutating func value(path: String, depth: Int) throws(ParseError) -> PackJSON {
            guard depth < 32 else { throw fail("nested too deeply", path) }
            guard i < bytes.count else { throw fail("unexpected end of file", path) }
            switch bytes[i] {
            case UInt8(ascii: "{"): return try object(path: path, depth: depth)
            case UInt8(ascii: "["): return try array(path: path, depth: depth)
            case UInt8(ascii: "\""): return .string(try string(path: path))
            case UInt8(ascii: "t"): try literal("true", path); return .bool(true)
            case UInt8(ascii: "f"): try literal("false", path); return .bool(false)
            case UInt8(ascii: "n"): try literal("null", path); return .null
            case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"): return try number(path: path)
            default: throw fail("unexpected character", path)
            }
        }

        mutating func literal(_ word: String, _ path: String) throws(ParseError) {
            let w = Array(word.utf8)
            guard bytes.count - i >= w.count, Array(bytes[i..<i + w.count]) == w else {
                throw fail("unexpected character", path)
            }
            i += w.count
        }

        mutating func object(path: String, depth: Int) throws(ParseError) -> PackJSON {
            i += 1
            var members: [(key: String, value: PackJSON)] = []
            var seen: Set<String> = []
            skipSpace()
            if i < bytes.count, bytes[i] == UInt8(ascii: "}") {
                i += 1
                return .object(members)
            }
            while true {
                skipSpace()
                guard i < bytes.count, bytes[i] == UInt8(ascii: "\"") else { throw fail("expected a key", path) }
                let key = try string(path: path)
                let child = PackJSON.childPath(path, key)
                // Keys are compared as Swift strings: canonically equivalent spellings are the same key.
                guard seen.insert(key).inserted else { throw fail("duplicate key \"\(key)\"", child) }
                skipSpace()
                guard i < bytes.count, bytes[i] == UInt8(ascii: ":") else { throw fail("expected ':'", child) }
                i += 1
                skipSpace()
                members.append((key, try value(path: child, depth: depth + 1)))
                skipSpace()
                guard i < bytes.count else { throw fail("unexpected end of file", path) }
                if bytes[i] == UInt8(ascii: ",") {
                    i += 1
                    continue
                }
                guard bytes[i] == UInt8(ascii: "}") else { throw fail("expected ',' or '}'", path) }
                i += 1
                return .object(members)
            }
        }

        mutating func array(path: String, depth: Int) throws(ParseError) -> PackJSON {
            i += 1
            var items: [PackJSON] = []
            skipSpace()
            if i < bytes.count, bytes[i] == UInt8(ascii: "]") {
                i += 1
                return .array(items)
            }
            while true {
                skipSpace()
                items.append(try value(path: "\(path)[\(items.count)]", depth: depth + 1))
                skipSpace()
                guard i < bytes.count else { throw fail("unexpected end of file", path) }
                if bytes[i] == UInt8(ascii: ",") {
                    i += 1
                    continue
                }
                guard bytes[i] == UInt8(ascii: "]") else { throw fail("expected ',' or ']'", path) }
                i += 1
                return .array(items)
            }
        }

        mutating func hex4(_ path: String) throws(ParseError) -> UInt32 {
            guard bytes.count - i >= 4 else { throw fail("bad \\u escape", path) }
            var v: UInt32 = 0
            for _ in 0..<4 {
                let c = bytes[i]
                let d: UInt32
                switch c {
                case UInt8(ascii: "0")...UInt8(ascii: "9"): d = UInt32(c - UInt8(ascii: "0"))
                case UInt8(ascii: "a")...UInt8(ascii: "f"): d = UInt32(c - UInt8(ascii: "a") + 10)
                case UInt8(ascii: "A")...UInt8(ascii: "F"): d = UInt32(c - UInt8(ascii: "A") + 10)
                default: throw fail("bad \\u escape", path)
                }
                v = v * 16 + d
                i += 1
            }
            return v
        }

        mutating func string(path: String) throws(ParseError) -> String {
            i += 1
            var out: [UInt8] = []
            while true {
                guard i < bytes.count else { throw fail("unterminated string", path) }
                let c = bytes[i]
                if c == UInt8(ascii: "\"") {
                    i += 1
                    break
                }
                if c < 0x20 { throw fail("control character in a string", path) }
                if c != UInt8(ascii: "\\") {
                    out.append(c)
                    i += 1
                    continue
                }
                i += 1
                guard i < bytes.count else { throw fail("unterminated string", path) }
                let e = bytes[i]
                i += 1
                switch e {
                case UInt8(ascii: "\""): out.append(0x22)
                case UInt8(ascii: "\\"): out.append(0x5C)
                case UInt8(ascii: "/"): out.append(0x2F)
                case UInt8(ascii: "b"): out.append(0x08)
                case UInt8(ascii: "f"): out.append(0x0C)
                case UInt8(ascii: "n"): out.append(0x0A)
                case UInt8(ascii: "r"): out.append(0x0D)
                case UInt8(ascii: "t"): out.append(0x09)
                case UInt8(ascii: "u"):
                    var v = try hex4(path)
                    if (0xD800...0xDBFF).contains(v) {
                        guard bytes.count - i >= 2, bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "u")
                        else { throw fail("lone surrogate in \\u escape", path) }
                        i += 2
                        let low = try hex4(path)
                        guard (0xDC00...0xDFFF).contains(low) else { throw fail("lone surrogate in \\u escape", path) }
                        v = 0x10000 + ((v - 0xD800) << 10) + (low - 0xDC00)
                    } else if (0xDC00...0xDFFF).contains(v) {
                        throw fail("lone surrogate in \\u escape", path)
                    }
                    guard let scalar = Unicode.Scalar(v) else { throw fail("bad \\u escape", path) }
                    out += Array(String(Character(scalar)).utf8)
                default: throw fail("bad escape", path)
                }
            }
            // The whole file was checked as UTF-8 before parsing, and escapes produce valid UTF-8.
            return String(decoding: out, as: UTF8.self)
        }

        mutating func number(path: String) throws(ParseError) -> PackJSON {
            let start = i
            var integral = true
            if bytes[i] == UInt8(ascii: "-") { i += 1 }
            func digits(_ p: inout Parser) -> Int {
                let s = p.i
                while p.i < p.bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(p.bytes[p.i]) { p.i += 1 }
                return p.i - s
            }
            guard i < bytes.count else { throw fail("bad number", path) }
            if bytes[i] == UInt8(ascii: "0") {
                i += 1
            } else if digits(&self) == 0 {
                throw fail("bad number", path)
            }
            if i < bytes.count, bytes[i] == UInt8(ascii: ".") {
                integral = false
                i += 1
                guard digits(&self) > 0 else { throw fail("bad number", path) }
            }
            if i < bytes.count, bytes[i] == UInt8(ascii: "e") || bytes[i] == UInt8(ascii: "E") {
                integral = false
                i += 1
                if i < bytes.count, bytes[i] == UInt8(ascii: "+") || bytes[i] == UInt8(ascii: "-") { i += 1 }
                guard digits(&self) > 0 else { throw fail("bad number", path) }
            }
            let text = String(decoding: bytes[start..<i], as: UTF8.self)
            if integral, let v = Int64(text) { return .integer(v) }
            return .number(text)
        }
    }

    /// `$.key`, or `$["odd key"]` for a key that is not a plain identifier.
    static func childPath(_ parent: String, _ key: String) -> String {
        let plain =
            !key.isEmpty
            && key.unicodeScalars.allSatisfy {
                ($0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil)) || $0 == "_"
                    || $0 == "$"
            }
        if plain { return "\(parent).\(key)" }
        let escaped = key.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\(parent)[\"\(escaped)\"]"
    }
}
