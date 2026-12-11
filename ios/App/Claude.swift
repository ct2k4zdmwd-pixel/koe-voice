import Foundation

/// Minimal Claude Messages API client (raw HTTP; there is no official Swift SDK).
enum Claude {
    struct APIError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func systemPrompt() -> String {
        let dict = (Store.d.string(forKey: Store.dictionary) ?? "")
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var lines = [
            "あなたは音声入力キーボードのアシスタントです。ユーザーの発話の音声認識結果（誤認識を含むことがある）を受け取り、指示どおりに文章化します。",
            "音声認識の明らかな誤変換は文脈から正しい語に直してください。",
            "出力言語は、英訳の指示がない限り話者が話した言語に合わせてください。複数の言語が混ざっていても自然に扱ってください。",
            "出力はそのまま入力欄に挿入されます。完成した文章だけを出力し、前置き・説明・引用符は付けないでください。",
        ]
        if !dict.isEmpty {
            lines.append("次の固有名詞・用語は、近い読みの語が出てきたらこの表記に直してください: " + dict.joined(separator: "、"))
        }
        return lines.joined(separator: "\n")
    }

    static func polish(raw: String, mode: Mode) async throws -> String {
        try await send("【指示】\(mode.instruction)\n\n【音声認識結果】\n\(raw)")
    }

    static func edit(text: String, instruction: String) async throws -> String {
        try await send("次の文章を、話者の指示に従って書き直してください。\n\n【指示（音声認識結果）】\(instruction)\n\n【文章】\n\(text)")
    }

    private static func send(_ userText: String) async throws -> String {
        guard let key = Store.d.string(forKey: Store.apiKey), !key.isEmpty else {
            throw APIError(message: "Koeアプリの設定でAPIキーを入れてください")
        }
        let model = Store.modelID
        var body: [String: Any] = [
            "model": model,
            "max_tokens": 4000,
            "output_config": ["effort": "low"],
            "system": systemPrompt(),
            "messages": [["role": "user", "content": userText]],
        ]
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        if model != "claude-haiku-5-5" {
            // If a safety filter declines, the API retries on another model in the same call.
            req.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
            body["fallbacks"] = "default"
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            let msg = (json["error"] as? [String: Any])?["message"] as? String ?? "HTTP \(http.statusCode)"
            throw APIError(message: "AIエラー: \(msg)")
        }
        if json["stop_reason"] as? String == "refusal" {
            throw APIError(message: "AIがこの内容の処理を断りました")
        }
        let blocks = json["content"] as? [[String: Any]] ?? []
        let text = blocks.filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw APIError(message: "AIの返答が空でした") }
        return text
    }
}
