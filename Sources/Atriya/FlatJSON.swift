import Foundation

/// JSON read without a limit on how deep it nests – for MetricKit's reports.
///
/// MetricKit nests every caller in the `subFrames` of the frame it called, two levels per
/// frame. `JSONSerialization` and `JSONDecoder` refuse more than 512 levels and so lose the
/// whole report once one of its threads is about 250 frames deep – SwiftUI stacks often are,
/// and a crash in runaway recursion goes far deeper. This reader keeps every value in one flat
/// list and refers to the elements of arrays and objects by their place in it, so neither
/// reading nor releasing a document recurses, however deep it nests.
struct FlatJSON: Sendable {
    fileprivate enum Node: Sendable {
        case null
        case bool(Bool)
        case int(Int)
        case double(Double)
        case string(String)
        case array([Int])
        case object([String: Int])
    }

    private let nodes: [Node]

    /// `nil` if the data isn't JSON.
    init?(_ data: Data) {
        var reader = Reader(data)
        guard let nodes = reader.read() else { return nil }
        self.nodes = nodes
    }

    /// The top-level value.
    var root: Value { Value(document: self, index: 0) }

    /// A value of the document. What doesn't match the type asked for reads as `nil`.
    struct Value: Sendable {
        fileprivate let document: FlatJSON
        fileprivate let index: Int

        private var node: Node { document.nodes[index] }

        /// A member of an object.
        subscript(key: String) -> Value? {
            guard case .object(let members) = node, let member = members[key] else { return nil }
            return Value(document: document, index: member)
        }

        /// The elements of an array; none for anything else.
        var elements: [Value] {
            guard case .array(let elements) = node else { return [] }
            return elements.map { Value(document: document, index: $0) }
        }

        var string: String? {
            guard case .string(let value) = node else { return nil }
            return value
        }

        /// Whole numbers only – also when written with a fraction or exponent.
        var int: Int? {
            switch node {
            case .int(let value): value
            case .double(let value): Int(exactly: value)
            default: nil
            }
        }

        var double: Double? {
            switch node {
            case .int(let value): Double(value)
            case .double(let value): value
            default: nil
            }
        }

        var bool: Bool? {
            guard case .bool(let value) = node else { return nil }
            return value
        }
    }
}

/// Reads one value after the other; what is open (arrays and objects) waits on a stack of
/// its own instead of the call stack.
private struct Reader {
    fileprivate typealias Node = FlatJSON.Node

    private let bytes: [UInt8]
    private var position = 0
    private var nodes: [Node] = []

    /// An array or object whose end hasn't come yet.
    private struct Open {
        let node: Int
        let isObject: Bool
        var elements: [Int] = []
        var members: [String: Int] = [:]
        /// In an object: the key of the value read next.
        var key = ""

        var closing: UInt8 { isObject ? .closeBrace : .closeBracket }
    }

    init(_ data: Data) {
        bytes = [UInt8](data)
    }

    mutating func read() -> [Node]? {
        var open: [Open] = []
        var justOpened = false
        while true {
            skipWhitespace()
            guard let first = peek else { return nil }
            if justOpened, let last = open.last, first == last.closing {
                // Empty: `{}` or `[]`.
                position += 1
                close(open.removeLast())
            } else {
                if let last = open.last, last.isObject {
                    guard first == .quote, let key = readString() else { return nil }
                    skipWhitespace()
                    guard peek == .colon else { return nil }
                    position += 1
                    skipWhitespace()
                    open[open.count - 1].key = key
                }
                guard let byte = peek else { return nil }
                let index = nodes.count
                switch byte {
                case .openBrace, .openBracket:
                    position += 1
                    nodes.append(.null) // replaced once it closes
                    add(index, to: &open)
                    open.append(Open(node: index, isObject: byte == .openBrace))
                    justOpened = true
                    continue
                case .quote:
                    guard let string = readString() else { return nil }
                    nodes.append(.string(string))
                case UInt8(ascii: "t"):
                    guard readWord("true") else { return nil }
                    nodes.append(.bool(true))
                case UInt8(ascii: "f"):
                    guard readWord("false") else { return nil }
                    nodes.append(.bool(false))
                case UInt8(ascii: "n"):
                    guard readWord("null") else { return nil }
                    nodes.append(.null)
                default:
                    guard let number = readNumber() else { return nil }
                    nodes.append(number)
                }
                add(index, to: &open)
            }
            justOpened = false
            // After a value: a comma leads to the next one, brackets close what is open.
            while true {
                skipWhitespace()
                guard let last = open.last else {
                    return position == bytes.count ? nodes : nil
                }
                guard let byte = peek else { return nil }
                position += 1
                if byte == .comma { break }
                guard byte == last.closing else { return nil }
                close(open.removeLast())
            }
        }
    }

