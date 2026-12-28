import Foundation
import Combine
import AuthenticationServices

enum AssistantIdentity {
    static let name: String = {
        guard let url = Bundle.main.url(forResource: "identity", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let identity = try? JSONDecoder().decode(Identity.self, from: data) else { return "Assistant" }
        return identity.name
    }()
    private struct Identity: Decodable { let name: String }
}



private let isoFractional: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f }()
private let isoPlain = ISO8601DateFormatter()

func parseDate(_ value: Any?) -> Date? {
    guard let text = value as? String else { return nil }
    return isoFractional.date(from: text) ?? isoPlain.date(from: text)
}

func plain(_ value: Any?) -> String {
    switch value {
    case nil: return ""
    case let s as String: return s
    case let b as Bool: return b ? "yes" : "no"
    case let n as NSNumber: return n.stringValue
    default: return "\(value!)"
    }
}

/// One conversation, whichever device it is on. Mirrors the Mac client so both read the same events the same way.
@MainActor final class Chat: ObservableObject {
    @Published var messages: [ChatMessage] = [] { didSet { scheduleCache() } }
    private var cache: ChatCache?
    private var cacheTask: Task<Void, Never>?
    private func scheduleCache() {
        cacheTask?.cancel()
        guard cache != nil else { return }
        cacheTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            self?.saveCache()
        }
    }
    private func saveCache() {
        guard let cache, cache.account == Account.shared.cacheID else { return }
        cache.write(messages)
    }
    @Published var draft = UserDefaults.standard.string(forKey: "draft") ?? "" {
        didSet { UserDefaults.standard.set(draft, forKey: "draft") }
    }
    @Published var status = "Starting…"
    @Published var memoryStatus = ""
    @Published var attention: [AttentionItem] = []
    @Published var notificationDiscussion: [String: String]? = UserDefaults.standard.dictionary(forKey: "notificationDiscussion") as? [String: String]
    @Published var focusedMessage: UUID?
    func discussNotification(kind: String, id: String, title: String, messageID: String? = nil) {
        notificationDiscussion = ["kind":kind,"id":id,"title":title]
        if let messageID { notificationDiscussion?["message_id"] = messageID }
        UserDefaults.standard.set(notificationDiscussion, forKey: "notificationDiscussion")
        showNotificationMessage()
    }
    func clearNotificationDiscussion() {
        notificationDiscussion = nil
        UserDefaults.standard.removeObject(forKey: "notificationDiscussion")
    }
    func loadNotificationDiscussion() {
        if UserDefaults.standard.bool(forKey: "openChatReply") {
            UserDefaults.standard.removeObject(forKey: "openChatReply")
            clearNotificationDiscussion()
            selectedInboxMessageID = nil; focusedMessage = nil
            showInbox = false; showEmailDrafts = false
            transport.foreground(true)
            return
        }
        if let pending = UserDefaults.standard.dictionary(forKey: "notificationDiscussion") as? [String: String] {
            notificationDiscussion = pending
            showNotificationMessage()
        }
    }
    func reply(to message: ChatMessage) {
        guard let reference = message.reference, let kind = reference["kind"], let id = reference["id"] else { return }
        discussNotification(kind: kind, id: id, title: message.text, messageID: message.inboxSourceID ?? message.databaseID)
    }
    @Published var selectedInboxMessageID: String?
    func cancelInboxReply() {
        guard let id = selectedInboxMessageID, !busy else { return }
        Task {
            do {
                let result = try await transport.clientRequest("inbox_cancel", ["message_id": id])
                if result["cancelled"] as? Bool == true { messages.removeAll { $0.databaseID == id } }
                selectedInboxMessageID = nil; focusedMessage = nil
                clearNotificationDiscussion()
            } catch { status = "I couldn’t cancel that reply. Please try again." }
        }
    }
    @Published var showInbox = false
    func moneyRequest() async throws -> [String: Any] { try await transport.clientRequest("money", [:]) }
    func inboxRequest(_ args: [String: Any]) async throws -> [String: Any] { try await transport.clientRequest("inbox", args) }
    func receiveWorkUpdates() async {
        guard connected, !busy else { return }
        if let result = try? await transport.clientRequest("work_updates", [:]) {
            for row in result["messages"] as? [[String: Any]] ?? [] { appendDiscussion(row) }
        }
    }
    func openInbox(_ row: [String: Any], requestID: String) async throws {
        guard connected, !busy, let source = row["id"] else { throw ConnectionFailure("Finish the current reply first.") }
        let result = try await transport.clientRequest("inbox_open", ["message_id": String(describing: source), "request_id": requestID])
        guard let selected = result["message"] as? [String: Any] else { throw ConnectionFailure("Message unavailable.") }
        appendDiscussion(selected)
        selectedInboxMessageID = selected["id"].map { String(describing: $0) }
        if let reference = (row["payload"] as? [String: Any])?["reference"] as? [String: String] {
            notificationDiscussion = reference.merging(["message_id": String(describing: source)]) { _, new in new }
            UserDefaults.standard.set(notificationDiscussion, forKey: "notificationDiscussion")
        }
        focusedMessage = messages.last?.id
        UserDefaults.standard.removeObject(forKey: "notificationDiscussion")
    }
    private func showNotificationMessage() {
        guard let selection = notificationDiscussion, connected, !busy else { return }
        Task {
            do {
                let result = try await transport.reminderRequest("notification_message", selection)
                guard notificationDiscussion == selection, let row = result["message"] as? [String: Any] else { return }
                try await openInbox(row, requestID: UUID().uuidString)
            } catch { status = "I couldn’t open that message. Try it from the inbox." }
        }
    }
    private func appendDiscussion(_ row: [String: Any]) {
        guard (row["payload"] as? [String: Any])?["inbox_cancelled"] as? Bool != true, var message = ChatMessage.stored(row) else { return }
        if let id = message.databaseID, messages.contains(where: { $0.databaseID == id }) { return }
        message.at = parseDate(row["created_at"]) ?? Date()
        messages.append(message)
    }
    let alarms = NativeAlarms()
    private var syncingAlarms = false
    private var resyncAlarms = false
    func syncAlarms() {
        guard connected, UIApplication.shared.applicationState == .active else { return }
        guard !flushingReminders, (UserDefaults.standard.array(forKey: "reminderActions") ?? []).isEmpty else { return }
        if syncingAlarms { resyncAlarms = true; return }
        syncingAlarms = true
        Task {
            defer { syncingAlarms = false; if resyncAlarms { resyncAlarms = false; syncAlarms() } }
            do {
                let result = try await transport.reminderRequest("alarm_sync", [:])
                try await alarms.sync(result["alarms"] as? [[String: Any]] ?? []) { args in
                    _ = try await self.transport.reminderRequest("alarm_receipt", args)
                }
                alarms.problem = ""
            } catch { alarms.problem = "I couldn’t confirm the alarms on this phone. Tap to retry." }
            do {
                let locations = try await transport.reminderRequest("location_reminders", ["action":"sync"])
                await Places.shared.sync(locations["reminders"] as? [[String: Any]] ?? []) { args in
                    _ = try await self.transport.reminderRequest("location_reminders", args)
                }
            } catch { reminderStatus = "I couldn’t sync location reminders. I’ll retry when connected." }
        }
    }
    @Published var reminders: [ReminderItem] = []
    @Published var reminderStatus = ""
    @Published var plans: [PlanItem] = []
    @Published var calendar = CalendarSnapshot()
    @Published var openQuestions = 0
    @Published var memoryPending = 0
    @Published var memoryErrors = 0
    @Published var busy = false
    @Published var connected = false
    @Published var voice = false
    let meetings: MeetingLibrary
    let meetingCapture: MeetingCapture
    private var meetingUpdates: AnyCancellable?
    private var meetingClock: Task<Void, Never>?
    private var imageGeneration = 0
    @Published var pendingImages: [PendingImage] = []
    @Published var imageError = ""
    func imageRequest(_ args: [String: Any]) async throws -> [String: Any] { try await transport.clientRequest("image", args) }
    func imageURL(_ id: String) async throws -> URL { try await transport.imageURL(id) }
    @Published var showEmailDrafts = false
    var emailDraftID: String?
    func emailRequest(_ args: [String: Any]) async throws -> [String: Any] { try await transport.clientRequest("email", args) }
    @Published var connectionPrompt: ConnectionPrompt? = nil
    @Published var connections: [Connection] = []
    @Published var connectionError = ""
    @Published var tokenForm: String? = nil
    @Published private(set) var hostSpeaks = false
    @Published private(set) var voiceError: String?
    @Published var models: [ModelChoice] = []
    @Published var hostVoices: [ModelChoice] = []
    @Published var selectedModel = UserDefaults.standard.string(forKey: "assistantModel") ?? "" {
        didSet {
            UserDefaults.standard.set(selectedModel, forKey: "assistantModel")
            if selectedModel != oldValue { WatchBridge.shared.syncSettings() }
        }
    }
    private var spokenTurns: Set<String> = []
    private var playedChunks: Set<String> = []
    let liveVoice = LiveVoice()
    /// Words captured while a reply was still being interrupted; the voice bar joins them with the live transcript.
    var pendingSpeech: String? { voiceTurn.pending }
    private var voiceTurn = VoiceTurn()
    private var registeredPush: String?
    private var flushingReminders = false
    @Published var pendingReminderIDs: Set<String> = Set((UserDefaults.standard.array(forKey: "reminderActions") as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
    func registerPush(_ token: String) {
        guard connected, registeredPush != token else { return }
        Task {
            do {
                #if DEBUG
                let environment = "sandbox"
                #else
                let environment = "production"
                #endif
                _ = try await transport.reminderRequest("push_register", ["token":token,"environment":environment])
                registeredPush = token
            } catch { reminderStatus = "Notification connection needs a retry." }
        }
    }
    func reminderAction(_ item: ReminderItem, action: String) {
        guard !pendingReminderIDs.contains(item.id) else { return }
        pendingReminderIDs.insert(item.id)
        var pending = UserDefaults.standard.array(forKey: "reminderActions") as? [[String: Any]] ?? []
        var args: [String: Any] = ["id":item.id,"version":item.version,"action":action,"request_id":UUID().uuidString]
        if action == "snooze" { args["until"] = isoDate(Date().addingTimeInterval(3600)) }
        pending.append(args); UserDefaults.standard.set(pending, forKey: "reminderActions")
        flushReminderActions()
    }
    private func removeReminderAction(_ args: [String: Any]) {
        var latest = UserDefaults.standard.array(forKey: "reminderActions") as? [[String: Any]] ?? []
        if let index = latest.firstIndex(where: {
            if let id = args["request_id"] as? String { return $0["request_id"] as? String == id }
            return $0["id"] as? String == args["id"] as? String && $0["version"] as? Int == args["version"] as? Int && $0["action"] as? String == args["action"] as? String
        }) { latest.remove(at: index) }
        UserDefaults.standard.set(latest, forKey: "reminderActions")
        pendingReminderIDs = Set(latest.compactMap { $0["id"] as? String })
    }
    func flushReminderActions() {
        guard !flushingReminders else { return }
        flushingReminders = true
        Task {
            defer { flushingReminders = false; syncAlarms() }
            while let pending = UserDefaults.standard.array(forKey: "reminderActions") as? [[String: Any]], let args = pending.first {
                do {
                    let title = reminders.first(where: { $0.id == args["id"] as? String })?.title ?? "Reminder"
                    try await alarms.applyAction(args, title: title)
                    guard connected else { return }
                    let result = try await transport.reminderRequest("reminder_action", args)
                    reminders = (result["reminders"] as? [[String: Any]] ?? []).map(ReminderItem.init)
                    removeReminderAction(args)
                    reminderStatus = ""
                    syncAlarms()
                } catch let error as RelayError where error.code == "idempotency_conflict" {
                    removeReminderAction(args)
                    reminderStatus = "That reminder changed. Check it before updating it."
                } catch { reminderStatus = "Update saved on this phone; waiting to sync."; return }
            }
        }
    }
    func importPart(_ args: [String: Any]) async throws { try await transport.importPart(args) }
    func imports() async throws -> [[String: Any]] { try await transport.imports() }
    private let transport: Transport
    private var receiving: Task<Void, Never>?
    private var replyState = ReplyState()

    init(transport: Transport? = nil) {
        if let id = Account.shared.cacheID {
            cache = ChatCache(account: id)
            messages = cache!.read()
        }
        let library = MeetingLibrary()
        meetings = library; meetingCapture = MeetingCapture(library: library)
        let transport = transport ?? (ProcessInfo.processInfo.arguments.contains("--sample") ? MockTransport() : RelayTransport())
        self.transport = transport
        library.upload = { [weak self] args in
            guard let self, Account.shared.signedIn else { throw URLError(.notConnectedToInternet) }
            try await self.transport.importPart(args)
        }
        meetingUpdates = library.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        startMeetingClock()
        Notifications.shared?.onToken = { [weak self] token in self?.registerPush(token) }
        Notifications.shared?.onAction = { [weak self] in self?.loadNotificationDiscussion(); self?.flushReminderActions() }
        liveVoice.onSpeech = { [weak self] in self?.interruptForSpeech() }
        liveVoice.onUtterance = { [weak self] text in self?.sendVoice(text) }
        liveVoice.onError = { [weak self] text in self?.voice = false; self?.status = text }
        receiving = Task { [weak self] in
            for await event in transport.events {
                guard let self else { return }
                self.receive(event)
            }
        }
    }

    func connect(clear: Bool = false) {
        morningPause.cancel(); localMorningTurn = nil
        imageGeneration += 1
        if let id = Account.shared.cacheID, cache?.account != id {
            cache = ChatCache(account: id); messages = cache!.read()
        }
        if clear { clearNotificationDiscussion(); cache?.clear(); messages = [] }
        liveVoice.stop(); voice = false; voiceTurn = VoiceTurn()
        memoryStatus = ""; replyState.reset(messages: &messages); connectionPrompt = nil
        busy = true; status = "Connecting…"
        transport.connect(clear: clear)
    }

    private func receive(_ event: [String: Any]) {
        guard let type = event["type"] as? String else { return }
        let turn = event["turn_id"] as? String
        let text = event["text"] as? String ?? event["message"] as? String ?? ""
        switch type {
        case "images_saved":
            let ids = event["images"] as? [String] ?? []
            pendingImages.removeAll { ids.contains($0.id.uuidString.lowercased()) }
        case "image":
            if let image = event["image"] as? [String: Any], let id = image["id"] as? String {
                if let index = messages.indices.last, messages[index].role == "assistant" {
                    if !messages[index].images.contains(id) { messages[index].images.append(id) }
                } else { messages.append(ChatMessage(role: "assistant", text: event["caption"] as? String ?? "", images: [id])) }
            }
        case "email_draft":
            if let id = event["draft_id"] as? String {
                if let index = messages.indices.last, messages[index].role == "assistant" {
                    if !messages[index].emailDrafts.contains(id) { messages[index].emailDrafts.append(id) }
                } else { messages.append(ChatMessage(role: "assistant", text: "", emailDrafts: [id])) }
            }
        case "history":
            replyState.reset(messages: &messages)
            liveVoice.silencePlayback(); spokenTurns.removeAll(); playedChunks.removeAll()
            messages = (event["messages"] as? [[String: Any]] ?? []).compactMap { row in
                guard (row["payload"] as? [String: Any])?["proactive"] as? Bool != true, (row["payload"] as? [String: Any])?["inbox_cancelled"] as? Bool != true, var message = ChatMessage.stored(row) else { return nil }
                message.at = parseDate(row["created_at"]) ?? Date()
                return message
            }
        case "proactive": break
        case "inbox_cancelled":
            if let id = event["message_id"] as? String { messages.removeAll { $0.databaseID == id } }
        case "inbox_opened", "work_update":
            if let row = event["message"] as? [String: Any] { appendDiscussion(row) }
        case "ready":
            Task { @MainActor in
                await Task.yield()
                if let token = UserDefaults.standard.string(forKey: "pushToken") { registerPush(token) }
                loadNotificationDiscussion()
                flushReminderActions()
                syncAlarms()
            }
            connected = true; busy = false; status = "Connected"
            if let pending = voiceTurn.ready(), voice { submit(pending) }
        case "start":
            busy = true
            replyState.begin(turn, messages: &messages); status = "Thinking…"
        case "capabilities":
            hostSpeaks = event["speech"] as? Bool == true
            if hostSpeaks { voiceError = nil }
            if voice && !hostSpeaks {
                liveVoice.stop(); voice = false
                voiceError = "My usual voice is temporarily unavailable. You can still type."
            }
            models = (event["models"] as? [[String: Any]] ?? []).compactMap(ModelChoice.init)
            hostVoices = (event["voices"] as? [[String: Any]] ?? []).compactMap(ModelChoice.init)
            if !models.contains(where: { $0.id == selectedModel }) { selectedModel = "" }
        case "delta":
            guard replyState.update(text, turn: turn, replace: false, messages: &messages) else { return }
            status = "Replying…"
        case "morning_pause":
            if let turn { offerMorningContinuation(turn) }
        case "submitted":
            localMorningTurn = turn
            // Only turns this phone sent from voice mode are ever spoken aloud.
            if event["speech"] as? Bool == true, let turn {
                spokenTurns.insert(turn)
                if let id = event["client_message_id"] as? String, let row = UUID(uuidString: id) {
                    replyState.voiceInput = (turn, row)
                }
            }
        case "voice_ignored":
            replyState.ignoreVoice(turn, messages: &messages)
        case "speech":
            guard voice, !voiceTurn.interrupted, let turn = event["turn_id"] as? String, spokenTurns.contains(turn),
                  let link = event["url"] as? String, let url = URL(string: link) else { break }
            let key = turn + "/" + plain(event["seq"])
            if playedChunks.insert(key).inserted { liveVoice.play(url, text: text) }
        case "speech_end":
            if let turn = event["turn_id"] as? String, spokenTurns.remove(turn) != nil { liveVoice.finishReplyAudio() }
            if event["status"] as? String == "error" { status = "Speech didn’t come through; the text is here." }
        case "replace":
            _ = replyState.update(text, turn: turn, replace: true, messages: &messages)
        case "end":
            if let status = event["status"] as? String, status != "completed" { morningPause.cancel(); localMorningTurn = nil }
            guard replyState.end(turn, messages: &messages) else { return }
            saveCache(); transport.receivedReply()
        case "connection_resumed":
            if connectionPrompt?.action == event["action"] as? String { connectionPrompt = nil }
        case "connection_required":
            connectionPrompt = ConnectionPrompt(event: event)
        case "spotify_control":
            if ["play", "resume"].contains(event["action"] as? String ?? "") {
                liveVoice.stop(); voice = false; voiceTurn.discardPending()
            }
            status = "Controlling Spotify…"
        case "connections":
            connections = (event["providers"] as? [[String: Any]] ?? []).map(Connection.init)
        case "memory": memoryStatus = text
        case "alarms_changed": syncAlarms()
        case "map":
            attention = (event["attention"] as? [[String: Any]] ?? []).map(AttentionItem.init)
            reminders = (event["reminders"] as? [[String: Any]] ?? []).map(ReminderItem.init)
            calendar = CalendarSnapshot(event["calendar"] as? [String: Any] ?? [:])
            plans = (event["plans"] as? [[String: Any]] ?? []).map(PlanItem.init)
            openQuestions = (event["questions"] as? NSNumber)?.intValue ?? 0
            memoryPending = (event["pending"] as? NSNumber)?.intValue ?? 0
            memoryErrors = (event["errors"] as? NSNumber)?.intValue ?? 0
        case "status": status = text.replacingOccurrences(of: "_", with: " ")
        case "error":
            guard turn == nil || replyState.accepts(turn) else { return }
            morningPause.cancel(); localMorningTurn = nil
            replyState.end(turn, messages: &messages)
            busy = false; status = text; voice = false; liveVoice.stop(); voiceTurn = VoiceTurn()
            if let unsent = event["unsent"] as? String {
                if messages.last?.role == "user" && messages.last?.text == unsent { messages.removeLast() }
                if draft.isEmpty { draft = unsent }
            }
        default: break
        }
    }

    private func startMeetingClock() {
        meetingClock = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard let self else { return }
                ticks += 1
                self.meetings.checkpoint(queue: ticks % 9 == 0 || !self.meetingCapture.active)
                await self.meetings.sync()
            }
        }
    }

    func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard connected, !busy, !text.isEmpty || !pendingImages.isEmpty else { return }
        if pendingImages.isEmpty { draft = ""; submit(text, speak: false); return }
        let photos = pendingImages
        let generation = imageGeneration
        busy = true; imageError = ""; status = "Uploading images…"
        Task {
            do {
                var ids: [String] = []
                for image in photos {
                    let result = try await imageRequest(image.upload)
                    guard let id = result["id"] as? String else { throw ImageError.invalid }
                    ids.append(id)
                }
                guard connected, generation == imageGeneration else { throw ImageError.invalid }
                let content = text.isEmpty ? "Please look at these images." : text
                draft = ""
                messages.append(ChatMessage(role: "user", text: content, images: ids))
                transport.setMeetingContext(meetings.context)
                transport.sendImages(content, id: UUID(), model: selectedModel.isEmpty ? nil : selectedModel, images: ids)
            } catch { if generation == imageGeneration { imageError = error.localizedDescription; busy = false } }
        }
    }

    private func submit(_ text: String, speak: Bool = true, mode: String = "talk") {
        morningPause.cancel(); localMorningTurn = nil
        replyState.reset(messages: &messages)
        liveVoice.silencePlayback()
        spokenTurns.removeAll(); playedChunks.removeAll()
        if speak && voice { liveVoice.prepareReply() }
        selectedInboxMessageID = nil
        let row = ChatMessage(role: "user", text: text)
        if mode == "talk" { messages.append(row) }
        busy = true
        transport.setMeetingContext(mode == "talk" ? meetings.context : nil)
        transport.send(text, id: row.id, speech: speak && voice && hostSpeaks, model: selectedModel.isEmpty ? nil : selectedModel, mode: mode, notification: notificationDiscussion.map { $0.filter { ["kind", "id", "message_id"].contains($0.key) } })
        clearNotificationDiscussion()
    }

    func startMorning() {
        guard connected, !busy else { return }
        submit("", mode: "morning")
    }

    func startReview() {
        guard connected, !busy else { return }
        submit("", mode: "review")
    }

    private func interruptForSpeech() {
        guard !liveVoice.muted else { return }
        morningPause.cancel(); localMorningTurn = nil
        liveVoice.silencePlayback(); liveVoice.userBeganSpeaking()
        spokenTurns.removeAll(); playedChunks.removeAll()
        voiceTurn.pausePlayback(busy: busy)
        status = "Listening…"
    }

    private func sendVoice(_ text: String) {
        guard voice, connected else { return }
        if busy {
            objectWillChange.send(); voiceTurn.queue(text); interruptForSpeech()
            if voiceTurn.interrupt(busy: busy) { transport.stop() }
        } else {
            submit(text)
        }
    }

    func stop() {
        imageGeneration += 1
        endVoice()
        if voiceTurn.interrupt(busy: busy) || hostSpeaks { transport.stop() }
    }

    func endVoice() {
        morningPause.cancel(); localMorningTurn = nil
        liveVoice.stop(); voice = false; voiceTurn.discardPending()
        spokenTurns.removeAll(); playedChunks.removeAll()
        transport.foreground(inFront)
    }

    private let morningPause = MorningPause()
    private var localMorningTurn: String?

    private func offerMorningContinuation(_ turn: String) {
        guard turn == localMorningTurn, inFront else { return }
        morningPause.arm(delay: voice ? .seconds(6) : .seconds(20), state: { [weak self] in
            guard let self, self.localMorningTurn == turn, self.inFront, self.connected,
                  self.draft.isEmpty, self.pendingImages.isEmpty, self.connectionPrompt == nil,
                  self.notificationDiscussion == nil, !self.showInbox, !self.meetingCapture.recording,
                  UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow })
                    .allSatisfy({ $0.rootViewController?.presentedViewController == nil }) else { return .left }
            if self.busy || self.voice && !self.liveVoice.readyForMorningPause { return .waiting }
            return .quiet
        }, advance: { [weak self] in
            guard let self else { return }
            self.localMorningTurn = nil
            self.transport.continueMorning(after: turn, speech: self.voice && self.hostSpeaks)
        })
    }

    private var inFront = true

    /// A voice conversation keeps the stream alive with the screen off; otherwise the phone rests in the background.
    func foreground(_ active: Bool) {
        if active { syncAlarms(); loadNotificationDiscussion(); Notifications.shared?.clearChatReplies() }
        if !active { morningPause.cancel(); localMorningTurn = nil; saveCache() }
        inFront = active
        transport.foreground(active || voice)
    }

    func refreshConnections() {
        Task {
            do { connections = try await transport.connections().map(Connection.init); connectionError = "" }
            catch { connectionError = error.localizedDescription }
        }
    }

    /// Connect through the method declared by the integration catalog.
    func connectService() {
        guard var prompt = connectionPrompt, prompt.phase != .connecting else { return }
        guard IntegrationCatalog.find(prompt.provider) != nil else { finish(.failed("This service does not have an integration yet.")); return }
        prompt.phase = .connecting; connectionPrompt = prompt
        Task {
            do {
                connections = try await transport.connections().map(Connection.init)
                guard connectionPrompt?.id == prompt.id else { return }
                if connections.first(where: { $0.id == prompt.provider })?.configured == false {
                    finish(.failed("I can’t open \(Service.name(prompt.provider)) sign-in yet. The app’s developer registration still needs to be completed."), id: prompt.id)
                    return
                }
                if Service.usesToken(prompt.provider) {
                    tokenForm = prompt.provider
                    finish(.needed, id: prompt.id)
                    return
                }
                try await authorize(provider: prompt.provider, grant: prompt.grant, promptID: prompt.id)
            } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                finish(.failed("Sign-in was cancelled. You can try again."), id: prompt.id)
            } catch {
                finish(.failed(error.localizedDescription), id: prompt.id)
            }
        }
    }

    /// The host's authorization for one grant: open its sheet, then confirm with the host, never from the callback alone.
    func authorize(provider: String, grant: String?, promptID: UUID? = nil) async throws {
        let started = try await transport.startConnection(provider: provider, grant: grant)
        if let promptID, connectionPrompt?.id != promptID { return }
        if let url = started.url {
            _ = try await WebAuth.shared.run(url, preferApp: IntegrationCatalog.find(provider)?.webOnly != true)
        }
        var state = try await transport.connectionState(intent: started.intent)
        var waited = 0
        while ["pending", "processing"].contains(state.state) && waited < 30 {
            try await Task.sleep(for: .seconds(1)); waited += 1
            state = try await transport.connectionState(intent: started.intent)
        }
        guard state.state == "connected" else { throw ConnectionFailure(state.error ?? "The connection wasn’t completed.") }
        if let prompt = connectionPrompt, (promptID == nil || prompt.id == promptID), prompt.provider == provider,
           prompt.grant == grant || (grant == "calendar_write" && prompt.grant == "calendar") {
            connectionPrompt = nil
        }
        refreshConnections()
    }

    func submitToken(provider: String, token: String) async -> String? {
        do {
            _ = try await transport.connectToken(provider: provider, token: token)
            tokenForm = nil
            if connectionPrompt?.provider == provider { connectionPrompt = nil }
            refreshConnections()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func disconnect(_ provider: String, grant: String? = nil) {
        Task { try? await transport.removeConnection(provider: provider, grant: grant); refreshConnections() }
    }

    private func finish(_ phase: ConnectionPrompt.Phase, id: UUID? = nil) {
        guard var prompt = connectionPrompt, id == nil || prompt.id == id else { return }
        prompt.phase = phase
        connectionPrompt = prompt
    }

    func toggleVoice() {
        guard !meetingCapture.active else { status = "Meeting recording is using the microphone. You can still type."; return }
        if voice { endVoice(); return }
        guard hostSpeaks else { voiceError = "My usual voice is temporarily unavailable. You can still type."; return }
        voiceError = nil
        voice = true
        transport.foreground(true)
        liveVoice.start()
    }

    func prepareMeeting() { voice = false; liveVoice.stop() }

    func toggleMute() { liveVoice.setMuted(!liveVoice.muted) }
}

struct ConnectionFailure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

struct ModelChoice: Identifiable {
    let id: String
    let name: String
    init?(_ row: [String: Any]) {
        guard let id = row["id"] as? String, let name = row["name"] as? String else { return nil }
        self.id = id; self.name = name
    }
}

struct AttentionItem: Identifiable {
    let id, title, detail: String
    init(_ row: [String: Any]) {
        id = row["id"] as? String ?? ""
        title = row["title"] as? String ?? ""
        detail = row["detail"] as? String ?? ""
    }
}
