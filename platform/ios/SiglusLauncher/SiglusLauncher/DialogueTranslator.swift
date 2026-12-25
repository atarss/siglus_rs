import Foundation
import SwiftUI
#if canImport(Translation)
import Translation
#endif
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Dialogue Snapshot Models (decoded from Rust FFI JSON)

struct DialogueContextEntry: Decodable, Equatable {
    let speaker: String
    let text: String
}

struct DialogueSnapshot: Decodable, Equatable {
    let visible: Bool
    let speaker: String
    let text: String
    let context: [DialogueContextEntry]

    static let hidden = DialogueSnapshot(visible: false, speaker: "", text: "", context: [])
}

// MARK: - Translation Mode & Backend State

enum DialogueTranslationMode: String, CaseIterable {
    case off
    case auto        // C (Apple Intelligence FoundationModels) -> automatic fallback to A (Apple Translation)
    case systemOnly  // A (Apple Translation offline)

    var next: DialogueTranslationMode {
        switch self {
        case .off: return .auto
        case .auto: return .systemOnly
        case .systemOnly: return .off
        }
    }

    var shortLabel: String {
        switch self {
        case .off: return "译 关"
        case .auto: return "译 自动"
        case .systemOnly: return "译 离线"
        }
    }
}

enum DialogueTranslationBackend: Equatable {
    case off
    case appleIntelligence
    case systemOffline
    case unavailable

    var badgeText: String {
        switch self {
        case .off: return ""
        case .appleIntelligence: return "AI"
        case .systemOffline: return "离线"
        case .unavailable: return "不可用"
        }
    }
}

struct DialogueSubtitleDisplayState: Equatable {
    let isEnabled: Bool
    let isDialogueVisible: Bool
    let speaker: String
    let originalText: String
    let translatedText: String
    let statusHint: String
    let isTranslating: Bool
    let activeBackend: DialogueTranslationBackend
    let mode: DialogueTranslationMode
}

// MARK: - A + C Offline Dialogue Translator

@MainActor
final class DialogueTranslator: ObservableObject {
    private static let modeDefaultsKey = "siglus.ios.dialogueTranslationMode"
    private static let maxCacheEntries = 256

    @Published private(set) var mode: DialogueTranslationMode
    @Published private(set) var displayState: DialogueSubtitleDisplayState

    // Trigger token observed by the SwiftUI `.translationTask` bridge (iOS 18+).
    @Published private(set) var systemTaskRequestID: UInt64 = 0
    @Published private(set) var systemTaskActive: Bool = false

    fileprivate struct PendingSystemRequest {
        let requestID: UInt64
        let cacheKey: String
        let text: String
        let speaker: String
    }

    fileprivate var pendingSystemRequest: PendingSystemRequest?

    private var latestSnapshot: DialogueSnapshot = .hidden
    private var nextRequestID: UInt64 = 0
    private var activeRequestID: UInt64 = 0
    private var debounceTask: Task<Void, Never>?
    private var llmTask: Task<Void, Never>?
    private var foundationModelsPermanentlyDisabled = false

    private var cache: [String: String] = [:]
    private var cacheOrder: [String] = []

    var onDisplayStateChange: ((DialogueSubtitleDisplayState) -> Void)?

    init() {
        let savedRaw = UserDefaults.standard.string(forKey: Self.modeDefaultsKey)
        let initialMode = savedRaw.flatMap(DialogueTranslationMode.init(rawValue:)) ?? .off
        self.mode = initialMode
        let backend = Self.resolvePreferredBackend(
            mode: initialMode,
            foundationModelsDisabled: false
        )
        self.displayState = DialogueSubtitleDisplayState(
            isEnabled: initialMode != .off,
            isDialogueVisible: false,
            speaker: "",
            originalText: "",
            translatedText: "",
            statusHint: Self.initialHint(for: initialMode, backend: backend),
            isTranslating: false,
            activeBackend: backend,
            mode: initialMode
        )
        if initialMode != .off && backend == .systemOffline {
            self.systemTaskActive = true
            self.systemTaskRequestID &+= 1
        }
    }

