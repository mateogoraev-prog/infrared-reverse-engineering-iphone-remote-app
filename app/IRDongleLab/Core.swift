import Foundation
import UIKit
import Security

// MARK: - protocol helpers

enum IRProto {
    static let auth1: [UInt8]      = [0xFC, 0xFC, 0xFC, 0xFC]
    static let auth2: [UInt8]      = [0xFA, 0xFA, 0xFA, 0xFA]
    static let startLearn: [UInt8] = [0xFE, 0xFE, 0xFE, 0xFE]
    static let stopLearn: [UInt8]  = [0xFD, 0xFD, 0xFD, 0xFD]
    static let txMarker: [UInt8]   = [0xFF, 0xFF, 0xFF, 0xFF]
    static let defaultFreq = 38000

    static func decodeLearn(_ data: [UInt8]) -> [Int] {
        var out: [Int] = []; var carry = 0
        for b in data {
            if b < 255 { out.append(Int(b) * 16 + carry); carry = 0 }
            else { carry += 4080 }
        }
        return out
    }

    static func encByte(_ v: Int) -> UInt8 {
        let b = UInt8(v & 0xFF); var r: UInt8 = 0
        for i in 0..<8 { if (b >> i) & 1 == 1 { r |= (1 << (7 - i)) } }
        return ~r
    }

    static func encodeValue(_ value: Int) -> [UInt8] {
        if value == 0 { return [0x00] }
        if value == 1 { return [0x01] }
        if value <= 2032 { return [UInt8(Int(Double(value) / 16.0 + 0.5) & 0xFF)] }
        var v = value; var bytes: [UInt8] = []
        while true {
            var seven = UInt8(v & 0x7F); v >>= 7
            if v > 0 { seven |= 0x80 }
            if seven == 0xFF { seven = 0xFE }
            bytes.append(seven)
            if v == 0 { break }
        }
        return bytes
    }

    // Faithful port of com.esmart.ir.otg.f.a(Integer[]) -- the vendor's encoder.
    // Two value encoders:
    //   encStream: used for the data stream (0/1 literal, /16 round, LEB128 >2032)
    //   encPairDef: used for the 4 pair-definition bytes (same, BUT 0xFF -> 0xFE)
    private static func encStream(_ v: Int) -> [UInt8] {
        if v > 2032 {
            var x = v; var out: [UInt8] = []
            repeat {
                var b = UInt8(x & 0x7F); x >>= 7
                if x != 0 { b |= 0x80 }
                out.append(b)
            } while x != 0
            return out
        } else if v == 0 || v == 1 {
            return [UInt8(v)]
        } else {
            return [UInt8((Double(v) / 16.0 + 0.5)) & 0xFF]
        }
    }
    private static func encPairDef(_ v: Int) -> [UInt8] {
        if v > 2032 {
            var x = v; var out: [UInt8] = []
            repeat {
                var b = UInt8(x & 0x7F); x >>= 7
                if x != 0 { b |= 0x80 }
                if b == 0xFF { b = 0xFE }
                out.append(b)
            } while x != 0
            return out
        } else if v != 0 && v != 1 {
            return [UInt8((Double(v) / 16.0 + 0.5)) & 0xFF]
        } else {
            return [UInt8(v)]
        }
    }

