//
//  IRDongleLab — persistent remote for the PID 0x0132 MFi IR accessory.
//  ELKSMART / Ocrustar IR dongle over ExternalAccessory ("com.OCRUSTAR.protocol").
//
//  Implements the documented protocol for the 0x045C family, tag "306"
//  (PID 0x0132 = your device). Transmit uses the RAW WAVZip path (no Huffman;
//  Huffman is only for the 0x02AA "d571" device).
//
//  Commands (each sent as ONE atomic 4-byte bulk write):
//    Auth step 1:  FC FC FC FC   (device replies; reply first 4 bytes = FA FA FA FA carries version)
//    Auth step 2:  FA FA FA FA
//    Start learn:  FE FE FE FE
//    Stop learn:   FD FD FD FD
//    Transmit:     FF FF FF FF + header + WAVZip payload as one EA stream message.
//                  Do not reproduce Android raw-USB chunk checksums over iAP2.
//
//  Learn reply framing:  FE FE FE FE [len_hi] [len_lo] [data...]
//    decode: for each byte b: b<255 -> timing=(b*16)+carry, carry=0;  b==255 -> carry+=4080.
//
//  SETUP: Info key "Supported external accessory protocols"
//  (UISupportedExternalAccessoryProtocols) = [ com.OCRUSTAR.protocol ].
//

import SwiftUI
import ExternalAccessory
import Combine
import UIKit
import Security
import Speech
import AVFoundation
import PhotosUI

final class IRDongle: NSObject, ObservableObject, StreamDelegate {
    static let protocolString = "com.OCRUSTAR.protocol"

    @Published var status = "Idle"
    @Published var connected = false
    @Published var log: [String] = []
    @Published var learnedTimings: [Int] = []
    @Published var learnedRawPayload: [UInt8] = []   // WAVZip payload straight from the device
    @Published var learning = false
    @Published var chunkGapMs: Double = 2   // pacing between 62B chunks
    @Published var txBusy = false
    @Published var remotes: [IRRemote] = []
    @Published var selfTestStatus = "Protocol tests not run"
    @Published var learnFeedback = "Ready to learn"
    @Published var learnedCaptureLooksValid = false
    @Published var hapticsEnabled: Bool {
        didSet { UserDefaults.standard.set(hapticsEnabled, forKey: Self.hapticsEnabledKey) }
    }
    @Published var geminiAPIKey = ""
    @Published var automationStatus = "Add a Gemini API key to enable remote-button extraction."
    @Published var handsFreeEnabled = false
    @Published var voiceStatus = "Hands-free mode is off"
    @Published var lastVoiceCommand = ""
    @Published var learningPlan: RemoteLearningPlan?
    @Published var planStatus = "Choose a remote with a clear photo, then analyze it."
    @Published var analyzingRemote = false

    private var session: EASession?
    private var inputPollTimer: Timer?
    private var identified = false
    private var learnAcknowledged = false
    private var learnAckRetryCount = 0
    private var learnAttemptID = UUID()
    private var inputBuffer: [UInt8] = []
    private struct PendingWrite { let bytes: [UInt8]; let label: String; var offset = 0 }
    private var writeQueue: [PendingWrite] = []
    private let captureHaptic = UINotificationFeedbackGenerator()
    // Keep the speech/audio stack completely dormant unless the user explicitly
    // enables hands-free mode. Learning worked before voice control was added,
    // so ordinary IR capture must not initialize audio services at app startup.
    private lazy var speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private lazy var audioEngine = AVAudioEngine()
    private var speechRequest: SFSpeechAudioBufferRecognitionRequest?
    private var speechTask: SFSpeechRecognitionTask?
    private var voiceRemoteID: UUID?
    private var lastVoiceFireAt = Date.distantPast
    private var lastVoiceCommandID: UUID?
    private var speechRestartWorkItem: DispatchWorkItem?
    private static let savedCommandsKey = "savedIRCommands.v1"
    private static let remotesKey = "irRemotes.v2"
    private static let hapticsEnabledKey = "learningHapticsEnabled.v1"
    private static let learningPlanKey = "remoteLearningPlan.v1"
    private var planCaptureActive = false

    override init() {
        hapticsEnabled = UserDefaults.standard.object(forKey: Self.hapticsEnabledKey) as? Bool ?? true
        super.init()
        appendDiagnosticFile("\n=== APP SESSION \(Self.fileTimestamp.string(from: Date())) ===")
        APIKeyStore.removeLegacyOpenAIKey()
        geminiAPIKey = APIKeyStore.load()
        loadRemotes()
        loadLearningPlan()
        let failures = IRProto.regressionFailures()
        selfTestStatus = failures.isEmpty ? "Protocol tests passed" : "Protocol tests failed: " + failures.joined(separator: ", ")
        EAAccessoryManager.shared().registerForLocalNotifications()
        NotificationCenter.default.addObserver(self, selector: #selector(onConnect),
            name: .EAAccessoryDidConnect, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(onDisconnect),
            name: .EAAccessoryDidDisconnect, object: nil)
        connect()
    }

