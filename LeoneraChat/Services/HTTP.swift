import Foundation

/// What went wrong talking to OpenAI or Groq.
struct APIError: LocalizedError {
    enum Service {
        case openAI, groq
    }

    let service: Service
    let message: String
    /// 0 when the service couldn't be reached.
    let status: Int
    let code: String?
    /// The parameter of the request that was rejected.
    var param: String?

    var errorDescription: String? { message }

    /// Whether repeating the same call may succeed.
    var isTransient: Bool {
        status == 0 || status >= 500 || (status == 429 && code != "insufficient_quota")
    }
}

/// The few HTTP calls the app makes, straight from the device to each API.
enum HTTP {
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 300
        return URLSession(configuration: configuration)
    }()

    /// For responses read as they are written, which may take much longer than any other call to finish.
    private static let streaming: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = silenceLimit
        configuration.timeoutIntervalForResource = 3600
        return URLSession(configuration: configuration)
    }()

    /// How long a stream may go without a word: the model may think for a while between two events.
    private static let silenceLimit: TimeInterval = 120

    static func send(_ request: URLRequest, to service: APIError.Service) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw unreachable(service, error)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw rejection(from: service, status: status, body: data) }
        return data
    }

    /// Hands over each line of the response as it arrives, until the service closes the connection.
    /// They are split here, only at line feeds: `AsyncBytes.lines` also splits at separators that JSON
    /// allows inside a string.
    static func lines(
        _ request: URLRequest,
        from service: APIError.Service,
        _ handle: (Data) -> Void
    ) async throws {
        var request = request
        request.timeoutInterval = silenceLimit

        do {
            let (bytes, response) = try await streaming.bytes(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let accepted = (200..<300).contains(status)

            var line: [UInt8] = []
            for try await byte in bytes {
                if accepted && byte == 0x0A {
                    handle(Data(line))
                    line.removeAll(keepingCapacity: true)
                } else {
                    line.append(byte)
                }
            }
            guard accepted else { throw rejection(from: service, status: status, body: Data(line)) }
            if !line.isEmpty { handle(Data(line)) }
        } catch let error as APIError {
            throw error
        } catch {
            throw unreachable(service, error)
        }
    }

    private static func unreachable(_ service: APIError.Service, _ error: Error) -> Error {
        if Task.isCancelled || (error as? URLError)?.code == .cancelled { return CancellationError() }
        return APIError(service: service, message: "Network error", status: 0, code: nil)
    }

    private static func rejection(from service: APIError.Service, status: Int, body: Data) -> APIError {
        let detail = (try? JSONDecoder().decode(ErrorBody.self, from: body))?.error
        return APIError(
            service: service,
            message: detail?.message ?? "\(status) \(HTTPURLResponse.localizedString(forStatusCode: status))",
            status: status,
            code: detail?.code,
            param: detail?.param
        )
    }
}

private struct ErrorBody: Decodable {
    struct Detail: Decodable {
        let message: String?
        let code: String?
        let param: String?

        enum CodingKeys: String, CodingKey { case message, code, param }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            message = try? container.decodeIfPresent(String.self, forKey: .message)
            code = try? container.decodeIfPresent(String.self, forKey: .code)
            param = try? container.decodeIfPresent(String.self, forKey: .param)
        }
    }

    let error: Detail?
}

extension Data {
    mutating func append(_ string: String) {
        append(Data(string.utf8))
    }
}
