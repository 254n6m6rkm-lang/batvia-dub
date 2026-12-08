import SwiftUI
import VoiceStudioKit
import UniformTypeIdentifiers
@preconcurrency import Translation

/// A deliberately bounded, foreground-only alternative. No Qwen, no voice cloning.
/// Whisper and Supertonic are loaded sequentially; Apple handles translation.
@available(iOS 18.0, *)
struct BatviaLightDubView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.vsTheme) private var theme
    @State private var source: SelectedMedia?
    @State private var chooser = false
    @State private var importing = false
    @State private var loading = false
    @State private var sourceCode = "en"
    @State private var targetCode = "tr"
    @State private var configuration: TranslationSession.Configuration?
    @State private var running = false
    @State private var processing = false
    @State private var phase = ""
    @State private var fraction = 0.0
    @State private var failure: String?
    @State private var result: SharedFile?
    @State private var playing: SharedFile?
    @State private var sharing: SharedFile?
    @State private var audioOnly = false

    init(initialSource: SelectedMedia? = nil) {
        _source = State(initialValue: initialSource)
    }
    private var asr: PhoneModel? { model.phone.models.first { $0.id == "whisper-tiny-int8" } }
    private var tts: PhoneModel? { model.phone.models.first { $0.id == "supertonic3-int8" } }
    private var items: [PhoneModel] { [asr, tts].compactMap { $0 } }
    private var fits: Bool { items.count == 2 && items.allSatisfy { $0.fits() } }
    private var ready: Bool { fits && items.allSatisfy { model.phone.ready($0) } }
    private let inputCodes = ["en", "de", "fr", "es", "it", "pt", "ru", "ar", "ja", "ko", "zh"]
    private let outputCodes = ["tr", "en", "de", "fr", "es", "it", "pt", "ru", "ar", "ja", "ko", "nl", "pl", "th", "uk", "vi", "hi", "id"]
    private func tr(_ a: String, _ b: String) -> String { model.batviaText(a, b) }

    var body: some View {
        Page {
            Card {
                Label(tr("Cihaz dostu dublaj", "Device-friendly dubbing"), systemImage: "bolt.shield.fill")
                    .font(.headline).foregroundStyle(theme.color("messageAction"))
                Text(tr("Apple çevirisi + Whisper Tiny + Supertonic. Orijinal sesi klonlamaz; seçtiğiniz dilde hazır yapay ses kullanır. İlk testte en fazla 60 saniye video.", "Apple translation + Whisper Tiny + Supertonic. Uses a standard synthetic voice, not a clone. Videos up to 60 seconds in this beta."))
                    .font(.subheadline)
                Text(tr("İlk kullanımda dil ve ses modelleri indirilir.", "Language and speech models download on first use."))
                    .font(.caption).foregroundStyle(theme.color("textMuted"))
            }
            Group {
                if let source {
                    DubFileCard(name: source.name) { self.source = nil; failure = nil; result = nil }
                } else {
                    DubSourceButton { chooser = true }
                }
                if loading { ProgressView(tr("Video hazırlanıyor", "Preparing video")) }
                Card {
                    Picker(tr("Videonun dili", "Video language"), selection: $sourceCode) {
                        ForEach(inputCodes, id: \.self) { code in
                            Text(model.batviaLanguageName(code, fallback: code)).tag(code)
                        }
                    }
                    .pickerStyle(.menu)
                    Divider()
                    Picker(tr("Hedef dil", "Target language"), selection: $targetCode) {
                        ForEach(outputCodes, id: \.self) { code in
                            Text(model.batviaLanguageName(code, fallback: code)).tag(code)
                        }
                    }
                    .pickerStyle(.menu)
                    Divider()
                    Toggle(tr("Yalnızca ses", "Audio only"), isOn: $audioOnly)
                }
                if !fits {
                    Text(tr("Bu cihaz hafif modellerin bellek gereksinimini de karşılamıyor.", "This device does not meet the lightweight model memory requirements."))
                        .foregroundStyle(theme.color("error"))
                } else if !ready {
                    LocalDownloadPrompt(items: items, feature: "mobile.tabs.dub", prominent: true)
                }
            }.disabled(running || loading)
            if let failure {
                Card {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(theme.color("error"))
                }
            }
            if running {
                Card {
                    Text(phase).font(.headline)
                    ProgressView(value: fraction)
                    Text("\(Int(fraction * 100))%").font(.caption.monospacedDigit())
                    Button(tr("İptal", "Cancel"), role: .cancel) {
                        configuration = nil
                        if !processing { running = false }
                    }
                }
            }
            if let result {
                Card {
                    Label(tr("Dublaj tamamlandı", "Dub complete"), systemImage: "checkmark.circle.fill")
                        .font(.headline)
                    Button(tr("Oynat", "Play"), systemImage: "play.fill") { playing = result }
                        .studioButton(.secondary)
                    Button(tr("Paylaş / Kaydet", "Share / Save"), systemImage: "square.and.arrow.up") { sharing = result }
                        .studioButton(.secondary)
                }
            }
        }
        .navigationTitle(tr("Hafif dublaj", "Lightweight dubbing"))
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            DubStartButton(busy: running || loading, action: start)
                .disabled(!ready || source == nil || sourceCode == targetCode || running || loading || model.busy || model.phone.activeDub != nil)
        }
        .batviaMediaSource(presented: $chooser, loading: $loading, openFiles: { importing = true }) { picked in
            source = picked.first; failure = nil; result = nil
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.movie, .audio]) { reply in
            switch reply {
            case .success(let url): source = SelectedMedia(url: url); failure = nil; result = nil
            case .failure: failure = tr("Video açılamadı.", "Could not open media.")
            }
        }
        .translationTask(configuration) { session in
            await process(session)
        }
        .sheet(item: $playing) { file in PhoneDubPlayback(url: file.url) }
        .sheet(item: $sharing) { file in ShareSheet(items: [file.url]) }
        .task { await model.phone.refresh() }
        .onDisappear { configuration = nil; if !processing { running = false } }
    }

    private func start() {
        guard ready, source != nil, sourceCode != targetCode, !running else { return }
        result = nil; failure = nil; fraction = 0; running = true
        phase = tr("Çeviri hazırlanıyor", "Preparing translation")
        configuration = TranslationSession.Configuration(source: Locale.Language(identifier: sourceCode),
                                                          target: Locale.Language(identifier: targetCode))
    }

    private func process(_ session: TranslationSession) async {
        guard running, !processing, let source, let asr, let tts, let engine = model.phone.engine, let store = model.phone.store else {
            if !processing { running = false; configuration = nil }
            return
        }
        processing = true
        defer { running = false; processing = false; configuration = nil }
        let target = targetCode
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("BatviaLight-\(UUID().uuidString)", isDirectory: true)
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: folder) } }
        let access = source.url.startAccessingSecurityScopedResource()
        defer { if access { source.url.stopAccessingSecurityScopedResource() } }
        do {
            try Task.checkCancellation()
            guard asr.fits(), tts.fits(), tts.languages.contains(target) else { throw ClientError("mobile.local.model_incompatible") }
            try await store.checkPermission(asr); try await store.checkPermission(tts)
            try await session.prepareTranslation()
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            phase = tr("Videodan ses çıkarılıyor", "Extracting audio")
            let original = try await AVPhoneAudioDecoder().decode(source: source.url,
                output: folder.appendingPathComponent("original.pcm"), maxSeconds: 60, progress: { _ in })
            let total = try original.frames
            guard total > 0 else { throw ClientError("mobile.simple.no_speech") }
            phase = tr("Konuşma yazıya dökülüyor", "Transcribing speech")
            var segments: [SpeechSegment] = []
            for start in stride(from: 0, to: total, by: 480_000) {
                try Task.checkCancellation()
                let count = min(480_000, total - start)
                let chunk = try original.read(start: start, count: count)
                let offset = Double(start) / 24_000
                let duration = Double(count) / 24_000
                if count >= 2400 && chunk.samples.contains(where: { abs($0) > 0.001 }) {
                    let recognized = try await engine.transcribeSegments(model: asr, audio: chunk, progress: { _ in })
                    for item in recognized where item.start.isFinite && item.end.isFinite && item.start >= 0 && item.end > item.start && item.start < duration {
                        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty {
                            segments.append(SpeechSegment(start: offset + item.start, end: offset + min(item.end, duration), text: text))
                        }
                    }
                }
                fraction = 0.1 + 0.2 * Double(start + count) / Double(total)
            }
            guard !segments.isEmpty, segments.count <= 150 else { throw ClientError("mobile.simple.no_speech") }
            phase = tr("Metin çevriliyor", "Translating text")
            var translated: [String] = []
            for (index, segment) in segments.enumerated() {
                try Task.checkCancellation()
                let reply = try await session.translate(segment.text)
                let text = reply.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { throw ClientError("mobile.simple.dub_failed") }
                translated.append(text)
                fraction = 0.3 + 0.2 * Double(index + 1) / Double(segments.count)
            }
            phase = tr("Yeni ses oluşturuluyor", "Generating speech")
            let voice = try tts.selectingLanguage(target)
            var pieces: [(Int, PCMFile)] = []
            for (index, segment) in segments.enumerated() {
                try Task.checkCancellation()
                let speech = try await engine.synthesize(model: voice, text: translated[index], speaker: 0, speed: 1, progress: { _ in })
                let start = Int(segment.start * 24_000)
                let frames = min(total - start, max(1, Int((segment.end - segment.start) * 24_000)))
                let audio = try Self.resample(speech)
                let fitted = try fitTiming(audio, frames: frames)
                let file = folder.appendingPathComponent("piece-\(index).pcm")
                try PCMFile.write(fitted, to: file)
                pieces.append((start, PCMFile(file)))
                fraction = 0.5 + 0.35 * Double(index + 1) / Double(segments.count)
            }
            try Task.checkCancellation()
            phase = tr("Video hazırlanıyor", "Exporting video")
            let mix = try mixTimeline(to: folder.appendingPathComponent("mix.pcm"), frames: total, segments: pieces)
            let wave = folder.appendingPathComponent("dub.wav")
            try mix.markSynthetic(to: wave)
            fraction = 0.9
            let exported = try await AVPhoneDubMedia().finish(source: source.url, markedWave: wave,
                output: folder.appendingPathComponent("Batvia-Dub-\(target)"), audioOnly: audioOnly, progress: { _ in })
            try Task.checkCancellation()
            // Retain just the exported result, not intermediate speech or source audio.
            for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where file != exported {
                try? FileManager.default.removeItem(at: file)
            }
            completed = true; fraction = 1; result = SharedFile(url: exported)
        } catch is CancellationError {
            failure = tr("İşlem iptal edildi.", "Processing cancelled.")
        } catch {
            if let error = error as? ClientError {
                failure = model.t(error.key)
            } else {
                failure = tr("Dublaj tamamlanamadı. Dil paketlerini, boş alanı ve video süresini kontrol edin.", "Dubbing failed. Check language packs, free storage and video duration.")
            }
        }
    }

    /// Convert supported local speech output to the media pipeline's 24 kHz mono format.
    private static func resample(_ audio: LocalAudio) throws -> LocalAudio {
        guard audio.sampleRate > 0, audio.sampleRate <= 192_000, !audio.samples.isEmpty,
              audio.samples.count <= audio.sampleRate * 120 else { throw ClientError("mobile.errors.audio") }
        if audio.sampleRate == 24_000 { return audio }
        let ratio = Double(audio.sampleRate) / 24_000
        let count = max(1, Int(Double(audio.samples.count) / ratio))
        var samples = [Float](); samples.reserveCapacity(count)
        for i in 0..<count {
            let position = Double(i) * ratio
            let low = min(audio.samples.count - 1, Int(position))
            let high = min(audio.samples.count - 1, low + 1)
            let f = Float(position - Double(low))
            samples.append(audio.samples[low] * (1 - f) + audio.samples[high] * f)
        }
        return LocalAudio(samples: samples, sampleRate: 24_000)
    }
}
