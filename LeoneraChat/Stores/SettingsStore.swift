import Foundation
import Observation

/// What the app is told to do: the API keys, kept in the Keychain, the models, and how they answer.
@MainActor
@Observable
final class SettingsStore {
    private var storedAPIKey = Keychain.read(Keys.openAI)
    private var storedGroqKey = Keychain.read(Keys.groq)
    private var storedTextModel = UserDefaults.standard.string(forKey: Keys.textModel) ?? "gpt-6.2-sol"
    private var storedImageModel = UserDefaults.standard.string(forKey: Keys.imageModel) ?? "gpt-image-2.5-sunburst"
    /// By model, for those the user changed from their default.
    private var storedEfforts = UserDefaults.standard.dictionary(forKey: Keys.efforts) as? [String: String] ?? [:]
    private var storedStreaming = UserDefaults.standard.object(forKey: Keys.streaming) as? Bool ?? true
    /// A copy of what `/v1/models` answers, asked for again whenever the key changes.
    private var storedModels = UserDefaults.standard.stringArray(forKey: Keys.models) ?? []

    @ObservationIgnored private var modelsRefreshed = false

    private enum Keys {
        static let openAI = "openai-api-key"
        static let groq = "groq-api-key"
        static let textModel = "text-model"
        static let imageModel = "image-model"
        static let efforts = "efforts"
        static let streaming = "streaming"
        static let models = "models"
    }

    var apiKey: String {
        get { storedAPIKey }
        set {
            storedAPIKey = newValue
            Keychain.write(newValue, for: Keys.openAI)
        }
    }

    /// Dictation goes through Groq, whose key is not OpenAI's.
    var groqKey: String {
        get { storedGroqKey }
        set {
            storedGroqKey = newValue
            Keychain.write(newValue, for: Keys.groq)
        }
    }

    var textModel: String {
        get { storedTextModel }
        set {
            storedTextModel = newValue
            UserDefaults.standard.set(newValue, forKey: Keys.textModel)
        }
    }

    var imageModel: String {
        get { storedImageModel }
        set {
            storedImageModel = newValue
            UserDefaults.standard.set(newValue, forKey: Keys.imageModel)
        }
    }

    /// Whether replies are shown as they are written, or once they are finished.
    var streaming: Bool {
        get { storedStreaming }
        set {
            storedStreaming = newValue
            UserDefaults.standard.set(newValue, forKey: Keys.streaming)
        }
    }

    /// The effort chosen for a model, if it takes it. Nil for the model's default.
    func effort(for model: String) -> Effort? {
        guard let effort = storedEfforts[model].flatMap(Effort.init(rawValue:)),
              ModelCatalog.efforts(for: model).contains(effort)
        else { return nil }
        return effort
    }

    func setEffort(_ effort: Effort?, for model: String) {
        storedEfforts[model] = effort?.rawValue
        UserDefaults.standard.set(storedEfforts, forKey: Keys.efforts)
    }

    var responseOptions: ResponseOptions {
        ResponseOptions(
            model: textModel,
            effort: effort(for: textModel),
            imageModel: imageModel,
            imageEffort: effort(for: imageModel),
            stream: streaming
        )
    }

    var availableModels: [String] {
        get { storedModels }
        set {
            storedModels = newValue
            UserDefaults.standard.set(newValue, forKey: Keys.models)
        }
    }

    var textModelOptions: [String] { ModelCatalog.textOptions(availableModels, current: textModel) }
    var imageModelOptions: [String] { ModelCatalog.imageOptions(availableModels, current: imageModel) }

    /// Refreshes the list of models once per launch, in case new ones became available.
    func refreshModels() async {
        guard !modelsRefreshed, !apiKey.isEmpty else { return }
        modelsRefreshed = true
        do {
            availableModels = try await OpenAIClient(apiKey: apiKey).modelIDs()
        } catch {
            modelsRefreshed = false
        }
    }

