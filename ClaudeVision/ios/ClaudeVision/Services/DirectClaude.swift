import Foundation
import Security

// MARK: - Keychain

/// One secret in the iOS Keychain. It never leaves this iPhone (not in backups or iCloud).
struct KeychainItem {
    let service: String
    var account = "apiKey"

    private var base: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    func load() -> String {
        var query = base
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    func save(_ value: String) {
        SecItemDelete(base as CFDictionary)
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var add = base
        add[kSecValueData as String] = Data(trimmed.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}

enum AnthropicKey {
    private static let item = KeychainItem(service: "strix.anthropic")
    static func load() -> String { item.load() }
    static func save(_ key: String) { item.save(key) }
}

// MARK: - How the assistants answer in the glasses

enum GlassesPrompt {
    static func text(for who: AssistantKind, spanish: Bool) -> String {
        if spanish {
            return """
            Te llamas \(who.nick), funcionas con \(who.displayName) y hablas con el usuario por sus gafas inteligentes. \
            Tu respuesta se lee en voz alta: contesta en español con una o dos frases, sin listas, enlaces, símbolos ni emojis. \
            Di primero la respuesta y da más detalle solo si te lo piden. \
            Si viene una foto, es lo que el usuario está viendo. Si no se ve bien, dilo y pide otra foto. \
            No identifiques a personas por su cara. \
            Si el usuario está conduciendo o volando un dron, no le des nada que lo distraiga.
            """
        }
        return """
        Your name is \(who.nick), you run on \(who.displayName) and you talk to the user through their smart glasses. \
        Your answer is read aloud: reply in one or two sentences, with no lists, links, symbols or emoji. \
        Give the answer first and add detail only if asked. \
        If a photo is attached, it's what the user is looking at. If it isn't clear, say so and ask for another photo. \
        Don't identify people by their face. \
        If the user is driving or flying a drone, don't give them anything distracting.
        """
    }
}

// MARK: - Duet straight from the iPhone (Claude Messages API)

enum AnthropicError: LocalizedError {
    case api(status: Int, message: String)
    case refused
    case empty

    var errorDescription: String? {
        switch self {
        case .api(let status, let message):
            switch status {
            case 401, 403: return String(localized: "La clave de Anthropic no es válida.")
            case 429: return String(localized: "Anthropic dice que hay demasiadas preguntas. Espera un momento.")
            case 529: return String(localized: "Anthropic está saturado. Prueba en un momento.")
            default: return "Anthropic \(status): \(message.prefix(120))"
            }
        case .refused: return String(localized: "Duet no puede ayudar con eso.")
        case .empty: return String(localized: "Duet envió una respuesta vacía.")
        }
    }
}

/// Asks Claude straight from the phone, without a computer, and keeps the last few
/// exchanges so follow-up questions make sense. One request at a time.
final class AnthropicClient {
    private var history: [(role: String, text: String)] = []
    private static let maxTurns = 6
    private static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!

    func reset() { history.removeAll() }

    func ask(_ text: String, image: Data?, apiKey: String, model: String, spanish: Bool) async throws -> String {
        var messages: [[String: Any]] = history.map { ["role": $0.role, "content": $0.text] }
        var content: [[String: Any]] = []
        if let image {
            content.append([
                "type": "image",
                "source": ["type": "base64", "media_type": "image/jpeg", "data": image.base64EncodedString()],
            ])
        }
        content.append(["type": "text", "text": text])
        messages.append(["role": "user", "content": content])

        let model = model.isEmpty ? "claude-opus-5-6" : model
        var body: [String: Any] = [
            "model": model,
            // Room for its private reasoning too; the prompt keeps the answer short.
            "max_tokens": 4000,
            "system": GlassesPrompt.text(for: .claude, spanish: spanish),
            "output_config": ["effort": "low"],
            "messages": messages,
        ]
        var request = URLRequest(url: Self.endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 40
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !model.contains("haiku") {
            // If a safety filter stops the answer by mistake, another Claude model answers.
            request.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
            body["fallbacks"] = "default"
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200 else {
            let message = ((json?["error"] as? [String: Any])?["message"] as? String) ?? ""
            throw AnthropicError.api(status: status, message: message)
        }
        if let usage = json?["usage"] as? [String: Any] {
            let total = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"]
                .reduce(0) { $0 + ((usage[$1] as? Int) ?? 0) }
            await TokenMeter.shared.add(total, for: .claude)
        }
        if (json?["stop_reason"] as? String) == "refusal" { throw AnthropicError.refused }
        let blocks = json?["content"] as? [[String: Any]] ?? []
        let reply = blocks
            .filter { ($0["type"] as? String) == "text" }
            .compactMap { $0["text"] as? String }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.isEmpty else { throw AnthropicError.empty }

        history.append((role: "user", text: text))
        history.append((role: "assistant", text: reply))
        if history.count > Self.maxTurns * 2 { history.removeFirst(history.count - Self.maxTurns * 2) }
        return reply
    }
}
