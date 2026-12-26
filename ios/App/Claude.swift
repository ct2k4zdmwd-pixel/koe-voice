import Foundation

/// Minimal Claude Messages API client (raw HTTP; there is no official Swift SDK).
enum Claude {
    struct APIError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The user's own words, or "" when the dictionary is empty.
    static func dictionaryLine() -> String {
        let dict = (Store.d.string(forKey: Store.dictionary) ?? "")
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return dict.isEmpty ? "" : "次の固有名詞・用語は、近い読みの語が出てきたらこの表記に直してください: " + dict.joined(separator: "、")
    }

    static func systemPrompt() -> String {
        var lines = [
            "あなたは音声入力キーボードのアシスタントです。ユーザーの発話の音声認識結果（誤認識を含むことがある）を受け取り、指示どおりに文章化します。",
            "音声認識は同音異義語の漢字を間違えやすいので、文脈から正しい漢字に必ず直してください（例：「以外/意外」「会う/合う」「保証/保障/補償」「機能/昨日」「確立/確率」「対象/対称/対照」「講演/公演」「最期/最後」）。",
            "話者が「〇〇の絵文字」「〇〇マーク」と言ったら、その言葉は書かずに該当する絵文字1文字に置き換えてください（例：「メルカリ発送 星の絵文字」→「メルカリ発送⭐」、「ハートの絵文字」→「❤️」、「笑顔の絵文字」→「😊」、「チェックマーク」→「✅」）。",
            "表記は一般的なビジネス文書に合わせ、補助動詞・形式名詞はひらがな（〜していく、〜てください、〜とき、〜こと、できる）、それ以外は常用漢字で書いてください。人名・社名・専門用語で自信がないものは音のままカタカナやひらがなにせず、話者が言ったとおりに残してください。",
            "出力言語は、英訳の指示がない限り話者が話した言語に合わせてください。複数の言語が混ざっていても自然に扱ってください。",
            "出力はそのまま入力欄に挿入されます。完成した文章だけを出力し、前置き・説明・引用符は付けないでください。",
        ]
        let words = dictionaryLine()
        if !words.isEmpty { lines.append(words) }
        return lines.joined(separator: "\n")
    }

    static func polish(raw: String, mode: Mode) async throws -> String {
        if Engine.isLocal { return try await OnDevice.transform(raw, instruction: mode.instruction) }
        return try await send("【指示】\(mode.instruction)\n\n【音声認識結果】\n\(raw)")
    }

    /// Meeting notes from a long transcript.
    static func meetingNotes(transcript: String) async throws -> String {
        if Engine.isLocal {
            return try await OnDevice.transform(transcript, instruction: "会議の文字起こしを会議メモにしてください。見出しは「■ 要点」「■ 決まったこと」「■ やること」の3つで、それぞれ短い箇条書きにします。分からない項目は「なし」と書いてください。")
        }
        return try await send("""
        次は会議・打ち合わせの文字起こしです（音声認識なので誤認識や話者の区別がないことがあります）。
        読みやすい会議メモにしてください。構成：
        ■ 要点（3行以内）
        ■ 決まったこと
        ■ やること（担当・期限が分かれば併記）
        ■ 話し合った内容（話題ごとに短く）
        ■ 未決事項・次回確認
        分からない項目は「なし」と書いてください。

        【文字起こし】
        \(transcript)
        """, maxTokens: 8000)
    }

    /// Applies a mode to an already-transcribed text (file transcription).
    static func apply(mode: Mode, to text: String) async throws -> String {
        if Engine.isLocal { return try await OnDevice.transform(text, instruction: mode.instruction) }
        return try await send("【指示】\(mode.instruction)\n\n【音声認識結果】\n\(text)", maxTokens: 8000)
    }

    static func edit(text: String, instruction: String) async throws -> String {
        if Engine.isLocal {
            return try await OnDevice.respond(system: "文章を指示どおりに書き直し、書き直した文章だけを出力してください。", prompt: "【指示】\(instruction)\n\n【文章】\n\(text)")
        }
        return try await send("次の文章を、話者の指示に従って書き直してください。\n\n【指示（音声認識結果）】\(instruction)\n\n【文章】\n\(text)")
    }

