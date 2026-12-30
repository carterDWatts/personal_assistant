import AppIntents
import ActivityKit
import AVFoundation
import Speech
import UserNotifications
import SwiftUI

/// One user-triggered recording. iOS owns the wake phrase; no idle microphone.
@MainActor final class QuickVoice: ObservableObject {
    static let shared = QuickVoice()
    static let enabledKey = "quickVoiceOwner"
    static let scheduleKey = "quickVoiceSchedule"
    weak var chat: Chat?
    @Published private(set) var state: QuickActivity.ContentState?
    @Published private(set) var review: String?
    @Published private(set) var problem: String?
    private var activity: Activity<QuickActivity>?
    var activityID: String? { activity?.id }
    private let voice = LiveVoice()
    private var work: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var observer: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var played = false

    var enabled: Bool {
        guard let id = Account.shared.cacheID else { return false }
        return UserDefaults.standard.string(forKey: Self.enabledKey) == id
    }

    func disable() {
        UserDefaults.standard.removeObject(forKey: Self.enabledKey)
        UserDefaults.standard.removeObject(forKey: Self.scheduleKey)
        clear()
        stop()
    }

    func clear() {
        expiry?.cancel()
        review = nil
        problem = nil
    }

    private func offerReview(_ question: String) {
        clear()
        review = question
        expiry = Task {
            try? await Task.sleep(for: .seconds(120))
            if !Task.isCancelled { self.review = nil }
        }
    }

    func start() throws {
        guard enabled else { throw AccountError("Turn on Lock Screen voice in Bunny Man settings first.") }
        guard state == nil, chat?.voice != true, chat?.meetingCapture.active != true else {
            throw AccountError("The microphone is already in use.")
        }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            throw AccountError("Allow Live Activities for Bunny Man in Settings first.")
        }
        let item = try Activity.request(attributes: QuickActivity(),
            content: ActivityContent(state: .listening, staleDate: Date().addingTimeInterval(45)))
        clear()
        activity = item
        state = .listening
        played = false
        observer = Task {
            for await status in item.activityStateUpdates {
                guard !Task.isCancelled, self.activityID == item.id else { return }
                if status == .dismissed || status == .ended { self.stop(); return }
            }
        }
        voice.onError = { [weak self] error in self?.fail(error) }
        voice.onSpeech = { [weak self] in self?.timeout(35) }
        voice.onUtterance = { [weak self] text in self?.heard(text) }
        voice.onPlaybackStarted = { [weak self] in
            self?.played = true
            self?.update(.answering)
        }
        do {
            try voice.startQuickVoice()
            timeout(12)
        } catch {
            if activityID == item.id { fail(error.localizedDescription) }
            throw error
        }
    }

    private func timeout(_ seconds: Int) {
        deadline?.cancel()
        deadline = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            if self.state == .listening && self.voice.transcript.isEmpty { self.stop() }
            else { self.fail("That took too long. Try again.") }
        }
    }

    private func update(_ next: QuickActivity.ContentState) {
        guard let activity, state != next else { return }
        state = next
        Task { await activity.update(ActivityContent(state: next, staleDate: Date().addingTimeInterval(65))) }
    }

    private func heard(_ text: String) {
        guard state == .listening else { return }
        voice.prepareReply()
        voice.setMuted(true, finishUtterance: false)
        update(.waiting)
        timeout(65)
        work = Task {
            do {
                let reply = try await ask(text) { [weak self] url, words in self?.voice.play(url, text: words) }
                try Task.checkCancellation()
                while voice.hasPendingPlayback { try await Task.sleep(for: .milliseconds(80)) }
                // Only use an installed voice when the host didn't deliver playable audio.
                if !played {
                    voice.speak(reply)
                    while voice.hasPendingPlayback { try await Task.sleep(for: .milliseconds(80)) }
                }
                if !Task.isCancelled { stop() }
            } catch {
                if !Task.isCancelled { fail(error.localizedDescription) }
            }
        }
    }

    func ask(_ text: String, play: ((URL, String) -> Void)? = nil) async throws -> String {
        guard enabled, let id = Account.shared.cacheID else {
            throw AccountError("Turn on Lock Screen voice in Bunny Man settings first.")
        }
        if let seconds = QuickTimer.duration(text) {
            return try await QuickTimer.start(seconds) ?? "Allow notifications in iPhone Settings before setting a quick timer."
        }
        let result = try await QuickQuestion().ask(text, schedule: UserDefaults.standard.bool(forKey: Self.scheduleKey),
            voice: UserDefaults.standard.string(forKey: "hostedVoice"), play: play)
        try Task.checkCancellation()
        guard enabled, id == Account.shared.cacheID else { throw CancellationError() }
        if result.unlock { offerReview(text) }
        return result.text
    }

    private func fail(_ message: String) {
        problem = message
        stop()
    }

    func stop() {
        guard let activity else { return }
        self.activity = nil
        state = nil
        work?.cancel(); work = nil
        deadline?.cancel(); observer?.cancel()
        voice.stop()
        let final: QuickActivity.ContentState? = problem != nil ? .failed : review != nil ? .review : nil
        Task {
            await activity.end(final.map { ActivityContent(state: $0, staleDate: nil) },
                               dismissalPolicy: final == nil ? .immediate : .after(Date().addingTimeInterval(30)))
        }
    }
}

