import Foundation

/// Small binary-safe parser for the multipart form used by OpenAI-compatible
/// audio transcription clients. It deliberately supports form fields and files
/// without interpreting the file payload as text.
enum MultipartFormData {
    struct Part {
        let name: String
        let filename: String?
        let data: Data
    }

    static func boundary(from contentType: String?) throws -> Data? {
        guard let contentType else { return nil }
        let pieces = contentType.split(separator: ";", omittingEmptySubsequences: false)
        guard pieces.first?.trimmingCharacters(in: .whitespaces).lowercased() == "multipart/form-data" else {
            return nil
        }
        for piece in pieces.dropFirst() {
            let pair = piece.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces).lowercased() == "boundary" else {
                continue
            }
            var value = pair[1].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.first == "\"", value.last == "\"" {
                value.removeFirst()
                value.removeLast()
            }
            guard !value.isEmpty, value.utf8.count <= 200,
                  value.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else {
                throw RuntimeError.message("invalid multipart boundary")
            }
            return Data(value.utf8)
        }
        throw RuntimeError.message("multipart/form-data requires a boundary")
    }

    static func parse(_ body: Data, boundary: Data) throws -> [Part] {
        let marker = Data("--".utf8) + boundary
        let separator = Data([13, 10])
        let headerEnd = Data([13, 10, 13, 10])
        var cursor = body.startIndex
        var parts: [Part] = []
        guard body.range(of: marker, options: [], in: cursor..<body.endIndex)?.lowerBound == cursor else {
            throw RuntimeError.message("malformed multipart body")
        }
        cursor = body.index(cursor, offsetBy: marker.count)

        while true {
            if body[cursor...].starts(with: Data([45, 45])) { break }
            guard body[cursor...].starts(with: separator) else {
                throw RuntimeError.message("malformed multipart body")
            }
            cursor = body.index(cursor, offsetBy: separator.count)
            guard let headerRange = body.range(of: headerEnd, in: cursor..<body.endIndex) else {
                throw RuntimeError.message("malformed multipart part headers")
            }
            let headerData = body[cursor..<headerRange.lowerBound]
            guard let headers = String(data: headerData, encoding: .utf8) else {
                throw RuntimeError.message("multipart headers must be UTF-8")
            }
            let disposition = try parseDisposition(headers)
            let payloadStart = headerRange.upperBound
            let nextMarker = separator + marker
            guard let nextRange = nextDelimiter(in: body, from: payloadStart, marker: nextMarker) else {
                throw RuntimeError.message("multipart body is missing a closing boundary")
            }
            parts.append(Part(name: disposition.name, filename: disposition.filename,
                              data: Data(body[payloadStart..<nextRange.lowerBound])))
            cursor = body.index(nextRange.lowerBound, offsetBy: nextMarker.count)
        }

        guard body[cursor...].starts(with: Data([45, 45])) else {
            throw RuntimeError.message("malformed multipart closing boundary")
        }
        return parts
    }

    /// A boundary-shaped byte sequence inside an audio payload is ordinary data
    /// unless it is followed by a legal delimiter suffix.
    private static func nextDelimiter(in body: Data, from start: Data.Index, marker: Data) -> Range<Data.Index>? {
        var search = start
        while let match = body.range(of: marker, in: search..<body.endIndex) {
            let suffix = match.upperBound
            if body[suffix...].starts(with: Data([45, 45])) || body[suffix...].starts(with: Data([13, 10])) {
                return match
            }
            guard match.upperBound < body.endIndex else { return nil }
            search = body.index(after: match.lowerBound)
        }
        return nil
    }

    private static func parseDisposition(_ headers: String) throws -> (name: String, filename: String?) {
        guard let line = headers.components(separatedBy: "\r\n").first(where: {
            $0.lowercased().hasPrefix("content-disposition:")
        }) else { throw RuntimeError.message("multipart part is missing Content-Disposition") }
        let parameters = line.dropFirst("content-disposition:".count).split(separator: ";")
        guard parameters.first?.trimmingCharacters(in: .whitespaces).lowercased() == "form-data" else {
            throw RuntimeError.message("unsupported multipart disposition")
        }
        var values: [String: String] = [:]
        for parameter in parameters.dropFirst() {
            let pair = parameter.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            var value = pair[1].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, value.first == "\"", value.last == "\"" {
                value.removeFirst()
                value.removeLast()
            }
            values[pair[0].trimmingCharacters(in: .whitespaces).lowercased()] = value
        }
        guard let name = values["name"], !name.isEmpty else {
            throw RuntimeError.message("multipart part is missing field name")
        }
        return (name, values["filename"])
    }
}
