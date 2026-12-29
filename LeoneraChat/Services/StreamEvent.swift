import Foundation

/// Something that happened to a response while it was being streamed.
struct StreamEvent {
    enum Content {
        /// The response exists on OpenAI's side, with this ID.
        case started(String)
        /// A new stretch of text begins.
        case part
        /// More text, right after what came before.
        case text(String)
        /// An image is being generated.
        case image
        /// The response ended, well or badly: this is all of it.
        case finished(FetchedResponse)
        /// The stream broke. The response itself may still be running.
        case failed(APIError)
        case other
    }

    /// Where the event is in the response, to go on after it if the connection drops.
    let position: Int?
    let content: Content

    /// Reads a line of the stream. Nil for those that are not an event's data: its name, which the data
    /// repeats, and the blank ones between events.
    init?(line: Data) {
        let field = Data("data:".utf8)
        guard line.starts(with: field) else { return nil }
        let data = Data(line.dropFirst(field.count))
        guard let event = try? JSONDecoder().decode(Envelope.self, from: data) else { return nil }

        // Keepalives are numbered by connection, not by their place in the response.
        position = event.type == "keepalive" ? nil : event.sequenceNumber
        content = Self.content(of: event, data)
    }

    private static func content(of event: Envelope, _ data: Data) -> Content {
        if let response = event.response {
            return response.isRunning
                ? .started(response.id)
                : .finished(FetchedResponse(response: response, raw: rawResponse(in: data)))
        }

        switch event.type {
        case "response.output_text.delta", "response.refusal.delta":
            return .text(event.delta ?? "")
        case "response.content_part.added":
            return event.part?.type == "output_text" || event.part?.type == "refusal" ? .part : .other
        case "response.output_item.added":
            return event.item?.type == "image_generation_call" ? .image : .other
        case "error":
            let detail = event.error ?? event.detail
            return .failed(APIError(
                service: .openAI,
                message: detail.message ?? String(localized: "Something went wrong."),
                status: 400,
                code: detail.code,
                param: detail.param
            ))
        default:
            return .other
        }
    }

    /// The response alone, without the event it came in.
    private static func rawResponse(in data: Data) -> Data {
        guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let response = event["response"],
              let raw = try? JSONSerialization.data(withJSONObject: response, options: .withoutEscapingSlashes)
        else { return data }
        return raw
    }
}

/// The fields of every kind of event the app reads.
private struct Envelope: Decodable {
    struct Element: Decodable {
        let type: String?
    }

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

    let type: String
    let sequenceNumber: Int?
    let delta: String?
    let part: Element?
    let item: Element?
    let response: OpenAIResponse?
    /// What went wrong, in `error` events: in the event itself, or in an object of its own.
    let detail: Detail
    let error: Detail?

    enum CodingKeys: String, CodingKey {
        case type, delta, part, item, response, error
        case sequenceNumber = "sequence_number"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(String.self, forKey: .type)
        sequenceNumber = try? container.decodeIfPresent(Int.self, forKey: .sequenceNumber)
        delta = try? container.decodeIfPresent(String.self, forKey: .delta)
        part = try? container.decodeIfPresent(Element.self, forKey: .part)
        item = try? container.decodeIfPresent(Element.self, forKey: .item)
        response = try? container.decodeIfPresent(OpenAIResponse.self, forKey: .response)
        detail = try Detail(from: decoder)
        error = try? container.decodeIfPresent(Detail.self, forKey: .error)
    }
}