    /// Checks the OpenAI key and keeps it. Throws when OpenAI rejects it or can't be reached.
    func signIn(with key: String) async throws {
        do {
            let models = try await OpenAIClient(apiKey: key).modelIDs()
            availableModels = models
            modelsRefreshed = true
        } catch let error as APIError where error.status == 401 || error.status == 0 {
            throw error
        } catch {
            // Restricted keys may not be allowed to list models but can still create responses.
        }
        apiKey = key
    }

    /// Checks the Groq key and keeps it.
    func saveGroqKey(_ key: String) async throws {
        do {
            try await GroqClient(apiKey: key).checkKey()
        } catch let error as APIError where error.status == 401 || error.status == 0 {
            throw error
        } catch {
            // A key that may not list the models may still transcribe.
        }
        groqKey = key
    }
}

enum ModelCatalog {
    /// Models documented as supporting the image generation tool, shown until the key's own list loads.
    private static let suggestedText = [
        "gpt-6.2-sol", "gpt-5.5", "gpt-5.4-mini", "gpt-5.4-nano", "gpt-5.2", "gpt-5-nano", "o3",
        "gpt-4.1", "gpt-4.1-mini", "gpt-4.1-nano", "gpt-4o", "gpt-4o-mini",
    ]

    private static let suggestedImage = [
        "gpt-image-2.5-sunburst", "gpt-image-2.5-flare", "gpt-image-2", "gpt-image-1.5", "gpt-image-1",
        "gpt-image-1-mini",
    ]

    private static let snapshot = #"-\d{4}-\d{2}-\d{2}$"#
    private static let notAChatModel =
        #"image|audio|realtime|tts|transcribe|search|embedding|moderation|instruct|codex|oss|diarize|deep-research|computer-use|chat-latest"#

    static func textOptions(_ ids: [String], current: String) -> [String] {
        let models = ids.filter {
            matches($0, #"^(gpt-\d|o\d)"#) && !matches($0, snapshot) && !matches($0, notAChatModel)
        }
        return withCurrent(models.isEmpty ? suggestedText : models, current)
    }

    static func imageOptions(_ ids: [String], current: String) -> [String] {
        let models = ids.filter { matches($0, #"^(chatgpt-)?gpt-image"#) && !matches($0, snapshot) }
        return withCurrent(models.isEmpty ? suggestedImage : models, current)
    }

    /// The efforts a model takes, as documented on its page: the API doesn't tell, and rejects any other.
    /// Empty for models without one, and for those not known here.
    static func efforts(for model: String) -> [Effort] {
        switch model.replacingOccurrences(of: snapshot, with: "", options: .regularExpression) {
        case "gpt-6.3-astra", "gpt-6.2-astra", "gpt-6.2-sol", "gpt-6.1-sol", "gpt-6-astra":
            [.low, .medium, .high, .xhigh, .max]
        case "gpt-6.1-terra", "gpt-6-sol", "gpt-6-luna",
             "gpt-5.6", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna":
            [.off, .low, .medium, .high, .xhigh, .max]
        case "gpt-5.5", "gpt-5.4", "gpt-5.4-mini", "gpt-5.4-nano", "gpt-5.2":
            [.off, .low, .medium, .high, .xhigh]
        case "gpt-5.5-pro", "gpt-5.4-pro", "gpt-5.2-pro":
            [.medium, .high, .xhigh]
        case "gpt-5.1":
            [.off, .low, .medium, .high]
        // The image generation tool calls it `complexity`. Earlier image models have none.
        case "gpt-image-2.6-sunburst", "gpt-image-2.6-flare":
            [.low, .medium, .high]
        default:
            []
        }
    }

    private static func matches(_ id: String, _ pattern: String) -> Bool {
        id.range(of: pattern, options: .regularExpression) != nil
    }

    private static func withCurrent(_ models: [String], _ current: String) -> [String] {
        models.contains(current) ? models : [current] + models
    }
}
