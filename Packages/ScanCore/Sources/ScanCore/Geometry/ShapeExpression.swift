import Foundation

/// A number of the shape model: a fixed value or an expression with the model's parameters ("width/2 - chamfer").
public enum ShapeNumber: Codable, Sendable, Hashable, ExpressibleByFloatLiteral, ExpressibleByIntegerLiteral, ExpressibleByStringLiteral {
    case value(Double)
    case expression(String)

    public init(floatLiteral value: Double) { self = .value(value) }
    public init(integerLiteral value: Int) { self = .value(Double(value)) }
    public init(stringLiteral value: String) { self = .expression(value) }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let v = try? c.decode(Double.self) { self = .value(v); return }
        self = .expression(try c.decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .value(let v): try c.encode(v)
        case .expression(let e): try c.encode(e)
        }
    }

    public func resolve(_ parameters: [String: Double]) throws -> Double {
        switch self {
        case .value(let v): return v
        case .expression(let e): return try ShapeExpression.evaluate(e, parameters: parameters)
        }
    }

    /// Parameters that appear in the expression.
    public var names: Set<String> {
        if case .expression(let e) = self { ShapeExpression.names(in: e) } else { [] }
    }
}

public struct ShapeError: Error, LocalizedError, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Arithmetic expressions: + − * / ^, parentheses, `pi` and sqrt, abs, sin, cos, tan (degrees), min, max.
public enum ShapeExpression {
    static let functions: Set<String> = ["sqrt", "abs", "sin", "cos", "tan", "min", "max"]

    public static func names(in text: String) -> Set<String> {
        var out: Set<String> = [], word = ""
        for ch in text + " " {
            if ch.isLetter || ch == "_" || (ch.isNumber && !word.isEmpty) { word.append(ch); continue }
            if !word.isEmpty, !functions.contains(word), word != "pi" { out.insert(word) }
            word = ""
        }
        return out
    }

    public static func evaluate(_ text: String, parameters: [String: Double]) throws -> Double {
        var p = Parser(text: Array(text), parameters: parameters, source: text)
        let v = try p.sum()
        p.skipSpaces()
        guard p.i == p.text.count else { throw ShapeError("I don't understand “\(text)” from “\(String(p.text[p.i...]))” on") }
        guard v.isFinite else { throw ShapeError("“\(text)” does not give a number") }
        return v
    }

    private struct Parser {
        var text: [Character]
        var parameters: [String: Double]
        var source: String
        var i = 0
        var depth = 0

        mutating func skipSpaces() { while i < text.count, text[i].isWhitespace { i += 1 } }
        mutating func take(_ c: Character) -> Bool {
            skipSpaces()
            guard i < text.count, text[i] == c else { return false }
            i += 1
            return true
        }

        mutating func sum() throws -> Double {
            depth += 1
            defer { depth -= 1 }
            guard depth < 40 else { throw ShapeError("“\(source)” has too many parentheses") }
            var v = try product()
            while true {
                if take("+") { v += try product() } else if take("-") { v -= try product() } else { return v }
            }
        }

        mutating func product() throws -> Double {
            var v = try unary()
            while true {
                if take("*") { v *= try unary() } else if take("/") { v /= try unary() } else { return v }
            }
        }

        mutating func unary() throws -> Double {
            if take("-") { return -(try unary()) }
            if take("+") { return try unary() }
            let base = try atom()
            return take("^") ? pow(base, try unary()) : base
        }

        mutating func atom() throws -> Double {
            skipSpaces()
            guard i < text.count else { throw ShapeError("“\(source)” is incomplete") }
            if take("(") {
                let v = try sum()
                guard take(")") else { throw ShapeError("a parenthesis is missing in “\(source)”") }
                return v
            }
            if text[i].isNumber || text[i] == "." {
                var s = ""
                while i < text.count, text[i].isNumber || text[i] == "." { s.append(text[i]); i += 1 }
                guard let v = Double(s) else { throw ShapeError("“\(s)” is not a number in “\(source)”") }
                return v
            }
            var name = ""
            while i < text.count, text[i].isLetter || text[i].isNumber || text[i] == "_" { name.append(text[i]); i += 1 }
            guard !name.isEmpty else { throw ShapeError("I don't understand “\(text[i])” in “\(source)”") }
            if ShapeExpression.functions.contains(name) {
                guard take("(") else { throw ShapeError("missing “(” after \(name) in “\(source)”") }
                var args = [try sum()]
                while take(",") { args.append(try sum()) }
                guard take(")") else { throw ShapeError("missing “)” in “\(source)”") }
                switch name {
                case "sqrt": return args[0].squareRoot()
                case "abs": return Swift.abs(args[0])
                case "sin": return Foundation.sin(args[0] * .pi / 180)
                case "cos": return Foundation.cos(args[0] * .pi / 180)
                case "tan": return Foundation.tan(args[0] * .pi / 180)
                case "min": return args.min()!
                default: return args.max()!
                }
            }
            if name == "pi" { return .pi }
            guard let v = parameters[name] else {
                let known = parameters.keys.sorted().prefix(30).joined(separator: ", ")
                throw ShapeError("“\(source)” uses “\(name)”, which is not in params (\(known.isEmpty ? "there are none" : known))")
            }
            return v
        }
    }
}
