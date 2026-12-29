import Foundation

// Minimal client for the parts of the OpenAI API the app uses, called directly from the device.

enum InputContent: Encodable {
    /// A data URL.
    case image(String)
    case text(String)
    /// A document, a PDF for instance, as a data URL.
    case file(name: String, data: String)

    private enum CodingKeys: String, CodingKey {
        case type, text, filename
        case imageURL = "image_url"
        case fileData = "file_data"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .image(let url):
            try container.encode("input_image", forKey: .type)
            try container.encode(url, forKey: .imageURL)
        case .text(let text):
            try container.encode("input_text", forKey: .type)
            try container.encode(text, forKey: .text)
        case .file(let name, let data):
            try container.encode("input_file", forKey: .type)
            try container.encode(name, forKey: .filename)
            try container.encode(data, forKey: .fileData)
        }
    }
}

enum InputItem: Encodable {
    case system(String)
    case assistant(String)
    case user([InputContent])

    private enum CodingKeys: String, CodingKey { case role, content }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .system(let text):
            try container.encode("system", forKey: .role)
            try container.encode(text, forKey: .content)
        case .assistant(let text):
            try container.encode("assistant", forKey: .role)
            try container.encode(text, forKey: .content)
        case .user(let content):
            try container.encode("user", forKey: .role)
            try container.encode(content, forKey: .content)
        }
    }
}

/// How much a model thinks before answering. Which ones each model takes is up to `ModelCatalog`.
enum Effort: String, Encodable, CaseIterable {
    /// Not `none`, which an optional effort would take for its own.
    case off = "none"
    case low, medium, high, xhigh, max
}

/// What the user chose in Settings for the next response. An effort left out is the model's default.
struct ResponseOptions {
    var model: String
    var effort: Effort?
    var imageModel: String
    var imageEffort: Effort?
    var stream: Bool
}

struct ResponseRequest: Encodable {
    struct Tool: Encodable {
        var type = "image_generation"
        var model: String
        /// The image model's effort. Those without one reject it.
        var complexity: Effort?
    }

    struct Reasoning: Encodable {
        var effort: Effort
    }

    /// Whether the response is sent as it is written, or asked for until it is finished.
    var stream: Bool
    /// Runs the response asynchronously so it can be followed, and picked up again after the app was closed.
    var background = true
    var model: String
    var reasoning: Reasoning?
    var tools: [Tool]
    var input: [InputItem]

    init(_ options: ResponseOptions, input: [InputItem]) {
        stream = options.stream
        model = options.model
        reasoning = options.effort.map(Reasoning.init(effort:))
        tools = [Tool(model: options.imageModel, complexity: options.imageEffort)]
        self.input = input
    }
}

struct OpenAIResponse: Decodable {
    struct Part: Decodable {
        let type: String
        let text: String?
        let refusal: String?

        enum CodingKeys: String, CodingKey { case type, text, refusal }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            type = (try? container.decode(String.self, forKey: .type)) ?? ""
            text = try? container.decodeIfPresent(String.self, forKey: .text)
            refusal = try? container.decodeIfPresent(String.self, forKey: .refusal)
        }
    }

    struct OutputItem: Decodable {
        let type: String
        /// `message` items.
        let content: [Part]?
        /// `image_generation_call` items: the base64-encoded image.
        let result: String?

        enum CodingKeys: String, CodingKey { case type, content, result }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            type = (try? container.decode(String.self, forKey: .type)) ?? ""
            content = try? container.decodeIfPresent([Part].self, forKey: .content)
            result = try? container.decodeIfPresent(String.self, forKey: .result)
        }
    }

    struct Failure: Decodable {
        let message: String?
    }

    struct IncompleteDetails: Decodable {
        let reason: String?
    }

    let id: String
    /// queued, in_progress, completed, failed, cancelled or incomplete.
    let status: String
    let output: [OutputItem]?
    let error: Failure?
    let incompleteDetails: IncompleteDetails?

    enum CodingKeys: String, CodingKey {
        case id, status, output, error
        case incompleteDetails = "incomplete_details"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        status = try container.decode(String.self, forKey: .status)
        output = try? container.decodeIfPresent([OutputItem].self, forKey: .output)
        error = try? container.decodeIfPresent(Failure.self, forKey: .error)
        incompleteDetails = try? container.decodeIfPresent(IncompleteDetails.self, forKey: .incompleteDetails)
    }

    var isRunning: Bool { status == "queued" || status == "in_progress" }

    var isGeneratingImage: Bool {
        output?.contains { $0.type == "image_generation_call" && $0.result == nil } ?? false
    }

    /// The reply text and the generated images.
    func read() -> (text: String, images: [Data]) {
        var texts: [String] = []
        var images: [Data] = []
        for item in output ?? [] {
            if item.type == "message" {
                for part in item.content ?? [] {
                    let text = part.type == "refusal" ? part.refusal : part.text
                    if let text, !text.isEmpty { texts.append(text) }
                }
            } else if item.type == "image_generation_call", let result = item.result,
                      let data = Data(base64Encoded: result, options: .ignoreUnknownCharacters) {
                images.append(data)
            }
        }
        return (texts.joined(separator: "\n\n"), images)
    }
}

