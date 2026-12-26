import Foundation

/// Minimal Gemini API client. The free tier has no web search, and Google may use what is sent to improve its products.
enum Gemini {
    static func send(_ userText: String, system: String, maxTokens: Int) async throws -> String {
        guard let key = Store.d.string(forKey: Store.geminiKey), !key.isEmpty else {
            throw Claude.APIError(message: "Koeアプリの設定でGeminiのAPIキーを入れてください")
        }
        let body: [String: Any] = [
            "systemInstruction": ["parts": [["text": system]]],
            "contents": [["role": "user", "parts": [["text": userText]]]],
            "generationConfig": ["maxOutputTokens": maxTokens, "thinkingConfig": ["thinkingLevel": "LOW"]],
            "store": false,
        ]
        var req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(Engine.geminiModel):generateContent")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            if http.statusCode == 429 { throw Claude.APIError(message: "Geminiの無料枠の上限に達しました。少し待つか、別のAIに切り替えてください") }
            let msg = (json["error"] as? [String: Any])?["message"] as? String ?? "HTTP \(http.statusCode)"
            throw Claude.APIError(message: "Geminiのエラー: \(msg)")
        }
        let candidate = (json["candidates"] as? [[String: Any]])?.first
        let parts = (candidate?["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
        let text = parts.filter { $0["thought"] as? Bool != true }
            .compactMap { $0["text"] as? String }.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            let reason = (json["promptFeedback"] as? [String: Any])?["blockReason"] as? String ?? candidate?["finishReason"] as? String
            throw Claude.APIError(message: "Geminiの返答が空でした" + (reason.map { "（\($0)）" } ?? ""))
        }
        if candidate?["finishReason"] as? String == "MAX_TOKENS" { throw Claude.APIError(message: "Geminiの返答が長すぎて途中で切れました") }
        return text
    }
}
