import Foundation
import KanaKanjiConverterModuleWithDefaultDictionary

/// Romaji → kana → kanji conversion using the open-source azooKey engine (MIT).
/// All engine calls run on one background queue so typing never waits on the dictionary.
final class Converter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "koe.converter", qos: .userInteractive)
    private var converter: KanaKanjiConverter?
    private var options: ConvertRequestOptions?
    private var generation = 0
    /// Off in personal-information fields so nothing typed there is remembered.
    var learning = true

    /// What the user is typing (owned by the main thread).
    var composing = ComposingText()

    var isComposing: Bool { !composing.convertTarget.isEmpty }
    var display: String { composing.convertTarget }

    func warmUp() {
        queue.async {
            self.setUpIfNeeded()
            var probe = ComposingText()
            probe.insertAtCursorPosition("a", inputStyle: .roman2kana)
            _ = self.converter?.requestCandidates(probe, options: self.options!)
            self.converter?.stopComposition()
        }
    }

    private func setUpIfNeeded() {
        guard converter == nil else { return }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("azooKey", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        converter = KanaKanjiConverter.withDefaultDictionary()
        options = ConvertRequestOptions(
            N_best: 10,
            requireJapanesePrediction: .autoMix,
            requireEnglishPrediction: .disabled,
            keyboardLanguage: .ja_JP,
            englishCandidateInRoman2KanaInput: true,
            learningType: .inputAndOutput,
            memoryDirectoryURL: dir,
            sharedContainerURL: dir,
            textReplacer: .withDefaultEmojiDictionary(),
            specialCandidateProviders: nil,
            metadata: .init(versionString: "Koe")
        )
    }

    /// Requests candidates for the current input; only the newest request's result is delivered.
    func requestCandidates(_ done: @escaping ([Candidate]) -> Void) {
        generation += 1
        let gen = generation
        let snapshot = composing
        queue.async {
            self.setUpIfNeeded()
            guard gen == self.generation, let converter = self.converter, let options = self.options else { return }
            let result = converter.requestCandidates(snapshot, options: options)
            var seen = Set<String>()
            let list = result.mainResults.filter { seen.insert($0.text).inserted }
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                done(list)
            }
        }
    }

    /// The user picked a candidate: remember it for learning and drop the converted prefix.
    func commit(_ candidate: Candidate) {
        composing.prefixComplete(composingCount: candidate.composingCount)
        guard learning else { if !isComposing { reset() }; return }
        queue.async {
            self.converter?.setCompletedData(candidate)
            self.converter?.updateLearningData(candidate)
        }
        if !isComposing { reset() }
    }

    func reset() {
        generation += 1
        composing = ComposingText()
        queue.async { self.converter?.stopComposition() }
    }
}