    static func isFoundationModelsAvailable() -> Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            return SystemLanguageModel.default.isAvailable
        }
        #endif
        return false
    }

    static func isSystemTranslationSupported() -> Bool {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            return true
        }
        #endif
        return false
    }

    private static func resolvePreferredBackend(
        mode: DialogueTranslationMode,
        foundationModelsDisabled: Bool
    ) -> DialogueTranslationBackend {
        switch mode {
        case .off:
            return .off
        case .auto:
            if !foundationModelsDisabled && isFoundationModelsAvailable() {
                return .appleIntelligence
            }
            if isSystemTranslationSupported() {
                return .systemOffline
            }
            return .unavailable
        case .systemOnly:
            if isSystemTranslationSupported() {
                return .systemOffline
            }
            return .unavailable
        }
    }

    private static func initialHint(
        for mode: DialogueTranslationMode,
        backend: DialogueTranslationBackend
    ) -> String {
        switch backend {
        case .off:
            return ""
        case .appleIntelligence:
            return "Apple Intelligence 离线翻译就绪"
        case .systemOffline:
            if mode == .auto {
                return "当前设备不支持 Apple Intelligence，已自动切换系统离线翻译"
            }
            return "系统离线翻译就绪"
        case .unavailable:
            return "需要 iPadOS 18+ 才支持本地离线翻译"
        }
    }

    var buttonTitle: String {
        switch mode {
        case .off:
            return "译 关"
        case .auto:
            switch displayState.activeBackend {
            case .appleIntelligence: return "译 AI"
            case .systemOffline: return "译 离线"
            case .unavailable: return "译 不可用"
            case .off: return "译 自动"
            }
        case .systemOnly:
            return displayState.activeBackend == .unavailable ? "译 不可用" : "译 离线"
        }
    }

    func cycleMode() {
        setMode(mode.next)
    }

    func setMode(_ newMode: DialogueTranslationMode) {
        guard newMode != mode else { return }
        mode = newMode
        UserDefaults.standard.set(newMode.rawValue, forKey: Self.modeDefaultsKey)
        cancelInFlight()

        let backend = Self.resolvePreferredBackend(
            mode: newMode,
            foundationModelsDisabled: foundationModelsPermanentlyDisabled
        )

        if newMode == .off {
            systemTaskActive = false
            pendingSystemRequest = nil
            publishState(DialogueSubtitleDisplayState(
                isEnabled: false,
                isDialogueVisible: false,
                speaker: "",
                originalText: "",
                translatedText: "",
                statusHint: "",
                isTranslating: false,
                activeBackend: .off,
                mode: .off
            ))
            return
        }

        let hasVisibleDialogue = latestSnapshot.visible && !latestSnapshot.text.isEmpty

        // Proactively activate the system Translation bridge when using or falling back to A,
        // so first-time offline language pack installation can prompt cleanly.
        if backend == .systemOffline {
            systemTaskActive = true
            if !hasVisibleDialogue {
                systemTaskRequestID &+= 1
            }
        } else {
            systemTaskActive = Self.isSystemTranslationSupported()
        }

        publishState(DialogueSubtitleDisplayState(
            isEnabled: true,
            isDialogueVisible: latestSnapshot.visible,
            speaker: latestSnapshot.speaker,
            originalText: latestSnapshot.text,
            translatedText: "",
            statusHint: Self.initialHint(for: newMode, backend: backend),
            isTranslating: false,
            activeBackend: backend,
            mode: newMode
        ))

        if hasVisibleDialogue {
            scheduleTranslation(for: latestSnapshot, immediate: true)
        }
    }

    func updateDialogue(_ snapshot: DialogueSnapshot) {
        if snapshot == latestSnapshot {
            return
        }
        latestSnapshot = snapshot

        guard mode != .off else { return }

        if !snapshot.visible || snapshot.text.isEmpty {
            cancelInFlight()
            publishState(DialogueSubtitleDisplayState(
                isEnabled: true,
                isDialogueVisible: false,
                speaker: "",
                originalText: "",
                translatedText: "",
                statusHint: "",
                isTranslating: false,
                activeBackend: displayState.activeBackend,
                mode: mode
            ))
            return
        }

        scheduleTranslation(for: snapshot, immediate: false)
    }

    func cancelAll() {
        cancelInFlight()
        systemTaskActive = false
        pendingSystemRequest = nil
    }

    private func cancelInFlight() {
        debounceTask?.cancel()
        debounceTask = nil
        llmTask?.cancel()
        llmTask = nil
        pendingSystemRequest = nil
        activeRequestID &+= 1
    }

    private func publishState(_ state: DialogueSubtitleDisplayState) {
        displayState = state
        onDisplayStateChange?(state)
    }

    private func cacheKey(backend: DialogueTranslationBackend, speaker: String, text: String) -> String {
        switch backend {
        case .appleIntelligence:
            return "ai|\(speaker)|\(text)"
        case .systemOffline:
            return "sys|\(text)"
        case .off, .unavailable:
            return "none|\(text)"
        }
    }

    private func lookupCache(_ key: String) -> String? {
        cache[key]
    }

    private func storeCache(_ key: String, value: String) {
        if cache[key] == nil {
            cacheOrder.append(key)
            if cacheOrder.count > Self.maxCacheEntries {
                let evicted = cacheOrder.removeFirst()
                cache.removeValue(forKey: evicted)
            }
        }
        cache[key] = value
    }

    private func scheduleTranslation(for snapshot: DialogueSnapshot, immediate: Bool) {
        debounceTask?.cancel()
        llmTask?.cancel()

        let preferredBackend = Self.resolvePreferredBackend(
            mode: mode,
            foundationModelsDisabled: foundationModelsPermanentlyDisabled
        )
        guard preferredBackend != .unavailable && preferredBackend != .off else {
            publishState(DialogueSubtitleDisplayState(
                isEnabled: true,
                isDialogueVisible: true,
                speaker: snapshot.speaker,
                originalText: snapshot.text,
                translatedText: "",
                statusHint: Self.initialHint(for: mode, backend: preferredBackend),
                isTranslating: false,
                activeBackend: preferredBackend,
                mode: mode
            ))
            return
        }

        // Fast-path cache hit: display immediately without debounce or spinner.
        let key = cacheKey(backend: preferredBackend, speaker: snapshot.speaker, text: snapshot.text)
        if let cached = lookupCache(key) {
            pendingSystemRequest = nil
            publishState(DialogueSubtitleDisplayState(
                isEnabled: true,
                isDialogueVisible: true,
                speaker: snapshot.speaker,
                originalText: snapshot.text,
                translatedText: cached,
                statusHint: "",
                isTranslating: false,
                activeBackend: preferredBackend,
                mode: mode
            ))
            return
        }

        nextRequestID &+= 1
        let reqID = nextRequestID
        activeRequestID = reqID

        // Keep previous text dimmed or show translating indicator cleanly.
        publishState(DialogueSubtitleDisplayState(
            isEnabled: true,
            isDialogueVisible: true,
            speaker: snapshot.speaker,
            originalText: snapshot.text,
            translatedText: "",
            statusHint: "",
            isTranslating: true,
            activeBackend: preferredBackend,
            mode: mode
        ))

        debounceTask = Task { [weak self] in
            if !immediate {
                try? await Task.sleep(nanoseconds: 120_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            guard self.activeRequestID == reqID, self.mode != .off else { return }
            self.dispatchTranslation(requestID: reqID, snapshot: snapshot, backend: preferredBackend)
        }
    }

    private func dispatchTranslation(
        requestID: UInt64,
        snapshot: DialogueSnapshot,
        backend: DialogueTranslationBackend
    ) {
        switch backend {
        case .appleIntelligence:
            runFoundationModelsTranslation(requestID: requestID, snapshot: snapshot)
        case .systemOffline:
            enqueueSystemTranslation(requestID: requestID, snapshot: snapshot)
        case .off, .unavailable:
            break
        }
    }

    // MARK: - Backend C: Apple Intelligence FoundationModels (iOS 26+)

    private func runFoundationModelsTranslation(requestID: UInt64, snapshot: DialogueSnapshot) {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            guard SystemLanguageModel.default.isAvailable else {
                fallbackToSystemTranslation(
                    requestID: requestID,
                    snapshot: snapshot,
                    permanentDisableAI: true
                )
                return
            }

            let prompt = Self.buildFoundationModelsPrompt(snapshot: snapshot)
            let key = cacheKey(
                backend: .appleIntelligence,
                speaker: snapshot.speaker,
                text: snapshot.text
            )

            llmTask = Task { [weak self] in
                do {
                    let instructions = """
                    你是专业的日本视觉小说（GalGame）翻译。请将【当前台词】准确、自然、流畅地翻译成简体中文。
                    要求：
                    1. 仅参考【前文】理解上下文、人称代词和角色语气，绝对不要翻译【前文】。
                    2. 忠实保留原文情感、口吻与标点（如「」译为“”）。
                    3. 只输出【当前台词】的简体中文译文，不要添加解释、注释、角色名前缀或原文。
                    """
                    let session = LanguageModelSession(
                        model: SystemLanguageModel.default,
                        instructions: Instructions(instructions)
                    )
                    let options = GenerationOptions(temperature: 0.2, maximumResponseTokens: 256)
                    let response = try await session.respond(to: prompt, options: options)
                    let cleaned = Self.cleanLLMOutput(response.content)
                    guard !Task.isCancelled, let self else { return }
                    guard self.activeRequestID == requestID else { return }
                    if cleaned.isEmpty {
                        self.fallbackToSystemTranslation(
                            requestID: requestID,
                            snapshot: snapshot,
                            permanentDisableAI: false
                        )
                        return
                    }
                    self.storeCache(key, value: cleaned)
                    self.publishState(DialogueSubtitleDisplayState(
                        isEnabled: true,
                        isDialogueVisible: true,
                        speaker: snapshot.speaker,
                        originalText: snapshot.text,
                        translatedText: cleaned,
                        statusHint: "",
                        isTranslating: false,
                        activeBackend: .appleIntelligence,
                        mode: self.mode
                    ))
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    guard self.activeRequestID == requestID else { return }
                    print("[SIGLUS_TRANSLATE] FoundationModels failed, falling back to Apple Translation: \(error)")
                    let permanentlyUnavailable = !SystemLanguageModel.default.isAvailable
                    self.fallbackToSystemTranslation(
                        requestID: requestID,
                        snapshot: snapshot,
                        permanentDisableAI: permanentlyUnavailable
                    )
                }
            }
            return
        }
        #endif

        fallbackToSystemTranslation(
            requestID: requestID,
            snapshot: snapshot,
            permanentDisableAI: true
        )
    }

    private func fallbackToSystemTranslation(
        requestID: UInt64,
        snapshot: DialogueSnapshot,
        permanentDisableAI: Bool
    ) {
        if permanentDisableAI {
            foundationModelsPermanentlyDisabled = true
        }
        guard Self.isSystemTranslationSupported() else {
            publishState(DialogueSubtitleDisplayState(
                isEnabled: true,
                isDialogueVisible: true,
                speaker: snapshot.speaker,
                originalText: snapshot.text,
                translatedText: "",
                statusHint: "当前设备不支持本地离线翻译",
                isTranslating: false,
                activeBackend: .unavailable,
                mode: mode
            ))
            return
        }
        enqueueSystemTranslation(requestID: requestID, snapshot: snapshot)
    }

    private static func buildFoundationModelsPrompt(snapshot: DialogueSnapshot) -> String {
        var lines: [String] = []
        if !snapshot.context.isEmpty {
            lines.append("【前文】")
            for entry in snapshot.context.suffix(5) {
                if entry.speaker.isEmpty {
                    lines.append(entry.text)
                } else {
                    lines.append("\(entry.speaker)：\(entry.text)")
                }
            }
            lines.append("")
        }
        lines.append("【当前台词】")
        if !snapshot.speaker.isEmpty {
            lines.append("（说话人：\(snapshot.speaker)）")
        }
        lines.append(snapshot.text)
        return lines.joined(separator: "\n")
    }

    private static func cleanLLMOutput(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["译文：", "译文:", "翻译：", "翻译:", "中文：", "中文:"] {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s
    }

    // MARK: - Backend A: Apple Translation Offline (iOS 18+)

    private func enqueueSystemTranslation(requestID: UInt64, snapshot: DialogueSnapshot) {
        let key = cacheKey(backend: .systemOffline, speaker: snapshot.speaker, text: snapshot.text)
        if let cached = lookupCache(key) {
            publishState(DialogueSubtitleDisplayState(
                isEnabled: true,
                isDialogueVisible: true,
                speaker: snapshot.speaker,
                originalText: snapshot.text,
                translatedText: cached,
                statusHint: "",
                isTranslating: false,
                activeBackend: .systemOffline,
                mode: mode
            ))
            return
        }

        pendingSystemRequest = PendingSystemRequest(
            requestID: requestID,
            cacheKey: key,
            text: snapshot.text,
            speaker: snapshot.speaker
        )
        systemTaskActive = true
        systemTaskRequestID &+= 1
    }

    fileprivate func completeSystemTranslation(requestID: UInt64, cacheKey: String, speaker: String, original: String, translated: String) {
        storeCache(cacheKey, value: translated)
        guard activeRequestID == requestID, mode != .off else { return }
        publishState(DialogueSubtitleDisplayState(
            isEnabled: true,
            isDialogueVisible: latestSnapshot.visible,
            speaker: speaker,
            originalText: original,
            translatedText: translated,
            statusHint: "",
            isTranslating: false,
            activeBackend: .systemOffline,
            mode: mode
        ))
    }

    fileprivate func failSystemTranslation(requestID: UInt64, message: String) {
        guard activeRequestID == requestID, mode != .off else { return }
        publishState(DialogueSubtitleDisplayState(
            isEnabled: true,
            isDialogueVisible: latestSnapshot.visible,
            speaker: latestSnapshot.speaker,
            originalText: latestSnapshot.text,
            translatedText: "",
            statusHint: message,
            isTranslating: false,
            activeBackend: .systemOffline,
            mode: mode
        ))
    }
}

// MARK: - SwiftUI Bridge for iOS 18+ TranslationSession

extension View {
    @ViewBuilder
    func attachDialogueTranslationBridge(_ translator: DialogueTranslator) -> some View {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            self.modifier(SystemTranslationTaskBridge(translator: translator))
        } else {
            self
        }
        #else
        self
        #endif
    }
}

