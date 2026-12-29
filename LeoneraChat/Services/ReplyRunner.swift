import Foundation

/// Where a reply lives: the chat's conversation, or a mini app's last run.
@MainActor
protocol ReplyHost: AnyObject {
    func reply(_ id: UUID) -> Message?
    /// Changes the reply, if it is still there.
    func update(reply id: UUID, _ change: (inout Message) -> Void)
    func save()
    /// Whether the raw JSON of the request and the response is kept with the reply, to be shown in the app.
    var keepsRaw: Bool { get }
}

/// What the chat and the mini apps share: a background response followed until it ends, and its output
/// written into the message that shows it.
@MainActor
enum ReplyRunner {
    private static let pollInterval: Duration = .seconds(2)
    /// Consecutive connection failures tolerated while following a response, e.g. while the phone is locked.
    private static let maxFailures = 8
    /// How often streamed text is shown: rendering it on every word would be too much work.
    private static let refreshInterval: Duration = .milliseconds(80)

    /// Models OpenAI refused to stream since the app was opened.
    private static var unstreamable: Set<String> = []

    /// Creates the response, and follows it until it ends.
    static func send(_ request: ResponseRequest, apiKey: String, host: ReplyHost, reply id: UUID) async throws {
        let client = OpenAIClient(apiKey: apiKey)
        var request = request
        if unstreamable.contains(request.model) { request.stream = false }

        if request.stream {
            let body = try await Self.body(of: request, host: host, reply: id)
            try Task.checkCancellation()
            var failures = 0
            do {
                let last = try await read(client.streamResponse(body), failures: &failures, host: host, reply: id)
                return await complete(last, host: host, reply: id)
            } catch let error as APIError {
                if let responseID = host.reply(id)?.responseId {
                    // Only the connection was lost: the response goes on without it.
                    return try await follow(client, responseID: responseID, first: nil, host: host, reply: id)
                }
                // Some models are only streamed to verified organizations. The rest get the reply whole.
                guard error.status == 400, error.param == "stream" else { throw error }
                unstreamable.insert(request.model)
                request.stream = false
            }
        }

        let created = try await client.createResponse(Self.body(of: request, host: host, reply: id))
        host.update(reply: id) { $0.responseId = created.response.id }
        host.save()
        try await follow(client, responseID: created.response.id, first: created, host: host, reply: id)
    }

    /// Picks up a response created earlier, e.g. before the app was closed.
    static func resume(apiKey: String, host: ReplyHost, reply id: UUID) async throws {
        guard let responseID = host.reply(id)?.responseId else { throw CancellationError() }
        try await follow(OpenAIClient(apiKey: apiKey), responseID: responseID, first: nil, host: host, reply: id)
    }

    /// Marks the reply as failed with what went wrong, if it was still waiting.
    static func fail(_ host: ReplyHost, reply id: UUID, error: Error) {
        var changed = false
        host.update(reply: id) { message in
            guard message.status == .pending else { return }
            changed = true
            message.status = .failed
            message.phase = nil
            message.error = describe(error, responseID: message.responseId)
        }
        if changed { host.save() }
    }

    /// Cancels the response on OpenAI's side too. Nobody waits for the answer.
    static func cancel(responseID: String?, apiKey: String) {
        guard let responseID else { return }
        Task.detached {
            try? await OpenAIClient(apiKey: apiKey).cancelResponse(responseID)
        }
    }

    /// The request's JSON, kept exactly as it is sent when the host shows it.
    private static func body(of request: ResponseRequest, host: ReplyHost, reply id: UUID) async throws -> Data {
        let body = try OpenAIClient.body(for: request)
        guard host.keepsRaw else { return body }

        let file = await Task.detached { try? BlobStore.save(body, mimeType: "application/json") }.value
        let previous = host.reply(id)?.rawRequest
        host.update(reply: id) { $0.rawRequest = file }
        host.save()
        if let previous { BlobStore.delete([previous]) }
        return body
    }

    /// Shows a response as it is written, and returns it once it ends. Any event proves the connection
    /// works, and forgets its earlier failures.
    private static func read(
        _ events: AsyncThrowingStream<StreamEvent, Error>,
        failures: inout Int,
        host: ReplyHost,
        reply id: UUID
    ) async throws -> FetchedResponse {
        /// Text not shown yet, and the last event read: they are written together, so that a stream
        /// picked up after that event neither repeats nor misses any text.
        var text = ""
        var position: Int?
        var refreshed = ContinuousClock.now

        for try await event in events {
            failures = 0
            position = event.position ?? position

            switch event.content {
            case .text(let more):
                text += more
                if refreshed.duration(to: .now) < refreshInterval { continue }
            case .part:
                if host.reply(id)?.text.isEmpty == false || !text.isEmpty { text += "\n\n" }
            case .started(let responseID):
                if host.reply(id)?.responseId == nil {
                    host.update(reply: id) { message in
                        message.responseId = responseID
                        message.lastEvent = position ?? 0
                    }
                    host.save()
                }
            case .image:
                // Until the end: the image is shown with the finished response.
                host.update(reply: id) { message in
                    if message.status == .pending { message.phase = .image }
                }
            case .finished(let response):
                return response
            case .failed(let error):
                throw error
            case .other:
                break
            }

            host.update(reply: id) { message in
                guard message.status == .pending else { return }
                if !text.isEmpty { message.text += text }
                if let position { message.lastEvent = position }
            }
            text = ""
            refreshed = .now
        }

        try Task.checkCancellation()
        throw APIError(service: .openAI, message: "The stream was cut short", status: 0, code: nil)
    }