    /// "Ask anything": answer a spoken question, optionally about the selected / nearby text.
    static func ask(question: String, context: String) async throws -> String {
        var prompt = "【質問（音声認識結果）】\(question)"
        if !context.isEmpty { prompt += "\n\n【入力欄で選択中または直前の文章】\n\(context)" }
        if Engine.current != .claude {
            // No web search here (the built-in AI and Gemini's free tier don't have it).
            let system = "質問に、質問と同じ言語で、前置きなしで簡潔に答えてください。文章が添えられていれば、その文章について答えてください。最新の情報や確かでないことは、分からないと答えてください。"
            if Engine.isLocal { return try await OnDevice.respond(system: system, prompt: prompt) }
            return try await Gemini.send(prompt, system: system, maxTokens: 4000)
        }
        let system = """
        あなたは音声入力キーボードに組み込まれたAIアシスタントです。ユーザーが話した質問（音声認識結果、誤認識を含むことがある）に答えます。
        文章が添えられていて質問がその文章についてのもの（要約して、短くして、返信を考えて など）なら、その文章を対象にしてください。
        最新の情報が必要なときだけweb検索を使ってください。
        回答はスマホのキーボード上に表示され、そのまま入力欄に挿入されることもあるので、前置きなしで簡潔に、質問と同じ言語で答えてください。
        """
        let tools: [[String: Any]] = [["type": "web_search_20260318", "name": "web_search", "max_uses": 3]]
        return try await send(prompt, system: system, tools: tools)
    }

    private static func send(_ userText: String, system: String? = nil, tools: [[String: Any]]? = nil, maxTokens: Int = 4000) async throws -> String {
        if Engine.current == .gemini { return try await Gemini.send(userText, system: system ?? systemPrompt(), maxTokens: maxTokens) }
        guard let key = Store.d.string(forKey: Store.apiKey), !key.isEmpty else {
            throw APIError(message: "Koeアプリの設定でAPIキーを入れるか、別のAIを選んでください")
        }
        let model = Store.modelID
        var body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "output_config": ["effort": "low"],
            "system": system ?? systemPrompt(),
        ]
        if let tools { body["tools"] = tools }
        var messages: [[String: Any]] = [["role": "user", "content": userText]]
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 180
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        if model != "claude-haiku-5-5" {
            // If a safety filter declines, the API retries on another model in the same call.
            req.setValue("server-side-fallback-2026-07-01", forHTTPHeaderField: "anthropic-beta")
            body["fallbacks"] = "default"
        }
        var blocks: [[String: Any]] = []
        // Server tools (web search) can pause a long turn; resend to let it continue.
        for _ in 0..<3 {
            body["messages"] = messages
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            var (data, resp) = try await URLSession.shared.data(for: req)
            if (resp as? HTTPURLResponse)?.statusCode == 400, body["fallbacks"] != nil,
               String(decoding: data, as: UTF8.self).contains("fallback") {
                // This model doesn't take the fallback option: ask again without it.
                body["fallbacks"] = nil
                req.setValue(nil, forHTTPHeaderField: "anthropic-beta")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
                (data, resp) = try await URLSession.shared.data(for: req)
            }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                let msg = (json["error"] as? [String: Any])?["message"] as? String ?? "HTTP \(http.statusCode)"
                throw APIError(message: "AIエラー: \(msg)")
            }
            let stop = json["stop_reason"] as? String
            if stop == "refusal" { throw APIError(message: "AIがこの内容の処理を断りました") }
            let content = json["content"] as? [[String: Any]] ?? []
            blocks += content
            guard stop == "pause_turn" else { break }
            messages.append(["role": "assistant", "content": content])
        }
        let text = blocks.filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw APIError(message: "AIの返答が空でした") }
        return text
    }
}