    private var peek: UInt8? {
        position < bytes.count ? bytes[position] : nil
    }

    private mutating func skipWhitespace() {
        while let byte = peek, byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 {
            position += 1
        }
    }

    private func add(_ node: Int, to open: inout [Open]) {
        guard !open.isEmpty else { return }
        let last = open.count - 1
        if open[last].isObject {
            open[last].members[open[last].key] = node
        } else {
            open[last].elements.append(node)
        }
    }

    private mutating func close(_ container: Open) {
        nodes[container.node] = container.isObject ? .object(container.members) : .array(container.elements)
    }

    private mutating func readWord(_ word: String) -> Bool {
        let utf8 = Array(word.utf8)
        guard bytes.count - position >= utf8.count, bytes[position..<position + utf8.count].elementsEqual(utf8) else {
            return false
        }
        position += utf8.count
        return true
    }

    private mutating func readNumber() -> Node? {
        let start = position
        var whole = true
        while let byte = peek {
            if (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || byte == UInt8(ascii: "-") {
                position += 1
            } else if byte == UInt8(ascii: ".") || byte == UInt8(ascii: "e") || byte == UInt8(ascii: "E") || byte == UInt8(ascii: "+") {
                whole = false
                position += 1
            } else {
                break
            }
        }
        let text = String(decoding: bytes[start..<position], as: UTF8.self)
        if whole, let value = Int(text) { return .int(value) }
        // Too large for Int (e.g. a 64-bit code with the top bit set), or with a fraction.
        guard !text.isEmpty, let value = Double(text), value.isFinite else { return nil }
        return .double(value)
    }

    /// From the opening quote to the closing one.
    private mutating func readString() -> String? {
        position += 1
        let start = position
        var escaped = false
        while let byte = peek {
            if byte == .quote {
                let content = bytes[start..<position]
                position += 1
                return escaped ? Self.unescape(content) : String(decoding: content, as: UTF8.self)
            }
            if byte == .backslash {
                escaped = true
                position += 1
            }
            position += 1
        }
        return nil
    }

    private static func unescape(_ content: ArraySlice<UInt8>) -> String? {
        var output: [UInt8] = []
        output.reserveCapacity(content.count)
        var index = content.startIndex
        while index < content.endIndex {
            let byte = content[index]
            index += 1
            guard byte == .backslash else {
                output.append(byte)
                continue
            }
            guard index < content.endIndex else { return nil }
            let escape = content[index]
            index += 1
            switch escape {
            case .quote, .backslash, UInt8(ascii: "/"): output.append(escape)
            case UInt8(ascii: "b"): output.append(0x08)
            case UInt8(ascii: "f"): output.append(0x0C)
            case UInt8(ascii: "n"): output.append(0x0A)
            case UInt8(ascii: "r"): output.append(0x0D)
            case UInt8(ascii: "t"): output.append(0x09)
            case UInt8(ascii: "u"):
                guard let unit = hex4(content, at: index) else { return nil }
                index += 4
                var scalar = Unicode.Scalar(unit)
                // A surrogate pair: 🙂.
                if (0xD800...0xDBFF).contains(unit), content.endIndex - index >= 6,
                   content[index] == .backslash, content[index + 1] == UInt8(ascii: "u"),
                   let low = hex4(content, at: index + 2), (0xDC00...0xDFFF).contains(low) {
                    scalar = Unicode.Scalar(0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00))
                    index += 6
                }
                output.append(contentsOf: Array(String(scalar ?? "\u{FFFD}").utf8))
            default:
                return nil
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    private static func hex4(_ content: ArraySlice<UInt8>, at index: Int) -> UInt32? {
        guard content.endIndex - index >= 4 else { return nil }
        return UInt32(String(decoding: content[index..<index + 4], as: UTF8.self), radix: 16)
    }
}

private extension UInt8 {
    static let quote = UInt8(ascii: "\"")
    static let backslash = UInt8(ascii: "\\")
    static let colon = UInt8(ascii: ":")
    static let comma = UInt8(ascii: ",")
    static let openBrace = UInt8(ascii: "{")
    static let closeBrace = UInt8(ascii: "}")
    static let openBracket = UInt8(ascii: "[")
    static let closeBracket = UInt8(ascii: "]")
}