    /// Goes on with a response that already exists: as a stream if it was created as one, or asking for
    /// it every few seconds.
    private static func follow(
        _ client: OpenAIClient,
        responseID: String,
        first: FetchedResponse?,
        host: ReplyHost,
        reply id: UUID
    ) async throws {
        var fetched = first
        var failures = 0
        var streamedUpTo = host.reply(id)?.lastEvent

        while true {
            if let response = fetched?.response {
                guard response.isRunning else { break }
                let phase: Message.Phase = response.isGeneratingImage ? .image : .thinking
                host.update(reply: id) { message in
                    if message.status == .pending, message.phase != phase { message.phase = phase }
                }
            }
            if fetched != nil || failures > 0 { try await Task.sleep(for: pollInterval) }

            do {
                if let position = streamedUpTo {
                    let events = client.resumeStream(responseID, after: position)
                    fetched = try await read(events, failures: &failures, host: host, reply: id)
                } else {
                    fetched = try await client.retrieveResponse(responseID)
                    failures = 0
                }
            } catch let error as APIError where error.isTransient {
                failures += 1
                if failures >= maxFailures { throw error }
                if streamedUpTo != nil { streamedUpTo = host.reply(id)?.lastEvent }
            } catch is APIError where streamedUpTo != nil {
                // The stream can't be picked up any more. The response itself still can.
                streamedUpTo = nil
            }
        }

        if let last = fetched { await complete(last, host: host, reply: id) }
    }

    /// Writes a response that ended into its message.
    private static func complete(_ last: FetchedResponse, host: ReplyHost, reply id: UUID) async {
        let output = await store(last, keepsRaw: host.keepsRaw)

        var finished = false
        host.update(reply: id) {
            finished = finish(&$0, response: last.response, text: output.text, images: output.images, raw: output.raw)
        }
        if finished {
            host.save()
        } else {
            // Stopped while the images were on their way.
            BlobStore.delete(output.images.flatMap { [$0.full, $0.input] } + [output.raw].compactMap { $0 })
        }
    }

    /// Writes the generated images to disk, each with the lighter copy sent back in later turns, and the
    /// response's JSON when it is kept.
    private nonisolated static func store(
        _ fetched: FetchedResponse,
        keepsRaw: Bool
    ) async -> (text: String, images: [GeneratedImage], raw: StoredFile?) {
        let (text, images) = fetched.response.read()
        let generated = images.compactMap { data -> GeneratedImage? in
            guard let full = try? BlobStore.save(data, mimeType: ImageProcessing.mimeType(of: data)) else { return nil }
            guard let prepared = try? ImageProcessing.prepare(data),
                  let input = try? BlobStore.save(prepared.data, mimeType: prepared.mimeType)
            else { return GeneratedImage(full: full, input: full) }
            return GeneratedImage(full: full, input: input)
        }
        var raw: StoredFile?
        if keepsRaw { raw = try? BlobStore.save(fetched.raw, mimeType: "application/json") }
        return (text, generated, raw)
    }

    /// Writes a finished response into its message. False when the message stopped waiting for it.
    private static func finish(
        _ message: inout Message,
        response: OpenAIResponse,
        text: String,
        images: [GeneratedImage],
        raw: StoredFile?
    ) -> Bool {
        guard message.status == .pending else { return false }

        // What was streamed stays when a response that failed comes back without its text.
        if !text.isEmpty { message.text = text }
        message.images = images
        message.rawResponse = raw
        message.phase = nil

        switch response.status {
        case "failed":
            message.status = .failed
            message.error = MessageError(message: response.error?.message ?? String(localized: "Something went wrong."))
        case "cancelled":
            message.status = .cancelled
        default:
            message.status = .done
            if response.status == "incomplete" {
                if let reason = response.incompleteDetails?.reason {
                    message.notice = String(localized: "The response is incomplete (\(reason)).")
                } else {
                    message.notice = String(localized: "The response is incomplete.")
                }
            } else if message.text.isEmpty && images.isEmpty {
                message.notice = String(localized: "The response was empty.")
            }
        }
        return true
    }

    private static func describe(_ error: Error, responseID: String?) -> MessageError {
        if let error = error as? APIError {
            return MessageError(
                message: error.status == 0
                    ? String(localized: "Couldn't reach OpenAI. Check your connection and try again.")
                    : error.message,
                auth: error.status == 401,
                resumable: responseID != nil && error.isTransient
            )
        }
        if error is CancellationError {
            return MessageError(message: String(localized: "The request was interrupted."), resumable: responseID != nil)
        }
        return MessageError(message: String(localized: "Something went wrong."))
    }
}