    static func wavzip(_ timings: [Int]) -> [UInt8] {
        // build (mark,space) pairs
        struct Pair: Hashable { let m: Int; let s: Int }
        var pairs: [Pair] = []
        var i = 0
        while i + 1 < timings.count { pairs.append(Pair(m: timings[i], s: timings[i+1])); i += 2 }

        // frequency count, preserving first-seen order (LinkedHashMap)
        var counts: [Pair: Int] = [:]
        var order: [Pair] = []
        for p in pairs { if counts[p] == nil { order.append(p) }; counts[p, default: 0] += 1 }

        var pair0: Pair? = nil   // most frequent -> value 0  (f683a / dVar2)
        var pair1: Pair? = nil   // second        -> value 1  (f684b / dVar3)
        var stream: [Int] = pairs.map { _ in 0 }  // placeholder

        if order.count >= 2 {
            // sortedWith(e): by count desc. Take top two as dVar2, dVar3.
            let sorted = order.sorted { counts[$0]! > counts[$1]! }
            var d2 = sorted[0]   // dVar2 (most frequent)
            var d3 = sorted[1]   // dVar3 (second)
            // tie/handling swap from source: compare (mark+space) as unsigned; if d2 sum > d3 sum, swap
            let sum2 = (d2.m & 0xFFFF) + (d2.s & 0xFFFF)
            let sum3 = (d3.m & 0xFFFF) + (d3.s & 0xFFFF)
            if sum2 > sum3 { let t = d2; d2 = d3; d3 = t }
            pair0 = d2; pair1 = d3

            // emit stream: dVar2->0, dVar3->1, else raw mark,space
            var out: [Int] = []
            for p in pairs {
                if p == d2 { out.append(0) }
                else if p == d3 { out.append(1) }
                else { out.append(p.m); out.append(p.s) }
            }
            stream = out
        } else {
            // single unique pair (or empty): no substitution, emit raw
            var out: [Int] = []
            for p in pairs { out.append(p.m); out.append(p.s) }
            stream = out
            pair0 = Pair(m: 0, s: 0); pair1 = Pair(m: 0, s: 0)
        }

        // assemble: [pairDef f684b[0]][f684b[1]][f683a[0]][f683a[1]] FF FF FF [stream]
        // f683a = pair0 (dVar2), f684b = pair1 (dVar3)
        var outBytes: [UInt8] = []
        outBytes += encPairDef(pair1!.m)   // f684b[0]
        outBytes += encPairDef(pair1!.s)   // f684b[1]
        outBytes += encPairDef(pair0!.m)   // f683a[0]
        outBytes += encPairDef(pair0!.s)   // f683a[1]
        outBytes += [0xFF, 0xFF, 0xFF]
        for v in stream { outBytes += encStream(v) }
        return outBytes
    }

    static func buildTransmitChunksRaw(payload: [UInt8], freq: Int = defaultFreq) -> [[UInt8]] {
        fragment(buildTransmitFrame(payload: payload, freq: freq), checksums: true)
    }

    static func buildTransmitFrame(payload: [UInt8], freq: Int = defaultFreq) -> [UInt8] {
        let freqAdj = freq + 524287
        let fb0 = freqAdj & 0xFF, fb1 = (freqAdj >> 8) & 0xFF, fb2 = (freqAdj >> 16) & 0xFF
        let lenHi = (payload.count >> 8) & 0xFF, lenLo = payload.count & 0xFF

        var frame: [UInt8] = txMarker
        frame.append(encByte(fb1)); frame.append(encByte(fb2)); frame.append(encByte(fb0))
        frame.append(encByte(lenHi)); frame.append(encByte(lenLo))
        frame += payload
        return frame
    }

    static func fragment(_ frame: [UInt8], checksums: Bool) -> [[UInt8]] {
        var chunks: [[UInt8]] = []; var idx = 0
        while idx < frame.count {
            let end = min(idx + 62, frame.count)
            var chunk = Array(frame[idx..<end])
            if checksums && chunk.count == 62 {
                let sum = chunk.reduce(0) { $0 + Int($1) }
                let combined = (sum & 0xF0) | ((sum >> 8) & 0x0F)
                chunk.append(encByte(combined))
            }
            chunks.append(chunk); idx = end
        }
        return chunks
    }

    static func buildTransmitChunks(timings: [Int], freq: Int = defaultFreq) -> [[UInt8]] {
        let payload = wavzip(timings)
        return fragment(buildTransmitFrame(payload: payload, freq: freq), checksums: true)
    }

    /// Golden-vector checks for the independently understood pieces of the protocol.
    /// These run at app startup and make accidental encoder/framing regressions visible.
    static func regressionFailures() -> [String] {
        var failures: [String] = []
        func check(_ condition: @autoclosure () -> Bool, _ name: String) {
            if !condition() { failures.append(name) }
        }
        check(decodeLearn([0xFF, 0x02]) == [4112], "learn overflow decode")
        check(encByte(0x94) == 0xD6, "header byte mangling")
        check(
            wavzip([560, 560, 560, 560]) ==
                [0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0x23, 0x23, 0x23, 0x23],
            "WAVZip single-pair vector"
        )
        check(
            buildTransmitFrame(payload: [0xAA, 0xBB]) ==
                [0xFF, 0xFF, 0xFF, 0xFF, 0xD6, 0xEF, 0x09, 0xFF, 0xBF, 0xAA, 0xBB],
            "38 kHz transmit frame vector"
        )
        let fragmented = fragment([UInt8](repeating: 0, count: 63), checksums: true)
        check(fragmented.count == 2 && fragmented[0].count == 63 && fragmented[0].last == 0xFF && fragmented[1] == [0], "Android USB fragmentation vector")
        return failures
    }
}