/// A locked speaker can start one short notification timer, never replace an existing one.
@MainActor enum QuickTimer {
    private static var scheduling = false
    static func duration(_ words: String) -> Int? {
        let text = words.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let pattern = /^(?:set|start) (?:a )?(?:timer for )?([a-z -]+|[0-9]{1,3})[ -](seconds?|minutes?|hours?)(?: timer)?$/
        guard let match = text.wholeMatch(of: pattern),
              text.contains(" timer for ") != text.hasSuffix(" timer") else { return nil }
        let amount = String(match.1)
        let numbers = NumberFormatter()
        numbers.locale = Locale(identifier: "en_US")
        numbers.numberStyle = .spellOut
        guard let n = Int(amount) ?? numbers.number(from: amount)?.intValue,
              (1...999).contains(n), Int(amount) != nil ||
                numbers.string(from: NSNumber(value: n))?.replacingOccurrences(of: "-", with: " ") == amount.replacingOccurrences(of: "-", with: " ") else { return nil }
        let seconds = n * (match.2.hasPrefix("hour") ? 3600 : match.2.hasPrefix("minute") ? 60 : 1)
        return (5...14400).contains(seconds) ? seconds : nil
    }

    static func start(_ seconds: Int) async throws -> String? {
        guard !scheduling else { return "I’m already setting a timer." }
        scheduling = true
        defer { scheduling = false }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized, settings.alertSetting == .enabled else { return nil }
        let id = "quick-voice-timer"
        guard !(await center.pendingNotificationRequests()).contains(where: { $0.identifier == id }) else {
            return "You already have a quick timer running. I left it alone."
        }
        try Task.checkCancellation()
        let content = UNMutableNotificationContent()
        let duration = Duration.seconds(seconds).formatted(.units(width: .wide))
        content.title = "Time’s up"
        content.body = "Your \(duration) timer finished."
        content.sound = .default
        try await center.add(UNNotificationRequest(identifier: id, content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: Double(seconds), repeats: false)))
        return "I’ll notify you in \(duration)."
    }
}

@available(iOS 18, *)
struct QuickVoiceSettings: View {
    @ObservedObject private var quick = QuickVoice.shared
    @AppStorage(QuickVoice.enabledKey) private var owner = ""
    @AppStorage(QuickVoice.scheduleKey) private var schedule = false
    @State private var authorizing = false
    @State private var error = ""
    private var enabled: Bool { !owner.isEmpty && owner == Account.shared.cacheID }

