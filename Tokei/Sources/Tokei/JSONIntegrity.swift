import Foundation

enum JSONIntegrityError: Error {
    case invalid
}

/// Foundation accepts duplicate object keys. Restoring such a document could
/// silently discard history, so reject duplicate (including escaped) keys first.
enum JSONIntegrity {
    static func object(_ data: Data) throws -> Any {
        let object = try JSONSerialization.jsonObject(with: data)
        let bytes = Array(data)
        var cursor = 0
        func whitespace() { while cursor < bytes.count && [9, 10, 13, 32].contains(bytes[cursor]) { cursor += 1 } }
        func string() throws -> String {
            let start = cursor
            guard cursor < bytes.count, bytes[cursor] == 34 else { throw JSONIntegrityError.invalid }
            cursor += 1
            var escaped = false
            while cursor < bytes.count {
                let byte = bytes[cursor]; cursor += 1
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { return try JSONDecoder().decode(String.self, from: Data(bytes[start..<cursor])) }
            }
            throw JSONIntegrityError.invalid
        }
        func value(_ depth: Int) throws {
            guard depth < 128 else { throw JSONIntegrityError.invalid }
            whitespace()
            guard cursor < bytes.count else { throw JSONIntegrityError.invalid }
            switch bytes[cursor] {
            case 34: _ = try string()
            case 123:
                cursor += 1; whitespace()
                var keys: Set<String> = []
                if cursor < bytes.count && bytes[cursor] == 125 { cursor += 1; return }
                while cursor < bytes.count {
                    whitespace(); let key = try string()
                    guard keys.insert(key).inserted else { throw JSONIntegrityError.invalid }
                    whitespace()
                    guard cursor < bytes.count, bytes[cursor] == 58 else { throw JSONIntegrityError.invalid }
                    cursor += 1; try value(depth + 1); whitespace()
                    guard cursor < bytes.count else { throw JSONIntegrityError.invalid }
                    if bytes[cursor] == 125 { cursor += 1; return }
                    guard bytes[cursor] == 44 else { throw JSONIntegrityError.invalid }
                    cursor += 1
                }
                throw JSONIntegrityError.invalid
            case 91:
                cursor += 1; whitespace()
                if cursor < bytes.count && bytes[cursor] == 93 { cursor += 1; return }
                while cursor < bytes.count {
                    try value(depth + 1); whitespace()
                    guard cursor < bytes.count else { throw JSONIntegrityError.invalid }
                    if bytes[cursor] == 93 { cursor += 1; return }
                    guard bytes[cursor] == 44 else { throw JSONIntegrityError.invalid }
                    cursor += 1
                }
                throw JSONIntegrityError.invalid
            default:
                while cursor < bytes.count && ![9, 10, 13, 32, 44, 93, 125].contains(bytes[cursor]) { cursor += 1 }
            }
        }
        try value(0); whitespace()
        guard cursor == bytes.count else { throw JSONIntegrityError.invalid }
        return object
    }
}