// MARK: - session manager

struct SavedIRCommand: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var frequency = IRProto.defaultFreq
    var timings: [Int]
    var createdAt = Date()
}

struct IRRemote: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var deviceDescription = ""
    var photoFilename: String?
    var buttons: [SavedIRCommand] = []
    var createdAt = Date()
}

struct IRExportBundle: Codable {
    struct ExportRemote: Codable {
        var id: UUID
        var name: String
        var deviceDescription: String
        var photoJPEGBase64: String?
        var buttons: [SavedIRCommand]
    }
    var schema = "com.productninja.ir-remote-export"
    var schemaVersion = 1
    var timingUnit = "microseconds"
    var encoding = "alternating mark/space durations beginning with mark"
    var generatedAt = Date()
    var remotes: [ExportRemote]
}

struct LearningPlanButton: Codable, Identifiable, Equatable {
    enum State: String, Codable { case pending, capturing, needsThird, complete, skipped }
    var id = UUID()
    var name: String
    var sourceIndex: Int?
    var iconDescription: String?
    var iconText: String?
    var box2D: [Int]?
    var savedCommandID: UUID?
    var state: State = .pending
    var captures: [[Int]] = []
}

struct RemoteLearningPlan: Codable, Equatable {
    var remoteID: UUID
    var remoteName: String
    var buttons: [LearningPlanButton]
    var currentIndex = 0
    var modelVersion: String?
    var totalTokenCount: Int?
}

struct GeminiDetectedButton: Codable {
    var n: Int
    var iconDescription: String
    var iconText: String
    var name: String
    var box2D: [Int]

    enum CodingKeys: String, CodingKey {
        case n, name
        case iconDescription = "icon_desc"
        case iconText = "icon_text"
        case box2D = "box_2d"
    }
}

enum APIKeyStore {
    private static let service = "productninja.IRDongleLab"
    private static let account = "gemini-api-key"

    static func load() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func save(_ value: String) {
        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(identity as CFDictionary)
        guard !value.isEmpty, let data = value.data(using: .utf8) else { return }
        var item = identity
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }

    static func removeLegacyOpenAIKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "openai-api-key"
        ]
        SecItemDelete(query as CFDictionary)
    }
}

enum GeminiClient {
    struct ExtractionResult {
        var buttons: [GeminiDetectedButton]
        var modelVersion: String
        var totalTokenCount: Int?
    }

    private struct APIResponse: Decodable {
        struct Candidate: Decodable {
            struct Content: Decodable {
                struct Part: Decodable { var text: String? }
                var parts: [Part]
            }
            var content: Content
        }
        struct Usage: Decodable { var totalTokenCount: Int? }
        var candidates: [Candidate]
        var modelVersion: String?
        var usageMetadata: Usage?
    }

    private static let models = ["gemini-flash-latest", "gemini-3.5-flash", "gemini-2.5-flash"]