    func connect() {
        closeSessionStreams()
        let accs = EAAccessoryManager.shared().connectedAccessories
        guard let acc = accs.first(where: { $0.protocolStrings.contains(IRDongle.protocolString) }),
              let s = EASession(accessory: acc, forProtocol: IRDongle.protocolString) else {
            status = "No dongle on \(IRDongle.protocolString)"; connected = false; return
        }
        session = s
        s.inputStream?.delegate = self
        s.outputStream?.delegate = self
        // Common modes keep accessory events flowing while SwiftUI controls are
        // tracking touches or a scroll view is decelerating.
        s.inputStream?.schedule(in: .main, forMode: .common)
        s.outputStream?.schedule(in: .main, forMode: .common)
        s.inputStream?.open(); s.outputStream?.open()
        connected = true
        status = "Connected: \(acc.name)"
        addLog("session open (fw \(acc.firmwareRevision))")
        // Deliberately send no automatic protocol bytes. Each probe starts from a
        // known session state instead of inheriting an FC retry storm.
        identified = false
        writeQueue.removeAll(); txBusy = false
        inputPollTimer?.invalidate()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            // ExternalAccessory reliably signals immediate command ACKs on this
            // device, but delayed learned IR data may not generate another stream
            // delegate event. Poll only the input stream; send no auth commands.
            self?.readIn()
        }
        inputPollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        addLog("READY: no automatic FC/FA sent")
    }

    @objc private func onConnect() { if !connected { connect() } }
    @objc private func onDisconnect() {
        handleConnectionLoss("Accessory disconnected")
        addLog("DISCONNECT")
    }

    private func closeSessionStreams() {
        inputPollTimer?.invalidate(); inputPollTimer = nil
        session?.inputStream?.delegate = nil
        session?.outputStream?.delegate = nil
        session?.inputStream?.remove(from: .main, forMode: .common)
        session?.outputStream?.remove(from: .main, forMode: .common)
        session?.inputStream?.close()
        session?.outputStream?.close()
        session = nil
    }

    private func handleConnectionLoss(_ reason: String) {
        guard connected || session != nil else { return }
        connected = false
        status = "Disconnected — reconnect dongle"
        learning = false
        learnAttemptID = UUID()
        learnAcknowledged = false
        if planCaptureActive {
            planCaptureActive = false
            planStatus = "Connection lost before capture. Reconnect, then retry this button."
        }
        learnFeedback = "Connection lost. Reconnect the dongle before learning."
        writeQueue.removeAll(); txBusy = false
        if handsFreeEnabled { stopHandsFree(status: "Hands-free stopped because the dongle disconnected") }
        addLog("CONNECTION LOST: \(reason)")
        closeSessionStreams()
    }

    func setHandsFree(_ enabled: Bool, remoteID: UUID?) {
        if enabled {
            guard connected else { voiceStatus = "Connect the IR dongle first"; return }
            guard let remoteID,
                  remotes.first(where: { $0.id == remoteID })?.buttons.isEmpty == false else {
                voiceStatus = "Select a remote with saved buttons first"
                return
            }
            voiceRemoteID = remoteID
            requestSpeechPermissionsAndStart()
        } else {
            stopHandsFree(status: "Hands-free mode is off")
        }
    }

    func stopHandsFree(status: String = "Hands-free mode is off") {
        handsFreeEnabled = false
        speechRestartWorkItem?.cancel(); speechRestartWorkItem = nil
        speechTask?.cancel(); speechTask = nil
        speechRequest?.endAudio(); speechRequest = nil
        if audioEngine.isRunning { audioEngine.stop() }
        audioEngine.inputNode.removeTap(onBus: 0)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        voiceStatus = status
    }

    private func requestSpeechPermissionsAndStart() {
        voiceStatus = "Requesting microphone and speech access…"
        SFSpeechRecognizer.requestAuthorization { [weak self] speechAuthorization in
            AVAudioApplication.requestRecordPermission { microphoneAllowed in
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard speechAuthorization == .authorized, microphoneAllowed else {
                        self.stopHandsFree(status: "Microphone and Speech Recognition access are required")
                        return
                    }
                    self.handsFreeEnabled = true
                    self.startSpeechRecognition()
                }
            }
        }
    }

    private func startSpeechRecognition() {
        guard handsFreeEnabled else { return }
        guard speechRecognizer?.isAvailable == true else {
            stopHandsFree(status: "Speech Recognition is currently unavailable")
            return
        }
        speechTask?.cancel(); speechTask = nil
        speechRequest = nil
        if audioEngine.isRunning { audioEngine.stop() }
        audioEngine.inputNode.removeTap(onBus: 0)

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            if speechRecognizer?.supportsOnDeviceRecognition == true { request.requiresOnDeviceRecognition = true }
            speechRequest = request

            let input = audioEngine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak request] buffer, _ in request?.append(buffer) }
            audioEngine.prepare()
            try audioEngine.start()
            voiceStatus = "Listening for \(voiceCommandCount) button commands…"
            addLog("VOICE listening for remote \(voiceRemoteID?.uuidString ?? "none")")

            speechTask = speechRecognizer?.recognitionTask(with: request) { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self, self.handsFreeEnabled else { return }
                    if let transcript = result?.bestTranscription.formattedString { self.handleVoiceTranscript(transcript) }
                    if error != nil || result?.isFinal == true { self.scheduleSpeechRestart() }
                }
            }
        } catch {
            stopHandsFree(status: "Could not start listening: \(error.localizedDescription)")
        }
    }

    private var voiceCommandCount: Int {
        guard let voiceRemoteID else { return 0 }
        return remotes.first(where: { $0.id == voiceRemoteID })?.buttons.count ?? 0
    }

    private func scheduleSpeechRestart() {
        guard handsFreeEnabled, speechRestartWorkItem == nil else { return }
        speechTask = nil
        speechRequest?.endAudio(); speechRequest = nil
        if audioEngine.isRunning { audioEngine.stop() }
        audioEngine.inputNode.removeTap(onBus: 0)
        let item = DispatchWorkItem { [weak self] in
            self?.speechRestartWorkItem = nil
            self?.startSpeechRecognition()
        }
        speechRestartWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
    }

    private func handleVoiceTranscript(_ transcript: String) {
        guard Date().timeIntervalSince(lastVoiceFireAt) >= 1.5, !txBusy,
              let voiceRemoteID,
              let remote = remotes.first(where: { $0.id == voiceRemoteID }) else { return }
        let spoken = Self.normalizedVoicePhrase(transcript)
        guard !spoken.isEmpty, spoken.split(separator: " ").count <= 4 else { return }
        let matches = remote.buttons.filter { command in
            Self.voicePhrases(for: command.name).contains { Self.voicePhrase($0, matches: spoken) }
        }
        guard matches.count == 1, let command = matches.first else { return }
        guard command.id != lastVoiceCommandID || Date().timeIntervalSince(lastVoiceFireAt) >= 3 else { return }

        lastVoiceFireAt = Date(); lastVoiceCommandID = command.id
        lastVoiceCommand = "Heard “\(transcript)” → \(command.name)"
        voiceStatus = "Sent \(command.name)"
        addLog("VOICE matched \(transcript.debugDescription) -> \(command.name)")
        transmit(command)
        // Start a fresh transcript after every accepted utterance. Otherwise the
        // recognizer can accumulate "play stop" and prevent the second command
        // from matching even though the user paused between them.
        scheduleSpeechRestart()
    }

    private static func normalizedVoicePhrase(_ value: String) -> String {
        let folded = value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        let words = folded.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        let ignored = Set(["please", "remote", "button", "the"])
        return words.filter { !ignored.contains($0) }.joined(separator: " ")
    }

    private static func voicePhrases(for buttonName: String) -> Set<String> {
        let name = normalizedVoicePhrase(buttonName)
        var phrases: Set<String> = [name]
        let words = name.split(separator: " ").map(String.init)
        if words.count <= 3 { phrases.formUnion(words.filter { $0.count >= 3 }) }
        if name.contains("play") { phrases.formUnion(["play", "resume"]) }
        if name.contains("pause") { phrases.insert("pause") }
        if name.contains("stop") { phrases.insert("stop") }
        if name.contains("fast") || name.contains("speed up") { phrases.formUnion(["faster", "speed up"]) }
        if name.contains("slow") || name.contains("speed down") { phrases.formUnion(["slower", "slow down"]) }
        if name.contains("volume up") { phrases.formUnion(["volume up", "louder"]) }
        if name.contains("volume down") { phrases.formUnion(["volume down", "quieter"]) }
        var normalized: Set<String> = []
        for phrase in phrases {
            let value = normalizedVoicePhrase(phrase)
            if !value.isEmpty { normalized.insert(value) }
        }
        return normalized
    }

    private static func voicePhrase(_ expected: String, matches spoken: String) -> Bool {
        if expected == spoken { return true }
        guard expected.count >= 4, spoken.count >= 4, abs(expected.count - spoken.count) <= 1 else { return false }
        return editDistance(expected, spoken, limit: 1) <= 1
    }

    private static func editDistance(_ lhs: String, _ rhs: String, limit: Int) -> Int {
        let a = Array(lhs), b = Array(rhs)
        var previous = Array(0...b.count)
        for (i, ca) in a.enumerated() {
            var current = [i + 1]
            var rowMinimum = i + 1
            for (j, cb) in b.enumerated() {
                let value = min(current[j] + 1, previous[j + 1] + 1, previous[j] + (ca == cb ? 0 : 1))
                current.append(value); rowMinimum = min(rowMinimum, value)
            }
            if rowMinimum > limit { return rowMinimum }
            previous = current
        }
        return previous[b.count]
    }

    func writeRaw(_ bytes: [UInt8], _ label: String) {
        guard session?.outputStream != nil else { addLog("no stream"); return }
        writeQueue.append(PendingWrite(bytes: bytes, label: label))
        txBusy = true
        addLog("QUEUED \(label) \(bytes.count)B " + hex(bytes))
        pumpWrites()
    }

    private func pumpWrites() {
        guard let out = session?.outputStream, out.hasSpaceAvailable else { return }
        while !writeQueue.isEmpty && out.hasSpaceAvailable {
            var item = writeQueue[0]
            let remaining = item.bytes.count - item.offset
            let n = item.bytes.withUnsafeBufferPointer {
                out.write($0.baseAddress!.advanced(by: item.offset), maxLength: remaining)
            }
            if n < 0 { addLog("WRITE ERROR \(item.label): \(out.streamError?.localizedDescription ?? "unknown")"); writeQueue.removeAll(); txBusy = false; return }
            if n == 0 { addLog("WRITE STALLED \(item.label) at \(item.offset)/\(item.bytes.count)"); return }
            item.offset += n
            if item.offset == item.bytes.count {
                addLog("SENT \(item.label) \(item.bytes.count)/\(item.bytes.count)B")
                writeQueue.removeFirst()
            } else {
                writeQueue[0] = item
                addLog("PARTIAL \(item.label) \(item.offset)/\(item.bytes.count)B")
                return
            }
        }
        txBusy = !writeQueue.isEmpty
    }

    func auth()       { writeRaw(IRProto.auth1, "AUTH1 FC") }
    func authAck()    { writeRaw(IRProto.auth2, "AUTH2 FA") }
    func startLearn() {
        guard connected else {
            learnFeedback = "Connect the IR dongle first"
            addLog("LEARN IGNORED: dongle is not connected")
            return
        }
        guard !learning else {
            addLog("LEARN IGNORED: a learning attempt is already active")
            return
        }
        if handsFreeEnabled {
            stopHandsFree(status: "Hands-free stopped while learning")
        }
        learnedTimings = []; inputBuffer.removeAll(keepingCapacity: true)
        learnedCaptureLooksValid = false
        learnFeedback = "Waiting for a remote button…"
        learning = true
        learnAcknowledged = false
        learnAckRetryCount = 0
        learnAttemptID = UUID()
        if hapticsEnabled { captureHaptic.prepare() }
        // This is the sequence that produced the original verified captures:
        // FE directly, then FF acknowledgement, then the delayed FE learn frame.
        // FA is an identity query, not a required learn initializer; sending it
        // immediately before FE can leave this firmware in the wrong state.
        writeRaw(IRProto.startLearn, "START LEARNING FE")
        checkLearnAcknowledgement(for: learnAttemptID)
    }
    func stopLearn() {
        learning = false
        learnAttemptID = UUID() // invalidate outstanding acknowledgement checks
        if learnedTimings.isEmpty { learnFeedback = "Learning stopped — nothing captured" }
        writeRaw(IRProto.stopLearn, "STOP-LEARN FD")
    }

    private func checkLearnAcknowledgement(for attemptID: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in
            guard let self, self.learning, self.learnAttemptID == attemptID,
                  !self.learnAcknowledged else { return }
            if self.learnAckRetryCount < 2 {
                self.learnAckRetryCount += 1
                self.learnFeedback = "Receiver did not acknowledge — retrying \(self.learnAckRetryCount)/2…"
                self.writeRaw(IRProto.startLearn, "RETRY LEARNING FE \(self.learnAckRetryCount)/2")
                self.checkLearnAcknowledgement(for: attemptID)
            } else {
                self.learning = false
                self.learnFeedback = "Dongle receiver did not acknowledge. Unplug it, reconnect, then try again."
                self.addLog("LEARN FAILED: no FF acknowledgement after 3 FE commands")
            }
        }
    }

    @discardableResult
    func createRemote(name: String) -> UUID? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let remote = IRRemote(name: trimmed)
        remotes.append(remote)
        persistRemotes()
        return remote.id
    }

    func deleteRemote(id: UUID) {
        guard let remote = remotes.first(where: { $0.id == id }) else { return }
        if voiceRemoteID == id { stopHandsFree(status: "Hands-free stopped because the remote was deleted") }
        if learningPlan?.remoteID == id {
            if learning && planCaptureActive { stopLearn() }
            planCaptureActive = false
            learningPlan = nil
            UserDefaults.standard.removeObject(forKey: Self.learningPlanKey)
            planStatus = "Choose a remote with a clear photo, then analyze it."
        }
        if let filename = remote.photoFilename { try? FileManager.default.removeItem(at: photoDirectory.appendingPathComponent(filename)) }
        remotes.removeAll { $0.id == id }
        persistRemotes()
    }

    func updateDeviceDescription(remoteID: UUID, value: String) {
        guard let index = remotes.firstIndex(where: { $0.id == remoteID }) else { return }
        remotes[index].deviceDescription = value
        persistRemotes()
    }

    func updateRemoteName(remoteID: UUID, value: String) {
        guard let index = remotes.firstIndex(where: { $0.id == remoteID }) else { return }
        remotes[index].name = value
        if learningPlan?.remoteID == remoteID {
            learningPlan?.remoteName = value
            persistLearningPlan()
        }
        persistRemotes()
    }

    func saveAPIKey(_ value: String) {
        geminiAPIKey = value.trimmingCharacters(in: .whitespacesAndNewlines)
        APIKeyStore.save(geminiAPIKey)
        automationStatus = geminiAPIKey.isEmpty ? "Gemini API key removed." : "Gemini API key saved securely in Keychain."
    }

    func saveLearned(name: String, remoteID: UUID) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !learnedTimings.isEmpty,
              let index = remotes.firstIndex(where: { $0.id == remoteID }) else { return false }
        remotes[index].buttons.append(SavedIRCommand(name: trimmed, timings: learnedTimings))
        persistRemotes()
        addLog("SAVED \(trimmed) (\(learnedTimings.count) timings)")
        return true
    }

    func deleteCommand(_ command: SavedIRCommand, remoteID: UUID) {
        guard let index = remotes.firstIndex(where: { $0.id == remoteID }) else { return }
        remotes[index].buttons.removeAll { $0.id == command.id }
        persistRemotes()
        addLog("DELETED \(command.name)")
    }

    func analyzeRemotePhoto(remoteID: UUID) {
        guard !analyzingRemote, let remote = remotes.first(where: { $0.id == remoteID }),
              let imageData = photoData(remoteID: remoteID), let image = UIImage(data: imageData) else {
            planStatus = "Add a remote photo first."; return
        }
        guard !geminiAPIKey.isEmpty else { planStatus = "Save a Gemini API key in the Remote tab first."; return }
        analyzingRemote = true
        planStatus = "Gemini is inspecting the remote and locating each button…"
        let canonicalImage = Self.canonicalRemoteImage(image)
        if let filename = remote.photoFilename, let normalizedData = canonicalImage.jpegData(compressionQuality: 0.80) {
            try? normalizedData.write(to: photoDirectory.appendingPathComponent(filename), options: .atomic)
        }
        let key = geminiAPIKey
        let hint = remote.deviceDescription.isEmpty ? remote.name : remote.deviceDescription
        Task { [weak self] in
            do {
                let result = try await GeminiClient.extractButtons(image: canonicalImage, apiKey: key, deviceHint: hint)
                await MainActor.run {
                    guard let self else { return }
                    let buttons = result.buttons.map {
                        LearningPlanButton(name: $0.name, sourceIndex: $0.n,
                                           iconDescription: $0.iconDescription, iconText: $0.iconText,
                                           box2D: $0.box2D)
                    }
                    self.learningPlan = RemoteLearningPlan(
                        remoteID: remoteID, remoteName: remote.name, buttons: buttons,
                        modelVersion: result.modelVersion, totalTokenCount: result.totalTokenCount
                    )
                    self.analyzingRemote = false
                    self.planStatus = "Found \(buttons.count) buttons. Review names and crops before learning."
                    self.addLog("GEMINI model=\(result.modelVersion) tokens=\(result.totalTokenCount.map(String.init) ?? "unknown") buttons=\(buttons.count)")
                    self.persistLearningPlan()
                }
            } catch {
                await MainActor.run {
                    self?.analyzingRemote = false
                    self?.planStatus = "Analysis failed: \(error.localizedDescription)"
                    self?.addLog("GEMINI ERROR: \(error.localizedDescription)")
                }
            }
        }
    }

    func updatePlanButtonName(id: UUID, name: String) {
        guard var plan = learningPlan,
              let index = plan.buttons.firstIndex(where: { $0.id == id }) else { return }
        plan.buttons[index].name = name
        if let commandID = plan.buttons[index].savedCommandID,
           let remoteIndex = remotes.firstIndex(where: { $0.id == plan.remoteID }),
           let commandIndex = remotes[remoteIndex].buttons.firstIndex(where: { $0.id == commandID }) {
            remotes[remoteIndex].buttons[commandIndex].name = name
            persistRemotes()
        }
        learningPlan = plan
        persistLearningPlan()
    }

    func deletePlanButton(id: UUID) {
        learningPlan?.buttons.removeAll { $0.id == id }
        if let count = learningPlan?.buttons.count { learningPlan?.currentIndex = min(learningPlan?.currentIndex ?? 0, max(0, count - 1)) }
        persistLearningPlan()
    }

    func addPlanButton() {
        learningPlan?.buttons.append(LearningPlanButton(name: "New Button")); persistLearningPlan()
    }


    func movePlanButton(id: UUID, offset: Int) {
        guard let index = learningPlan?.buttons.firstIndex(where: { $0.id == id }) else { return }
        let destination = index + offset
        guard let count = learningPlan?.buttons.count, destination >= 0, destination < count else { return }
        learningPlan?.buttons.swapAt(index, destination); persistLearningPlan()
    }

    func beginCurrentPlanCapture() {
        guard connected, !learning, var plan = learningPlan, plan.currentIndex < plan.buttons.count else { return }
        if plan.buttons[plan.currentIndex].state == .complete || plan.buttons[plan.currentIndex].state == .skipped { advancePlan(); return }
        let existingCaptures = plan.buttons[plan.currentIndex].captures
        if existingCaptures.count >= 2, let pair = Self.consistentPair(in: existingCaptures) {
            let chosen = existingCaptures[pair.0].count >= existingCaptures[pair.1].count ? existingCaptures[pair.0] : existingCaptures[pair.1]
            let name = plan.buttons[plan.currentIndex].name.trimmingCharacters(in: .whitespacesAndNewlines)
            if let remoteIndex = remotes.firstIndex(where: { $0.id == plan.remoteID }), !name.isEmpty {
                let command = SavedIRCommand(name: name, timings: chosen)
                remotes[remoteIndex].buttons.append(command)
                plan.buttons[plan.currentIndex].savedCommandID = command.id
                persistRemotes()
            }
            plan.buttons[plan.currentIndex].state = .complete
            learningPlan = plan
            planStatus = "Existing captures match under the updated tolerance; saved \(name)."
            addLog("PLAN EXISTING PAIR ACCEPTED index=\(plan.currentIndex) counts=\(existingCaptures[pair.0].count)/\(existingCaptures[pair.1].count)")
            persistLearningPlan()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in self?.advancePlan(autoCapture: true) }
            return
        }
        plan.buttons[plan.currentIndex].state = plan.buttons[plan.currentIndex].captures.count >= 2 ? .needsThird : .capturing
        learningPlan = plan; planCaptureActive = true
        planStatus = "Press \(plan.buttons[plan.currentIndex].name) once on the physical remote."
        addLog("PLAN CAPTURE START index=\(plan.currentIndex) name=\(plan.buttons[plan.currentIndex].name) prior=\(plan.buttons[plan.currentIndex].captures.count)")
        persistLearningPlan(); startLearn()
    }

    func restartGuidedLearningProgress() {
        guard var plan = learningPlan else { return }
        if learning { stopLearn() }
        planCaptureActive = false
        plan.currentIndex = 0
        for index in plan.buttons.indices {
            removePlanSavedCommand(plan.buttons[index].savedCommandID, remoteID: plan.remoteID)
            plan.buttons[index].savedCommandID = nil
            plan.buttons[index].state = .pending
            plan.buttons[index].captures = []
        }
        learningPlan = plan
        planStatus = "Existing Gemini button plan reused. Ready for \(plan.buttons.first?.name ?? "the first button")."
        addLog("PLAN PROGRESS RESET locally; Gemini not called; buttons=\(plan.buttons.count)")
        persistLearningPlan()
        schedulePlanCapture(index: 0)
    }

    func restartCurrentPlanButton() {
        guard var plan = learningPlan, plan.currentIndex < plan.buttons.count else { return }
        if learning { stopLearn() }
        planCaptureActive = false
        let index = plan.currentIndex
        removePlanSavedCommand(plan.buttons[index].savedCommandID, remoteID: plan.remoteID)
        plan.buttons[index].savedCommandID = nil
        plan.buttons[index].captures = []
        plan.buttons[index].state = .pending
        learningPlan = plan
        planStatus = "Restarting \(plan.buttons[index].name) from its first capture…"
        addLog("PLAN BUTTON RESET index=\(index) name=\(plan.buttons[index].name)")
        persistLearningPlan()
        schedulePlanCapture(index: index)
    }

    private func removePlanSavedCommand(_ commandID: UUID?, remoteID: UUID) {
        guard let commandID, let remoteIndex = remotes.firstIndex(where: { $0.id == remoteID }) else { return }
        remotes[remoteIndex].buttons.removeAll { $0.id == commandID }
        persistRemotes()
    }

    private func schedulePlanCapture(index: Int, delay: Double = 0.75) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.connected, !self.learning,
                  self.learningPlan?.currentIndex == index else { return }
            self.beginCurrentPlanCapture()
        }
    }

    func skipCurrentPlanButton() {
        guard var plan = learningPlan, plan.currentIndex < plan.buttons.count else { return }
        if learning { stopLearn() }; planCaptureActive = false
        plan.buttons[plan.currentIndex].state = .skipped; learningPlan = plan; persistLearningPlan(); advancePlan(autoCapture: true)
    }

    func resetLearningPlan() {
        if learning && planCaptureActive { stopLearn() }
        planCaptureActive = false; learningPlan = nil
        UserDefaults.standard.removeObject(forKey: Self.learningPlanKey)
        planStatus = "Choose a remote with a clear photo, then analyze it."
    }

    private func recordPlanCapture(_ timings: [Int]) {
        guard planCaptureActive, var plan = learningPlan, plan.currentIndex < plan.buttons.count else { return }
        planCaptureActive = false
        plan.buttons[plan.currentIndex].captures.append(timings)
        let captures = plan.buttons[plan.currentIndex].captures
        addLog("PLAN CAPTURE RECEIVED index=\(plan.currentIndex) timings=\(timings.count) total=\(captures.count)")
        if captures.count >= 2, let pair = Self.consistentPair(in: captures) {
            let chosen = captures[pair.0].count >= captures[pair.1].count ? captures[pair.0] : captures[pair.1]
            let name = plan.buttons[plan.currentIndex].name.trimmingCharacters(in: .whitespacesAndNewlines)
            if let remoteIndex = remotes.firstIndex(where: { $0.id == plan.remoteID }), !name.isEmpty {
                let command = SavedIRCommand(name: name, timings: chosen)
                remotes[remoteIndex].buttons.append(command)
                plan.buttons[plan.currentIndex].savedCommandID = command.id
                persistRemotes()
            }
            plan.buttons[plan.currentIndex].state = .complete
            learningPlan = plan; persistLearningPlan()
            planStatus = "Consistent captures saved for \(name)."
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in self?.advancePlan(autoCapture: true) }
        } else if captures.count == 2 {
            addLog("PLAN PAIR MISMATCH counts=\(captures[0].count)/\(captures[1].count); requesting third")
            plan.buttons[plan.currentIndex].state = .needsThird; learningPlan = plan
            planStatus = "The first two captures differed. Capture \(plan.buttons[plan.currentIndex].name) once more."
            persistLearningPlan()
            schedulePlanCapture(index: plan.currentIndex)
        } else if captures.count >= 3 {
            plan.buttons[plan.currentIndex].captures = []
            plan.buttons[plan.currentIndex].state = .pending; learningPlan = plan
            planStatus = "No two captures agreed. Reposition the remote and try \(plan.buttons[plan.currentIndex].name) again."
            persistLearningPlan()
            schedulePlanCapture(index: plan.currentIndex, delay: 1.0)
        } else {
            learningPlan = plan
            planStatus = "First capture saved. Re-arming automatically for the second press…"
            persistLearningPlan()
            schedulePlanCapture(index: plan.currentIndex)
        }
    }

    private func advancePlan(autoCapture: Bool = false) {
        guard var plan = learningPlan else { return }
        var next = plan.currentIndex + 1
        while next < plan.buttons.count && [.complete, .skipped].contains(plan.buttons[next].state) { next += 1 }
        if next < plan.buttons.count {
            plan.currentIndex = next; learningPlan = plan
            planStatus = "Ready for \(plan.buttons[next].name)."
        } else {
            learningPlan = plan; planStatus = "Learning plan complete."
        }
        persistLearningPlan()
        if autoCapture, next < plan.buttons.count { schedulePlanCapture(index: next, delay: 0.9) }
    }

    private static func consistentPair(in captures: [[Int]]) -> (Int, Int)? {
        for i in captures.indices { for j in captures.indices where j > i { if capturesMatch(captures[i], captures[j]) { return (i, j) } } }
        return nil
    }

    private static func capturesMatch(_ a: [Int], _ b: [Int]) -> Bool {
        let shorterCount = min(a.count, b.count)
        // Clean captures of the same button can contain a few extra timings at
        // the tail (repeat/trailing-gap behavior). Compare the shared waveform
        // while still bounding the allowed length difference tightly.
        let allowedCountDifference = max(8, Int(Double(shorterCount) * 0.10))
        guard abs(a.count - b.count) <= allowedCountDifference, shorterCount >= 10 else { return false }
        let count = max(1, min(a.count, b.count) - 1) // trailing gaps vary most
        var close = 0; var strongMismatches = 0; var relativeErrors: [Double] = []
        for i in 0..<count {
            let scale = Double(max(160, max(a[i], b[i])))
            let error = Double(abs(a[i] - b[i])) / scale
            relativeErrors.append(error)
            if error <= 0.30 { close += 1 }
            // A short-vs-long space in pulse-distance protocols (including NEC)
            // is a command-bit change, not normal capture jitter. Even a handful
            // of these must reject the pair; the broad close-ratio alone can hide
            // a different button because most timings in a frame are identical.
            if error > 0.45 { strongMismatches += 1 }
        }
        relativeErrors.sort()
        return strongMismatches == 0
            && Double(close) / Double(count) >= 0.82
            && relativeErrors[relativeErrors.count / 2] <= 0.18
    }

    func transmit(_ command: SavedIRCommand) {
        transmitWhole(timings: command.timings, freq: command.frequency, label: command.name)
    }

    func transmitLearned(freq: Int = IRProto.defaultFreq) {
        guard !learnedTimings.isEmpty else { addLog("nothing learned"); return }
        var t = learnedTimings
        if t.count % 2 != 0 { t.append(45000) }
        let chunks = IRProto.buildTransmitChunks(timings: t, freq: freq)
        addLog("transmit: \(t.count) timings -> \(chunks.count) chunks")
        sendChunks(chunks, 0)
    }

    func transmitWhole(freq: Int = IRProto.defaultFreq, prefixFA: Bool = false) {
        guard !learnedTimings.isEmpty else { addLog("nothing learned"); return }
        transmitWhole(timings: learnedTimings, freq: freq, label: "latest learned", prefixFA: prefixFA)
    }

    private func transmitWhole(timings: [Int], freq: Int, label: String, prefixFA: Bool = false) {
        var t = timings
        if t.count % 2 != 0 { t.append(45000) }
        let payload = IRProto.wavzip(t)
        let frame = IRProto.buildTransmitFrame(payload: payload, freq: freq)
        addLog("TRANSMIT \(label) timings=\(t.count) payload=\(payload.count) frame=\(frame.count)")
        if prefixFA { writeRaw(IRProto.auth2, "probe FA") }
        writeRaw(frame, "EA frame: \(label)")
    }

    func transmitChunksNoChecksum(freq: Int = IRProto.defaultFreq) {
        guard !learnedTimings.isEmpty else { addLog("nothing learned"); return }
        var t = learnedTimings
        if t.count % 2 != 0 { t.append(45000) }
        let frame = IRProto.buildTransmitFrame(payload: IRProto.wavzip(t), freq: freq)
        let chunks = IRProto.fragment(frame, checksums: false)
        addLog("PROBE CHUNKS/NO-CHECKSUM frame=\(frame.count) chunks=\(chunks.count)")
        sendChunks(chunks, 0)
    }



    private func sendChunks(_ chunks: [[UInt8]], _ i: Int) {
        guard i < chunks.count else { addLog("transmit done"); return }
        writeRaw(chunks[i], "chunk \(i+1)/\(chunks.count)")
        DispatchQueue.main.asyncAfter(deadline: .now() + (chunkGapMs / 1000.0)) { [weak self] in
            self?.sendChunks(chunks, i + 1)
        }
    }

    func stream(_ s: Stream, handle e: Stream.Event) {
        let direction = s === session?.inputStream ? "INPUT" : "OUTPUT"
        // Stream.Event is an OptionSet. iOS may combine flags in one callback;
        // equality checks silently discarded combined hasBytesAvailable events.
        if e.contains(.openCompleted) { addLog("\(direction) STREAM OPEN") }
        if e.contains(.hasBytesAvailable) {
            addLog("INPUT EVENT bytes available")
            readIn()
        }
        if e.contains(.hasSpaceAvailable) { pumpWrites() }
        if e.contains(.errorOccurred) {
            let message = s.streamError?.localizedDescription ?? "unknown"
            addLog("\(direction) STREAM ERROR: \(message)")
            handleConnectionLoss("\(direction) stream error: \(message)")
        }
        if e.contains(.endEncountered) {
            addLog("\(direction) STREAM END")
            handleConnectionLoss("\(direction) stream ended")
        }
    }

    private func readIn() {
        guard let input = session?.inputStream else { return }
        var buf = [UInt8](repeating: 0, count: 2048)
        while input.hasBytesAvailable {
            let n = input.read(&buf, maxLength: buf.count)
            if n <= 0 { break }
            let chunk = Array(buf[0..<n])
            addLog("<- (\(n)) " + hex(chunk))
            handleIncoming(chunk)
        }
    }

    private func handleIncoming(_ data: [UInt8]) {
        // identity replies (mirror the Android reader):
        // FA FA FA FA [ver..]  or  FC FC FC FC [02 AA | 70 01]
        if data.count >= 4 {
            let h = Array(data[0..<4])
            if learning && h == IRProto.txMarker && !learnAcknowledged {
                learnAcknowledged = true
                learnFeedback = "Receiver armed — press a remote button once"
                addLog("LEARNING ACKNOWLEDGED")
            }
            if h == IRProto.auth2 {                       // FA FA FA FA
                if !identified { identified = true; addLog("IDENTIFIED via FA reply") }
                // PID 306/iAP2 answers FA with firmware/version bytes. Do not
                // echo another FA or the accessory and app form an ACK loop.
            } else if h == IRProto.auth1 {                // FC FC FC FC + version
                if !identified {
                    identified = true
                    let ver = data.count >= 6 ? "\(data[4]) \(data[5])" : "?"
                    addLog("IDENTIFIED via FC reply, ver=\(ver)")
                    authAck()                              // send FA FA FA FA back
                }
            }
        }
        guard learning else { return }
        inputBuffer += data
        parseLearnBuffer()
    }

    private func parseLearnBuffer() {
        let marker = IRProto.startLearn
        while learning {
            guard let markerStart = inputBuffer.indices.first(where: { index in
                index + marker.count <= inputBuffer.count &&
                    Array(inputBuffer[index..<(index + marker.count)]) == marker
            }) else {
                // Preserve a possible partial marker at the end, but discard stale
                // ACK/version bytes before it so the buffer cannot grow forever.
                if inputBuffer.count > marker.count - 1 {
                    inputBuffer.removeFirst(inputBuffer.count - (marker.count - 1))
                }
                return
            }
            if markerStart > 0 { inputBuffer.removeFirst(markerStart) }
            guard inputBuffer.count >= 6 else { return }

            let payloadLength = Int(inputBuffer[4]) * 256 + Int(inputBuffer[5])
            guard payloadLength > 0 && payloadLength <= 8192 else {
                addLog("IGNORED invalid learn length \(payloadLength)")
                inputBuffer.removeFirst()
                continue
            }
            guard inputBuffer.count >= 6 + payloadLength else { return }

            let payload = Array(inputBuffer[6..<(6 + payloadLength)])
            inputBuffer.removeFirst(6 + payloadLength)
            let timings = IRProto.decodeLearn(payload)
            let quality = assessCapture(timings)
            addLog("LEARN FRAME \(timings.count) timings [\(quality.reason)]: " + timings.prefix(12).map(String.init).joined(separator: ",") + (timings.count > 12 ? " ..." : ""))

            if quality.valid {
                learnedRawPayload = payload
                learnedTimings = timings
                learnedCaptureLooksValid = true
                learnFeedback = "Captured \(timings.count) clean timings — ready to test or save"
                // One valid button press is one capture.
                learning = false
                writeRaw(IRProto.stopLearn, "AUTO STOP after valid capture")
                if hapticsEnabled { captureHaptic.notificationOccurred(.success) }
                recordPlanCapture(timings)
            } else {
                // The dongle frequently returns an ambient-noise block containing
                // zero/16 us pulses. Do not expose or save it as a learned button.
                learnedRawPayload = []
                learnedTimings = []
                learnedCaptureLooksValid = false
                learnFeedback = "Noise rejected (\(quality.reason)) — still listening…"
                writeRaw(IRProto.stopLearn, "REJECT NOISE / STOP")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self, self.learning else { return }
                    self.inputBuffer.removeAll(keepingCapacity: true)
                    self.learnAcknowledged = false
                    self.learnAckRetryCount = 0
                    self.learnAttemptID = UUID()
                    self.writeRaw(IRProto.startLearn, "RE-ARM AFTER NOISE")
                    self.learnFeedback = "Noise rejected — receiver re-armed; press once"
                    self.checkLearnAcknowledgement(for: self.learnAttemptID)
                }
            }
        }
    }

    /// Reject blocks that cannot be a usable demodulated IR waveform. Genuine
    /// protocols vary in length, so this intentionally checks signal physics
    /// rather than assuming NEC or a fixed number of timings.
    private func assessCapture(_ timings: [Int]) -> (valid: Bool, reason: String) {
        guard timings.count >= 10 else { return (false, "too short: \(timings.count)") }
        let zeros = timings.filter { $0 == 0 }.count
        if zeros > 0 { return (false, "\(zeros) zero-length pulses") }
        let tiny = timings.filter { $0 < 80 }.count
        if tiny * 20 > timings.count { return (false, "too many sub-80 us pulses") }
        guard let first = timings.first, first >= 300 else {
            return (false, "implausible first mark \(timings.first ?? 0) us")
        }
        guard (timings.max() ?? 0) >= 1000 else { return (false, "no framing interval") }
        return (true, "clean")
    }

    private func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02X", $0) }.joined(separator: " ") }
    private func addLog(_ s: String) {
        let line = "[\(Self.fmt.string(from: Date()))] \(s)"
        log.append(line)
        if log.count > 400 { log.removeFirst(log.count - 400) }
        appendDiagnosticFile(line)
    }

    /// Persist every diagnostic line so it can be copied from the phone with
    /// `IRDongleLab/pull_diagnostics.sh`; the on-screen log remains capped.
    private func appendDiagnosticFile(_ line: String) {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("irdongle_diagnostics.log")
        do {
            if !FileManager.default.fileExists(atPath: url.path) {
                try data.write(to: url, options: .atomic)
            } else {
                let handle = try FileHandle(forWritingTo: url)
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
                try handle.close()
            }
        } catch {
            // Logging must never interfere with accessory I/O. File errors are
            // intentionally not fed back through addLog (which would recurse).
        }
    }

    private var photoDirectory: URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = root.appendingPathComponent("RemotePhotos", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func photoData(remoteID: UUID) -> Data? {
        guard let filename = remotes.first(where: { $0.id == remoteID })?.photoFilename else { return nil }
        return try? Data(contentsOf: photoDirectory.appendingPathComponent(filename))
    }

    func setPhoto(_ image: UIImage, remoteID: UUID) {
        guard let index = remotes.firstIndex(where: { $0.id == remoteID }) else { return }
        let canonical = Self.canonicalRemoteImage(image)
        guard let data = canonical.jpegData(compressionQuality: 0.80) else { return }
        let filename = "\(remoteID.uuidString).jpg"
        do {
            try data.write(to: photoDirectory.appendingPathComponent(filename), options: .atomic)
            remotes[index].photoFilename = filename // replacing the same filename enforces one photo
            persistRemotes()
            if learningPlan?.remoteID == remoteID {
                learningPlan = nil
                persistLearningPlan()
                planStatus = "Photo replaced. Analyze it to create a new button plan."
            }
        } catch { addLog("PHOTO ERROR: \(error.localizedDescription)") }
    }

    func croppedButtonIcon(_ button: LearningPlanButton, remoteID: UUID) -> UIImage? {
        guard let box = button.box2D, box.count == 4,
              let data = photoData(remoteID: remoteID), let image = UIImage(data: data),
              let cg = image.cgImage else { return nil }
        let width = CGFloat(cg.width), height = CGFloat(cg.height)
        let y0 = CGFloat(box[0]) / 1000 * height
        let x0 = CGFloat(box[1]) / 1000 * width
        let y1 = CGFloat(box[2]) / 1000 * height
        let x1 = CGFloat(box[3]) / 1000 * width
        let paddingX = width * 0.03, paddingY = height * 0.03
        let crop = CGRect(
            x: max(0, x0 - paddingX), y: max(0, y0 - paddingY),
            width: min(width, x1 + paddingX) - max(0, x0 - paddingX),
            height: min(height, y1 + paddingY) - max(0, y0 - paddingY)
        ).integral
        guard crop.width > 0, crop.height > 0, let cropped = cg.cropping(to: crop) else { return nil }
        return UIImage(cgImage: cropped, scale: 1, orientation: .up)
    }

    private static func canonicalRemoteImage(_ image: UIImage) -> UIImage {
        let sourceSize = image.size
        guard sourceSize.width > 0, sourceSize.height > 0 else { return image }
        let scale = min(1, 1024 / max(sourceSize.width, sourceSize.height))
        let target = CGSize(width: max(1, (sourceSize.width * scale).rounded()),
                            height: max(1, (sourceSize.height * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            UIColor.black.setFill()
            UIRectFill(CGRect(origin: .zero, size: target))
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    func exportJSON() throws -> URL {
        let exported = remotes.map { remote in
            IRExportBundle.ExportRemote(
                id: remote.id,
                name: remote.name,
                deviceDescription: remote.deviceDescription,
                photoJPEGBase64: photoData(remoteID: remote.id)?.base64EncodedString(),
                buttons: remote.buttons
            )
        }
        let bundle = IRExportBundle(remotes: exported)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("IR-Remotes-\(Self.fileDate.string(from: Date())).json")
        try encoder.encode(bundle).write(to: url, options: .atomic)
        return url
    }

    private func loadRemotes() {
        if let data = UserDefaults.standard.data(forKey: Self.remotesKey),
           let decoded = try? JSONDecoder().decode([IRRemote].self, from: data) {
            remotes = decoded
            return
        }
        // One-time migration from the original flat button list.
        if let data = UserDefaults.standard.data(forKey: Self.savedCommandsKey),
           let commands = try? JSONDecoder().decode([SavedIRCommand].self, from: data), !commands.isEmpty {
            remotes = [IRRemote(name: "My Remote", buttons: commands)]
            persistRemotes()
        }
    }

    private func persistRemotes() {
        do { UserDefaults.standard.set(try JSONEncoder().encode(remotes), forKey: Self.remotesKey) }
        catch { addLog("SAVE ERROR: \(error.localizedDescription)") }
    }

    private func loadLearningPlan() {
        guard let data = UserDefaults.standard.data(forKey: Self.learningPlanKey),
              let plan = try? JSONDecoder().decode(RemoteLearningPlan.self, from: data) else { return }
        learningPlan = plan
        planStatus = "Learning plan restored."
    }

    private func persistLearningPlan() {
        guard let learningPlan else { UserDefaults.standard.removeObject(forKey: Self.learningPlanKey); return }
        if let data = try? JSONEncoder().encode(learningPlan) { UserDefaults.standard.set(data, forKey: Self.learningPlanKey) }
    }
    static let fmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }()
    static let fileDate: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; return f }()
    static let fileTimestamp: ISO8601DateFormatter = ISO8601DateFormatter()
}

// MARK: - UI

struct CameraPicker: UIViewControllerRepresentable {
    let onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let parent: CameraPicker
        init(parent: CameraPicker) { self.parent = parent }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.onImage(image) }
            parent.dismiss()
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}


struct RemoteControlView: View {
    @ObservedObject var d: IRDongle
    @Environment(\.scenePhase) private var scenePhase
    @State private var cameraRemoteID: UUID?
    @State private var showCamera = false
    @State private var showSettings = false
    @State private var selectedRemoteID: UUID?
    @State private var showRenameRemote = false
    @State private var remoteNameDraft = ""
    @State private var pendingDeleteRemoteID: UUID?

    private var selectedRemote: IRRemote? { d.remotes.first { $0.id == selectedRemoteID } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Circle().fill(d.connected ? .green : .red).frame(width: 12, height: 12)
                        Text(d.status).font(.footnote).lineLimit(1)
                        Spacer()
                        Button("Reconnect") { d.connect() }.font(.footnote)
                    }
                    if !d.remotes.isEmpty {
                        HStack(spacing: 6) {
                            Text("Remote").font(.caption).foregroundStyle(.secondary)
                            Picker("Remote", selection: $selectedRemoteID) {
                                ForEach(d.remotes) { Text($0.name).tag(Optional($0.id)) }
                            }
                            .labelsHidden().pickerStyle(.menu).controlSize(.small)
                            Spacer()
                        }
                    }
                    if d.remotes.isEmpty {
                        Text("Create a remote from the selector in Learn to begin.").foregroundStyle(.secondary)
                    }
                    if let remote = selectedRemote {
                        GroupBox {
                            VStack(alignment: .leading, spacing: 12) {
                                if let data = d.photoData(remoteID: remote.id), let image = UIImage(data: data) {
                                    Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 220)
                                        .clipShape(RoundedRectangle(cornerRadius: 12))
                                }
                                HStack {
                                    Button(remote.photoFilename == nil ? "Take Remote Photo" : "Replace Photo") {
                                        cameraRemoteID = remote.id; showCamera = true
                                    }.buttonStyle(.bordered)
                                    Spacer()
                                    Button("Delete Remote", role: .destructive) {
                                        pendingDeleteRemoteID = remote.id
                                    }
                                }
                                TextField("Optional device name/model", text: Binding(
                                    get: { d.remotes.first(where: { $0.id == remote.id })?.deviceDescription ?? "" },
                                    set: { d.updateDeviceDescription(remoteID: remote.id, value: $0) }
                                )).textFieldStyle(.roundedBorder)
                                if remote.buttons.isEmpty {
                                    Text("No buttons saved for this remote yet.").foregroundStyle(.secondary)
                                } else {
                                    ForEach(remote.buttons) { command in
                                        HStack {
                                            Button { d.transmit(command) } label: {
                                                Label(command.name, systemImage: "dot.radiowaves.left.and.right")
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                            }
                                            .buttonStyle(.borderedProminent).disabled(!d.connected || d.txBusy)
                                            Button(role: .destructive) { d.deleteCommand(command, remoteID: remote.id) } label: {
                                                Image(systemName: "trash")
                                            }.buttonStyle(.bordered)
                                        }
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text(remote.name)
                                Button {
                                    remoteNameDraft = remote.name
                                    showRenameRemote = true
                                } label: { Image(systemName: "pencil") }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Rename \(remote.name)")
                            }
                        }
                    }
                }.padding()
            }
            .navigationTitle("My Remotes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active, d.handsFreeEnabled {
                    d.stopHandsFree(status: "Hands-free stopped while the app is not active")
                }
            }
            .onAppear {
                if selectedRemote == nil { selectedRemoteID = d.remotes.first?.id }
            }
            .alert("Rename Remote", isPresented: $showRenameRemote) {
                TextField("Remote name", text: $remoteNameDraft)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    if let id = selectedRemoteID { d.updateRemoteName(remoteID: id, value: remoteNameDraft) }
                }
                .disabled(remoteNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .confirmationDialog(
                "Delete \(d.remotes.first(where: { $0.id == pendingDeleteRemoteID })?.name ?? "Remote")?",
                isPresented: Binding(
                    get: { pendingDeleteRemoteID != nil },
                    set: { if !$0 { pendingDeleteRemoteID = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete Remote", role: .destructive) {
                    if let id = pendingDeleteRemoteID {
                        d.deleteRemote(id: id)
                        selectedRemoteID = d.remotes.first?.id
                    }
                    pendingDeleteRemoteID = nil
                }
                Button("Cancel", role: .cancel) { pendingDeleteRemoteID = nil }
            } message: {
                Text("This permanently deletes the remote, its photo, saved IR buttons, and associated learning plan. This cannot be undone.")
            }
            .sheet(isPresented: $showCamera) {
                if let id = cameraRemoteID {
                    CameraPicker { image in d.setPhoto(image, remoteID: id) }.ignoresSafeArea()
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView(d: d) }
        }
    }
}

struct SettingsView: View {
    @ObservedObject var d: IRDongle
    @Environment(\.dismiss) private var dismiss
    @State private var apiKeyDraft = ""
    @State private var shareURL: URL?
    @State private var voiceRemoteID: UUID?

    var body: some View {
        NavigationStack {
            Form {
                Section("Hands-Free Voice Control") {
                    if d.remotes.isEmpty {
                        Text("Create a remote first.").foregroundStyle(.secondary)
                    } else {
                        Picker("Remote", selection: $voiceRemoteID) {
                            ForEach(d.remotes) { Text($0.name).tag(Optional($0.id)) }
                        }
                        Toggle("Listen for saved button names", isOn: Binding(
                            get: { d.handsFreeEnabled },
                            set: { d.setHandsFree($0, remoteID: voiceRemoteID) }
                        ))
                        .disabled(!d.connected || (d.remotes.first(where: { $0.id == voiceRemoteID })?.buttons.isEmpty ?? true))
                        Label(d.voiceStatus, systemImage: d.handsFreeEnabled ? "waveform.circle.fill" : "mic.slash")
                            .font(.callout).foregroundStyle(d.handsFreeEnabled ? .green : .secondary)
                        if !d.lastVoiceCommand.isEmpty { Text(d.lastVoiceCommand).font(.caption).foregroundStyle(.secondary) }
                        Text("Matches short phrases to the selected remote’s saved button names. Unrelated speech is ignored.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Gemini Button Extraction") {
                    Text("Gemini analyzes a remote photo to identify button names, glyphs, and locations. The API key stays in this device’s Keychain.")
                        .font(.caption).foregroundStyle(.secondary)
                    SecureField("Gemini API key", text: $apiKeyDraft).textContentType(.password)
                    HStack {
                        Button("Save Key") { d.saveAPIKey(apiKeyDraft) }
                        Spacer()
                        Button("Clear Key", role: .destructive) { apiKeyDraft = ""; d.saveAPIKey("") }
                    }
                    Text(d.automationStatus).font(.caption).foregroundStyle(.secondary)
                }
                Section("Backup & Share") {
                    Text("Exports a self-contained JSON file with every remote, photo, carrier frequency, and raw mark/space timing.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button {
                        do { shareURL = try d.exportJSON() }
                        catch { d.automationStatus = "Export failed: \(error.localizedDescription)" }
                    } label: { Label("Export All Remotes as JSON", systemImage: "square.and.arrow.up") }
                    .disabled(d.remotes.isEmpty)
                }
            }
            .navigationTitle("Settings")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear {
                apiKeyDraft = d.geminiAPIKey
                if voiceRemoteID == nil { voiceRemoteID = d.remotes.first?.id }
            }
            .sheet(isPresented: Binding(
                get: { shareURL != nil },
                set: { if !$0 { shareURL = nil } }
            )) { if let url = shareURL { ActivityShareSheet(items: [url]) } }
        }
    }
}

struct DebugView: View {
    @ObservedObject var d: IRDongle
    @State private var selectedRemoteID: UUID?
    @State private var commandName = ""
    private var selectedRemote: IRRemote? { d.remotes.first { $0.id == selectedRemoteID } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Circle().fill(d.connected ? .green : .red).frame(width: 12, height: 12)
                        Text(d.status).font(.footnote).lineLimit(1)
                        Spacer()
                        Button("Reconnect") { d.connect() }.font(.footnote)
                    }
                    GroupBox("Single Button Learning") {
                        VStack(alignment: .leading, spacing: 10) {
                            if d.remotes.isEmpty {
                                Text("Create a remote in My Remotes first.").foregroundStyle(.secondary)
                            } else {
                                Picker("Save to remote", selection: $selectedRemoteID) {
                                    ForEach(d.remotes) { Text($0.name).tag(Optional($0.id)) }
                                }.pickerStyle(.menu)
                            }
                            HStack {
                                Button(d.learning ? "Listening…" : "Start Learning") { d.startLearn() }
                                    .buttonStyle(.borderedProminent).tint(d.learning ? .orange : .blue)
                                    .disabled(!d.connected || d.learning || selectedRemote == nil)
                                Button("Stop") { d.stopLearn() }.buttonStyle(.bordered).disabled(!d.learning)
                                Spacer()
                                Text("\(d.learnedTimings.count) timings").font(.caption).foregroundStyle(.secondary)
                            }
                            Label(d.learnFeedback, systemImage: d.learning ? "waveform" : (d.learnedTimings.isEmpty ? "info.circle" : (d.learnedCaptureLooksValid ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")))
                                .font(.callout)
                                .foregroundStyle(d.learning ? .orange : (d.learnedTimings.isEmpty ? .secondary : (d.learnedCaptureLooksValid ? .green : .orange)))
                            Toggle("Haptic feedback on capture", isOn: $d.hapticsEnabled).font(.callout)
                            TextField("Button name (for example, TV Power)", text: $commandName).textFieldStyle(.roundedBorder)
                            HStack {
                                Button("Test") { d.transmitWhole() }.buttonStyle(.bordered)
                                    .disabled(d.learnedTimings.isEmpty || d.txBusy)
                                Button("Save Button") {
                                    if let id = selectedRemoteID, d.saveLearned(name: commandName, remoteID: id) { commandName = "" }
                                }
                                .buttonStyle(.borderedProminent).tint(.green)
                                .disabled(commandName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || d.learnedTimings.isEmpty || selectedRemote == nil)
                            }
                        }
                    }
                    GroupBox("Diagnostics") {
                        VStack(alignment: .leading, spacing: 10) {
                            Label(d.selfTestStatus, systemImage: d.selfTestStatus == "Protocol tests passed" ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(d.selfTestStatus == "Protocol tests passed" ? .green : .red)
                            HStack {
                                Button("FC") { d.auth() }.buttonStyle(.bordered)
                                Button("FA") { d.authAck() }.buttonStyle(.bordered)
                                Button("USB chunks") { d.transmitLearned() }.buttonStyle(.bordered)
                                    .disabled(d.learnedTimings.isEmpty || d.txBusy)
                                Button("No-CRC chunks") { d.transmitChunksNoChecksum() }.buttonStyle(.bordered)
                                    .disabled(d.learnedTimings.isEmpty || d.txBusy)
                            }.font(.caption)
                            ScrollViewReader { proxy in
                                ScrollView {
                                    LazyVStack(alignment: .leading, spacing: 2) {
                                        ForEach(Array(d.log.enumerated()), id: \.offset) { index, line in
                                            Text(line).font(.system(size: 10, design: .monospaced))
                                                .frame(maxWidth: .infinity, alignment: .leading).id(index)
                                        }
                                    }
                                }
                                .frame(minHeight: 240, maxHeight: 420)
                                .onChange(of: d.log.count) { _, _ in
                                    if let last = d.log.indices.last { proxy.scrollTo(last, anchor: .bottom) }
                                }
                            }
                        }
                    }
                }.padding()
            }
            .navigationTitle("Debug")
            .onAppear { if selectedRemoteID == nil { selectedRemoteID = d.remotes.first?.id } }
        }
    }
}

struct FullRemoteLearningView: View {
    @ObservedObject var d: IRDongle
    @State private var selectedRemoteID: UUID?
    @State private var photoItem: PhotosPickerItem?
    @State private var showCamera = false
    @State private var reviewMode = "List"
    @State private var showAddRemote = false
    @State private var newRemoteName = ""

    private var selectedRemote: IRRemote? { d.remotes.first { $0.id == selectedRemoteID } }
    private var selectedImage: UIImage? {
        guard let id = selectedRemoteID, let data = d.photoData(remoteID: id) else { return nil }
        return UIImage(data: data)
    }
    private var selectedPlan: RemoteLearningPlan? {
        guard d.learningPlan?.remoteID == selectedRemoteID else { return nil }
        return d.learningPlan
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    GroupBox("1. Remote Photo") {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Picker("Remote", selection: $selectedRemoteID) {
                                    if d.remotes.isEmpty { Text("No remotes").tag(Optional<UUID>.none) }
                                    ForEach(d.remotes) { Text($0.name).tag(Optional($0.id)) }
                                }.pickerStyle(.menu)
                                Spacer()
                                Button { showAddRemote = true } label: {
                                    Label("Add Remote", systemImage: "plus")
                                }.buttonStyle(.bordered)
                            }
                            if let image = selectedImage {
                                Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 240)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                            }
                            HStack {
                                PhotosPicker(selection: $photoItem, matching: .images) {
                                    Label(selectedRemote?.photoFilename == nil ? "Choose from Photos" : "Replace from Photos", systemImage: "photo")
                                }
                                .buttonStyle(.bordered)
                                .disabled(selectedRemoteID == nil)
                                Button { showCamera = true } label: {
                                    Label(selectedRemote?.photoFilename == nil ? "Take Photo" : "Retake Photo", systemImage: "camera")
                                }
                                .buttonStyle(.bordered)
                                .disabled(selectedRemoteID == nil || !UIImagePickerController.isSourceTypeAvailable(.camera))
                            }
                            if selectedPlan != nil {
                                Text("Replacing the photo discards this remote’s current extraction and guided-learning plan.")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                            Button {
                                if let id = selectedRemoteID { d.analyzeRemotePhoto(remoteID: id) }
                            } label: {
                                Label(d.analyzingRemote ? "Analyzing…" : (selectedPlan == nil ? "Analyze Buttons" : "Analyze Again (uses Gemini)"), systemImage: "sparkles")
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(selectedRemote?.photoFilename == nil || d.analyzingRemote || d.geminiAPIKey.isEmpty)
                            if d.geminiAPIKey.isEmpty {
                                Text("Save a Gemini API key under Gemini Button Extraction in the Remote tab.")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                            if selectedPlan != nil {
                                Label("The extracted buttons and boxes are stored locally. Guided learning and progress resets do not call Gemini.", systemImage: "internaldrive")
                                    .font(.caption).foregroundStyle(.green)
                            }
                        }
                    }

                    if let plan = selectedPlan {
                        GroupBox("2. Review Button Plan") {
                            VStack(alignment: .leading, spacing: 8) {
                                Picker("Review style", selection: $reviewMode) {
                                    Text("List").tag("List")
                                    Text("Layout").tag("Layout")
                                }
                                .pickerStyle(.segmented)
                                Text("Rename, inspect, reorder, remove, or add buttons before learning.")
                                    .font(.caption).foregroundStyle(.secondary)
                                if reviewMode == "Layout", let image = selectedImage {
                                    spatialLayout(image: image, plan: plan)
                                } else {
                                    ForEach(plan.buttons) { button in
                                        HStack(alignment: .top, spacing: 10) {
                                            ZStack(alignment: .topLeading) {
                                                if let remoteID = selectedRemoteID,
                                                   let crop = d.croppedButtonIcon(button, remoteID: remoteID) {
                                                    Image(uiImage: crop).resizable().scaledToFill()
                                                        .frame(width: 58, height: 58).clipped()
                                                        .clipShape(RoundedRectangle(cornerRadius: 9))
                                                } else {
                                                    Text(button.iconText ?? "?").font(.title2)
                                                        .frame(width: 58, height: 58)
                                                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
                                                }
                                                Text("\(button.sourceIndex ?? (plan.buttons.firstIndex(of: button) ?? 0) + 1)")
                                                    .font(.caption2.bold()).padding(3)
                                                    .background(.black.opacity(0.72), in: Circle()).foregroundStyle(.white)
                                            }
                                            VStack(alignment: .leading, spacing: 4) {
                                                HStack {
                                                    Image(systemName: icon(for: button.state)).foregroundStyle(color(for: button.state))
                                                    TextField("Button name", text: Binding(
                                                        get: { d.learningPlan?.buttons.first(where: { $0.id == button.id })?.name ?? button.name },
                                                        set: { d.updatePlanButtonName(id: button.id, name: $0) }
                                                    )).textFieldStyle(.roundedBorder)
                                                }
                                                if let description = button.iconDescription, !description.isEmpty {
                                                    Text(description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                                }
                                                HStack {
                                                    Button { d.movePlanButton(id: button.id, offset: -1) } label: { Image(systemName: "arrow.up") }
                                                        .disabled(plan.buttons.first?.id == button.id)
                                                    Button { d.movePlanButton(id: button.id, offset: 1) } label: { Image(systemName: "arrow.down") }
                                                        .disabled(plan.buttons.last?.id == button.id)
                                                    Spacer()
                                                    Button(role: .destructive) { d.deletePlanButton(id: button.id) } label: { Image(systemName: "trash") }
                                                }.buttonStyle(.borderless)
                                            }
                                        }.padding(.vertical, 3)
                                    }
                                }
                                Button { d.addPlanButton() } label: { Label("Add Missing Button", systemImage: "plus") }
                                    .buttonStyle(.bordered)
                                if let version = plan.modelVersion {
                                    Text("Analyzed by \(version)" + (plan.totalTokenCount.map { " • \($0) tokens" } ?? ""))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }

                        GroupBox("3. Guided Learning") {
                            VStack(alignment: .leading, spacing: 10) {
                                ProgressView(value: Double(plan.buttons.filter { $0.state == .complete || $0.state == .skipped }.count), total: Double(max(1, plan.buttons.count)))
                                Text(d.planStatus).font(.callout)
                                if plan.currentIndex < plan.buttons.count,
                                   plan.buttons.contains(where: { $0.state != .complete && $0.state != .skipped }) {
                                    let current = plan.buttons[plan.currentIndex]
                                    HStack {
                                        if let remoteID = selectedRemoteID,
                                           let crop = d.croppedButtonIcon(current, remoteID: remoteID) {
                                            Image(uiImage: crop).resizable().scaledToFill().frame(width: 64, height: 64)
                                                .clipped().clipShape(RoundedRectangle(cornerRadius: 10))
                                        } else if let glyph = current.iconText {
                                            Text(glyph).font(.largeTitle).frame(width: 64, height: 64)
                                        }
                                        VStack(alignment: .leading) {
                                            Text("Button \(plan.currentIndex + 1) of \(plan.buttons.count)").font(.caption).foregroundStyle(.secondary)
                                            Text(current.name).font(.headline)
                                            if let description = current.iconDescription { Text(description).font(.caption).foregroundStyle(.secondary) }
                                        }
                                    }
                                    Text("Hold the physical remote 2–3 cm from the dongle and aim directly at its receiver.")
                                        .font(.caption).foregroundStyle(.orange)
                                    Text("A useful setup is to lay the phone on a table and place the remote beside it, pointed directly at the dongle. Then only your finger needs to move between physical buttons.")
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text("Captures: \(current.captures.count) of \(current.state == .needsThird ? 3 : 2)")
                                        .font(.caption).foregroundStyle(.secondary)
                                    if !d.connected {
                                        Label("IR dongle disconnected. Your reviewed button plan is saved; reconnecting will not call Gemini.", systemImage: "cable.connector.slash")
                                            .font(.caption).foregroundStyle(.orange)
                                    }
                                    HStack(spacing: 6) {
                                        Button(d.connected ? (current.captures.isEmpty ? "Start" : "Capture") : "Reconnect Dongle") {
                                            if d.connected { d.beginCurrentPlanCapture() } else { d.connect() }
                                        }
                                            .buttonStyle(.borderedProminent)
                                            .disabled(d.learning || current.state == .complete || current.state == .skipped)
                                        Button("Skip") { d.skipCurrentPlanButton() }.buttonStyle(.bordered)
                                            .disabled(current.state == .complete || current.state == .skipped)
                                        Button("Restart Button") { d.restartCurrentPlanButton() }.buttonStyle(.bordered)
                                    }
                                    .font(.caption)
                                }
                                Button("Restart Sequence (Keep Gemini)") { d.restartGuidedLearningProgress() }
                                    .buttonStyle(.bordered)
                                    .font(.caption)
                                Text("Deletes this plan’s learned IR captures and saved commands, then starts again from the first extracted button. The Gemini names, icons, boxes, layout, photo, and analysis are retained; Gemini is not called.")
                                    .font(.caption2).foregroundStyle(.secondary)
                                Button("Discard Plan", role: .destructive) { d.resetLearningPlan() }.font(.caption)
                            }
                        }
                    } else {
                        GroupBox("Learning Plan") {
                            Text(d.planStatus).foregroundStyle(.secondary)
                        }
                    }
                }.padding()
            }
            .navigationTitle("Learn")
            .onAppear { if selectedRemoteID == nil { selectedRemoteID = d.learningPlan?.remoteID ?? d.remotes.first?.id } }
            .alert("Add Remote", isPresented: $showAddRemote) {
                TextField("Remote name", text: $newRemoteName)
                Button("Cancel", role: .cancel) { newRemoteName = "" }
                Button("Add") {
                    if let id = d.createRemote(name: newRemoteName) { selectedRemoteID = id }
                    newRemoteName = ""
                }
                .disabled(newRemoteName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } message: {
                Text("The new remote will become the selected learning target.")
            }
            .sheet(isPresented: $showCamera) {
                if let remoteID = selectedRemoteID {
                    CameraPicker { image in d.setPhoto(image, remoteID: remoteID) }.ignoresSafeArea()
                }
            }
            .onChange(of: photoItem) { _, item in
                guard let item, let remoteID = selectedRemoteID else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                        await MainActor.run { d.setPhoto(image, remoteID: remoteID); photoItem = nil }
                    }
                }
            }
        }
    }

    private func spatialLayout(image: UIImage, plan: RemoteLearningPlan) -> some View {
        Image(uiImage: image)
            .resizable()
            .aspectRatio(image.size.width / max(1, image.size.height), contentMode: .fit)
            .overlay {
                GeometryReader { geometry in
                    ZStack(alignment: .topLeading) {
                ForEach(plan.buttons) { button in
                    if let box = button.box2D, box.count == 4 {
                        let x = CGFloat(box[1] + box[3]) / 2000 * geometry.size.width
                        let y = CGFloat(box[0] + box[2]) / 2000 * geometry.size.height
                        let width = max(34, CGFloat(box[3] - box[1]) / 1000 * geometry.size.width)
                        let height = max(34, CGFloat(box[2] - box[0]) / 1000 * geometry.size.height)
                        ZStack(alignment: .topTrailing) {
                            if let remoteID = selectedRemoteID,
                               let crop = d.croppedButtonIcon(button, remoteID: remoteID) {
                                Image(uiImage: crop).resizable().scaledToFill()
                            } else {
                                Text(button.iconText ?? "?").frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                            Text("\(button.sourceIndex ?? 0)").font(.system(size: 9, weight: .bold))
                                .padding(2).background(.blue, in: Circle()).foregroundStyle(.white)
                        }
                        .frame(width: width, height: height).clipped()
                        .background(.thinMaterial)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                        .overlay(RoundedRectangle(cornerRadius: 7).stroke(.blue, lineWidth: 2))
                        .position(x: x, y: y)
                        .accessibilityLabel(button.name)
                    }
                }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func icon(for state: LearningPlanButton.State) -> String {
        switch state { case .complete: "checkmark.circle.fill"; case .skipped: "forward.circle"; case .capturing, .needsThird: "waveform.circle"; case .pending: "circle" }
    }
    private func color(for state: LearningPlanButton.State) -> Color {
        switch state { case .complete: .green; case .skipped: .secondary; case .capturing, .needsThird: .orange; case .pending: .secondary }
    }
}

struct ContentView: View {
    @StateObject private var d = IRDongle()
    var body: some View {
        TabView {
            RemoteControlView(d: d)
                .tabItem { Label("My Remotes", systemImage: "av.remote") }
            FullRemoteLearningView(d: d)
                .tabItem { Label("Learn", systemImage: "wand.and.stars") }
            DebugView(d: d)
                .tabItem { Label("Debug", systemImage: "ladybug") }
        }
    }
}

@main
struct IRDongleLabApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}