#if canImport(Translation)
@available(iOS 18.0, *)
private struct SystemTranslationTaskBridge: ViewModifier {
    @ObservedObject var translator: DialogueTranslator
    @State private var configuration: TranslationSession.Configuration?

    func body(content: Content) -> some View {
        content
            .translationTask(configuration) { session in
                await runSession(session)
            }
            .onChange(of: translator.systemTaskRequestID) { _ in
                triggerIfNeeded()
            }
            .onChange(of: translator.systemTaskActive) { active in
                if !active {
                    configuration = nil
                } else {
                    triggerIfNeeded()
                }
            }
            .onAppear {
                if translator.systemTaskActive {
                    triggerIfNeeded()
                }
            }
    }

    private func triggerIfNeeded() {
        guard translator.systemTaskActive else {
            configuration = nil
            return
        }
        if configuration == nil {
            configuration = TranslationSession.Configuration(
                source: Locale.Language(identifier: "ja"),
                target: Locale.Language(identifier: "zh-Hans")
            )
        } else {
            configuration?.invalidate()
        }
    }

    private func runSession(_ session: TranslationSession) async {
        let req = await MainActor.run { () -> DialogueTranslator.PendingSystemRequest? in
            let current = translator.pendingSystemRequest
            translator.pendingSystemRequest = nil
            return current
        }

        if let req {
            do {
                let response = try await session.translate(req.text)
                if Task.isCancelled { return }
                await MainActor.run {
                    translator.completeSystemTranslation(
                        requestID: req.requestID,
                        cacheKey: req.cacheKey,
                        speaker: req.speaker,
                        original: req.text,
                        translated: response.targetText
                    )
                }
            } catch {
                if Task.isCancelled { return }
                print("[SIGLUS_TRANSLATE] Apple Translation failed: \(error)")
                await MainActor.run {
                    translator.failSystemTranslation(
                        requestID: req.requestID,
                        message: "请下载系统「日语→简体中文」离线语言包"
                    )
                }
            }
        } else {
            // Warm up / prompt download of offline Japanese -> Simplified Chinese pack once enabled.
            do {
                try await session.prepareTranslation()
            } catch {
                print("[SIGLUS_TRANSLATE] prepareTranslation: \(error)")
            }
        }
    }
}
#endif