/// A response as OpenAI sent it, with the JSON it came in.
struct FetchedResponse {
    let response: OpenAIResponse
    let raw: Data
}

struct OpenAIClient {
    let apiKey: String

    private static let baseURL = URL(string: "https://api.openai.com/v1")!

    /// Model IDs available to the API key, newest first.
    func modelIDs() async throws -> [String] {
        struct List: Decodable {
            struct Model: Decodable {
                let id: String
                let created: Int?
            }

            let data: [Model]
        }

        let (list, _): (List, Data) = try await call("models", timeout: 20)
        return list.data.sorted { ($0.created ?? 0) > ($1.created ?? 0) }.map(\.id)
    }

    /// The JSON body a response is created with. It is kept as it is sent, so it can be shown.
    static func body(for request: ResponseRequest) throws -> Data {
        try JSONEncoder().encode(request)
    }

    func createResponse(_ body: Data) async throws -> FetchedResponse {
        let (response, raw): (OpenAIResponse, Data) = try await call("responses", method: "POST", body: body)
        return FetchedResponse(response: response, raw: raw)
    }

    func retrieveResponse(_ id: String) async throws -> FetchedResponse {
        let (response, raw): (OpenAIResponse, Data) = try await call("responses/\(Self.escape(id))", timeout: 20)
        return FetchedResponse(response: response, raw: raw)
    }

    /// Creates a response whose body asks for a stream, and reads it as it is written.
    func streamResponse(_ body: Data) -> AsyncThrowingStream<StreamEvent, Error> {
        events(request("responses", method: "POST", body: body))
    }

    /// Goes on reading a response created as a stream, after the last event that was read.
    func resumeStream(_ id: String, after position: Int) -> AsyncThrowingStream<StreamEvent, Error> {
        events(request("responses/\(Self.escape(id))?stream=true&starting_after=\(position)"))
    }

    func cancelResponse(_ id: String) async throws {
        let _: (OpenAIResponse, Data) = try await call("responses/\(Self.escape(id))/cancel", method: "POST")
    }

    /// The decoded value, and the JSON it was decoded from.
    private func call<T: Decodable>(
        _ path: String,
        method: String = "GET",
        body: Data? = nil,
        timeout: TimeInterval = 60
    ) async throws -> (T, Data) {
        try Task.checkCancellation()

        var request = self.request(path, method: method, body: body)
        request.timeoutInterval = timeout
        let data = try await HTTP.send(request, to: .openAI)
        do {
            return (try JSONDecoder().decode(T.self, from: data), data)
        } catch {
            throw APIError(service: .openAI, message: "Invalid response", status: 0, code: nil)
        }
    }

    private func request(_ path: String, method: String = "GET", body: Data? = nil) -> URLRequest {
        var request = URLRequest(url: URL(string: "\(Self.baseURL.absoluteString)/\(path)")!)
        request.httpMethod = method
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        return request
    }

    /// Reads and decodes the events off the main actor: the last one holds the whole response, images included.
    private func events(_ request: URLRequest) -> AsyncThrowingStream<StreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let reading = Task.detached(priority: .userInitiated) {
                do {
                    try await HTTP.lines(request, from: .openAI) { line in
                        if let event = StreamEvent(line: line) { continuation.yield(event) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in reading.cancel() }
        }
    }

    private static func escape(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? id
    }
}