    static func extractButtons(image: UIImage, apiKey: String, deviceHint: String) async throws -> ExtractionResult {
        guard let jpeg = image.jpegData(compressionQuality: 0.80) else {
            throw NSError(domain: "Gemini", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not encode the remote photo."])
        }
        let context = deviceHint.trimmingCharacters(in: .whitespacesAndNewlines)
        let subject = context.isEmpty ? "an unknown motorized device" : context
        let prompt = """
        Photo of a remote control for \(subject). Do NOT assume TV-remote functions. Identify every distinct pressable surface top-to-bottom (a ring pad = one entry per printed glyph). Return ONLY a JSON array, each element:
        {"n": index, "icon_desc": literal description of the glyph exactly as drawn, "icon_text": closest unicode rendering, "name": short functional name (1-3 words), "box_2d": [ymin,xmin,ymax,xmax] normalized to 0-1000}
        """

        var last404 = "No Gemini model was available."
        for model in models {
            let result = try await request(model: model, jpeg: jpeg, prompt: prompt, apiKey: apiKey)
            switch result {
            case .success(let response): return response
            case .notFound(let message): last404 = message
            }
        }
        throw NSError(domain: "Gemini", code: 404, userInfo: [NSLocalizedDescriptionKey: last404])
    }

    private enum RequestResult { case success(ExtractionResult), notFound(String) }

    private static func request(model: String, jpeg: Data, prompt: String, apiKey: String, retryRateLimit: Bool = true) async throws -> RequestResult {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent") else {
            throw NSError(domain: "Gemini", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid Gemini endpoint."])
        }
        let body: [String: Any] = [
            "contents": [["parts": [
                ["text": prompt],
                ["inline_data": ["mime_type": "image/jpeg", "data": jpeg.base64EncodedString()]]
            ]]],
            "generationConfig": ["temperature": 0, "response_mime_type": "application/json"]
        ]
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")

        let (data, response) = try await URLSession.shared.data(for: urlRequest)
        guard let http = response as? HTTPURLResponse else {
            throw NSError(domain: "Gemini", code: 3, userInfo: [NSLocalizedDescriptionKey: "Gemini returned no HTTP response."])
        }
        if http.statusCode == 404 { return .notFound(apiErrorMessage(data) ?? "\(model) returned HTTP 404.") }
        if http.statusCode == 429, retryRateLimit {
            let delay = min(5, max(1, Int(http.value(forHTTPHeaderField: "Retry-After") ?? "2") ?? 2))
            try await Task.sleep(for: .seconds(delay))
            return try await request(model: model, jpeg: jpeg, prompt: prompt, apiKey: apiKey, retryRateLimit: false)
        }
        guard http.statusCode == 200 else {
            let message = apiErrorMessage(data) ?? "Gemini returned HTTP \(http.statusCode)."
            throw NSError(domain: "Gemini", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: message])
        }

        let decoded = try JSONDecoder().decode(APIResponse.self, from: data)
        let text = decoded.candidates.first?.content.parts.compactMap(\.text).joined() ?? ""
        let cleaned = stripCodeFence(text)
        guard let json = cleaned.data(using: .utf8) else {
            throw NSError(domain: "Gemini", code: 4, userInfo: [NSLocalizedDescriptionKey: "Gemini returned no JSON text."])
        }
        let rawButtons = try JSONDecoder().decode([GeminiDetectedButton].self, from: json)
        var seen = Set<String>()
        let valid = rawButtons.sorted { $0.n < $1.n }.compactMap { button -> GeminiDetectedButton? in
            guard button.box2D.count == 4 else { return nil }
            var copy = button
            copy.name = String(copy.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
            copy.iconDescription = String(copy.iconDescription.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
            copy.iconText = String(copy.iconText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(16))
            copy.box2D = copy.box2D.map { min(1000, max(0, $0)) }
            let y0 = copy.box2D[0], x0 = copy.box2D[1], y1 = copy.box2D[2], x1 = copy.box2D[3]
            guard !copy.name.isEmpty, y0 < y1, x0 < x1, (y1 - y0) * (x1 - x0) >= 200 else { return nil }
            let key = "\(copy.name.lowercased())|\(copy.box2D)"
            guard seen.insert(key).inserted else { return nil }
            return copy
        }
        guard !valid.isEmpty else {
            throw NSError(domain: "Gemini", code: 5, userInfo: [NSLocalizedDescriptionKey: "Gemini returned no valid button boxes."])
        }
        return .success(ExtractionResult(
            buttons: valid,
            modelVersion: decoded.modelVersion ?? model,
            totalTokenCount: decoded.usageMetadata?.totalTokenCount
        ))
    }

    private static func stripCodeFence(_ value: String) -> String {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            if let newline = text.firstIndex(of: "\n") { text = String(text[text.index(after: newline)...]) }
            if text.hasSuffix("```") { text = String(text.dropLast(3)) }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func apiErrorMessage(_ data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = root["error"] as? [String: Any] else { return String(data: data, encoding: .utf8) }
        return error["message"] as? String
    }
}