    var body: some View {
        List {
            Section {
                Toggle("Allow while locked", isOn: Binding(get: { enabled }, set: { value in
                    if value { Task { await enable() } }
                    else { quick.disable(); error = "" }
                })).disabled(authorizing)
                if enabled {
                    Toggle("Include calendar titles and times", isOn: $schedule)
                    Button(quick.state == nil ? "Try it now" : "Stop") {
                        if quick.state != nil { quick.stop() }
                        else {
                            Task {
                                error = ""
                                do { try quick.start() }
                                catch let failure { error = failure.localizedDescription }
                            }
                        }
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Anyone nearby can ask a question or start a short notification timer. If you include your calendar, I can read event titles and times for today and tomorrow aloud.")
                    Text("Your phone transcribes one question after the chime. I send the text to your host, separate from chat and memory. Open the app to approve other actions.")
                    if let message = error.isEmpty ? quick.problem : error { Text(message).foregroundStyle(.orange) }
                }
            }
            Section("Say “Hey Bunny Man”") {
                Label("In Shortcuts, create a shortcut with the Talk to Bunny Man action. Name it Bunny Voice.", systemImage: "1.circle")
                Label("In iPhone Settings, open Accessibility → Vocal Shortcuts. Choose Bunny Voice and train “Hey Bunny Man”.", systemImage: "2.circle")
                Label("Say the phrase, wait for the chime, then ask your question.", systemImage: "3.circle")
                ShortcutsLink()
            }
            Section("Other ways to start") {
                Text("Add Talk to Bunny Man to the Lock Screen or assign Bunny Voice to the Action button.")
                Text("You can also say “Siri, ask Bunny Man” and wait for the question prompt.")
            }
        }
        .navigationTitle("Lock Screen voice").navigationBarTitleDisplayMode(.inline)
    }

    private func enable() async {
        guard !authorizing, let id = Account.shared.cacheID else { return }
        authorizing = true
        defer { authorizing = false }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            error = "Allow Live Activities for Bunny Man in iPhone Settings first."; return
        }
        guard await AVAudioApplication.requestRecordPermission() else {
            error = "Allow microphone access in iPhone Settings."; return
        }
        let speech = await withCheckedContinuation { callback in
            SFSpeechRecognizer.requestAuthorization { callback.resume(returning: $0) }
        }
        guard speech == .authorized, SFSpeechRecognizer(locale: Locale(identifier: "en-US"))?.supportsOnDeviceRecognition == true else {
            error = "Enable speech recognition and on-device English (US) dictation first."; return
        }
        guard Account.shared.cacheID == id else { return }
        error = ""
        schedule = false
        owner = id
    }
}

struct QuickVoiceBar: View {
    @ObservedObject private var quick = QuickVoice.shared
    @ObservedObject var chat: Chat

    var body: some View {
        if let state = quick.state {
            HStack {
                Label(state.rawValue, systemImage: "waveform")
                Spacer()
                Button("Stop") { quick.stop() }
            }.padding(.horizontal, 20)
        } else if let text = quick.review ?? quick.problem {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(quick.review == nil ? "Lock Screen voice" : "From the Lock Screen").font(.caption).foregroundStyle(.secondary)
                    Text(text).lineLimit(4).truncationMode(.tail)
                    if quick.review != nil {
                        Button("Review in chat") {
                            guard quick.enabled, chat.draft.isEmpty else { return }
                            chat.draft = text
                            quick.clear()
                        }.disabled(!chat.draft.isEmpty || !chat.pendingImages.isEmpty || chat.notificationDiscussion != nil)
                    }
                }
                Spacer()
                Button { quick.clear() } label: { Image(systemName: "xmark.circle.fill") }
                    .foregroundStyle(.secondary).accessibilityLabel("Dismiss")
            }.padding(14).background(.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 18))
                .padding(.horizontal, 16).padding(.bottom, 8)
        }
    }
}
