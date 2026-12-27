import SwiftUI
import Darwin

enum AssistantIdentity {
    static let name: String = {
        guard let url = Bundle.main.url(forResource: "identity", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let identity = try? JSONDecoder().decode(Identity.self, from: data) else {
            return "Assistant"
        }
        return identity.name
    }()
    private struct Identity: Decodable { let name: String }
}

func inlineMarkdown(_ text: String) -> AttributedString {
    (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
}

func dayLabel(_ date: Date) -> String {
    let calendar = Calendar.current
    if calendar.isDateInToday(date) { return "Today" }
    if calendar.isDateInYesterday(date) { return "Yesterday" }
    let format: Date.FormatStyle = calendar.isDate(date, equalTo: Date(), toGranularity: .year)
        ? .dateTime.weekday(.wide).month(.abbreviated).day() : .dateTime.month(.abbreviated).day().year()
    return date.formatted(format)
}

struct ThinkingDots: View {
    @State private var on = false
    let color: Color
    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<3) { i in
                Rectangle().fill(color).frame(width: 6, height: 6)
                    .opacity(on ? 1 : 0.2)
                    .animation(.easeInOut(duration: 0.7).repeatForever().delay(Double(i) * 0.18), value: on)
            }
        }.padding(.vertical, 8).onAppear { on = true }
    }
}

struct DayMarker: View {
    let date: Date
    let palette: Palette
    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(palette.line).frame(height: 1)
            Text(dayLabel(date)).font(.caption).foregroundStyle(palette.muted).fixedSize()
            Rectangle().fill(palette.line).frame(height: 1)
        }.padding(.vertical, 4)
    }
}

struct MessageRow: View {
    var onReply: (() -> Void)? = nil
    let message: ChatMessage
    let palette: Palette
    @State private var hovering = false
    var body: some View {
        if message.role == "user" {
            HStack(alignment: .top) {
                Spacer(minLength: 80)
                Text(inlineMarkdown(message.text))
                    .font(.body).lineSpacing(3).foregroundStyle(palette.ink)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(palette.bubble, in: RoundedRectangle(cornerRadius: 14))
            }
        } else {
            HStack(alignment: .top, spacing: 12) {
                Mark(palette: palette).frame(width: 24, height: 24).padding(.top, 4).help(AssistantIdentity.name)
                VStack(alignment: .leading, spacing: 4) {
                if message.text.isEmpty && message.images.isEmpty && message.emailDrafts.isEmpty {
                    ThinkingDots(color: palette.accent)
                } else {
                    Text(inlineMarkdown(message.text))
                        .font(.system(size: 15)).lineSpacing(5).foregroundStyle(palette.ink)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 6) {
                    if message.reference != nil { Button("Reply") { onReply?() }.buttonStyle(.borderless) }
                    Text(message.at.formatted(.dateTime.hour().minute())).font(.caption).foregroundStyle(palette.muted)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(message.text, forType: .string)
                    } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless).controlSize(.small).help("Copy").accessibilityLabel("Copy message")
                }.opacity(hovering && !message.text.isEmpty ? 1 : 0)
                }
            }.padding(.trailing, 24)
            .onHover { hovering = $0 }
        }
    }
}

struct Composer: View {
    @ObservedObject var chat: Chat
    let palette: Palette
    @State private var focused = false
    private var hasDraft: Bool {
        !chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chat.pendingImages.isEmpty
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let notice = chat.composerNotice {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: chat.networkAvailable ? "exclamationmark.circle" : "wifi.slash")
                    Text(notice).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if chat.networkAvailable && !chat.connected && !chat.busy {
                        Button("Reconnect") { chat.connect() }.buttonStyle(.borderless)
                    }
                }
                .font(.callout).foregroundStyle(palette.ink)
                .padding(10).background(palette.surface, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityElement(children: .contain)
            }
            VStack(alignment: .leading, spacing: 8) {
                PendingImageStrip(images: $chat.pendingImages, error: chat.imageError)
                Text(chat.draft.isEmpty ? " " : chat.draft + " ")
                    .font(.system(size: 16)).lineSpacing(4).lineLimit(1...8)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).hidden()
                    .overlay {
                        ComposerInput(text: $chat.draft, focused: $focused, images: $chat.pendingImages,
                                      error: $chat.imageError, placeholder: "Message \(AssistantIdentity.name)…",
                                      ink: palette.ink, muted: palette.muted, accent: palette.accent)
                    }
                    .padding(.top, 2)
                HStack(spacing: 12) {
                    ImageAttachmentPicker(images: $chat.pendingImages, error: $chat.imageError).disabled(chat.busy)
                    Spacer()
                    if !chat.voice && (hasDraft || chat.busy) {
                        Button { chat.toggleVoice() } label: { Image(systemName: "waveform").frame(width: 32, height: 32) }
                            .buttonStyle(.plain).disabled(!chat.connected).help("Start voice conversation")
                    }
                    if chat.busy || hasDraft || chat.voice {
                        actionButton(chat.busy ? "stop.fill" : "arrow.up",
                                     label: chat.busy ? "Stop reply" : "Send message") {
                            if chat.busy { chat.stop() } else { chat.send() }
                        }
                        .disabled(!chat.connected || (!chat.busy && !hasDraft))
                        .keyboardShortcut(.return, modifiers: .command)
                    } else {
                        actionButton("waveform", label: "Start voice conversation") { chat.toggleVoice() }
                            .disabled(!chat.connected)
                    }
                }
            }
            .padding(16)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(focused ? palette.accent.opacity(0.5) : palette.line, lineWidth: 1))
        }
        .onAppear { focused = true }
        .onChange(of: chat.connected) { if $0 { focused = true } }
    }

    private func actionButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.body.weight(.semibold))
                .foregroundStyle(palette.background).frame(width: 34, height: 34)
                .background(palette.ink, in: Circle())
        }.buttonStyle(.plain).accessibilityLabel(label).help(label)
    }
}

struct DayPanel: View {
    @ObservedObject var chat: Chat
    let palette: Palette
    private var state: String {
        if chat.memoryErrors > 0 { return "Memory paused" }
        if chat.memoryPending > 0 { return "Remembering" }
        return "Memory up to date"
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                DaySchedule(payload: chat.calendar, ink: palette.ink, muted: palette.muted, accent: palette.accent)
                Divider()
                PlanNotes(plans: chat.plans, canReview: chat.connected && !chat.busy && chat.draft.isEmpty) {
                    chat.startReview()
                }
                HStack(spacing: 6) {
                    Circle().fill(chat.memoryErrors > 0 ? Color.orange : chat.memoryPending > 0 ? palette.accent : palette.muted).frame(width: 6, height: 6)
                    Text(state).font(.caption).foregroundStyle(palette.muted)
                }.padding(.top, 16)
                CornerGrowth(palette: palette, thinking: chat.busy)
                .frame(width: 100, height: 100).frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.surface.opacity(0.55))
    }
}

struct ChatConnectionPrompt: View {
    @ObservedObject var chat: Chat
    private var ready: Bool { chat.connectionPromptSatisfied }
    private var provider: String? {
        let value = (chat.connectionPrompt ?? "").replacingOccurrences(of: "_connect", with: "")
        return ServiceSetup.entries[value] == nil ? nil : value
    }
    private var title: String {
        if let provider, let setup = ServiceSetup.entries[provider] { return "Connect " + setup.name }
        let action = chat.connectionPrompt ?? ""
        if let provider = IntegrationCatalog.provider(for: action) {
            return "Connect " + IntegrationCatalog.name(provider, grant: IntegrationCatalog.grant(for: action))
        }
        return "Connection unavailable"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(ready ? "Connected" : title, systemImage: "link").font(.headline)
                Spacer()
                Button { chat.connectionPrompt = nil } label: { Image(systemName: "xmark") }.help("Dismiss connection")
            }
            Text(ready ? "You can pick up where you left off." : "Connect this account to give me access to its private content.").font(.callout).foregroundStyle(.secondary)
            if chat.googleConnecting {
                HStack { ProgressView().controlSize(.small); Text(provider == nil ? "Finish in your browser…" : "Checking connection…") }
            } else if let provider {
                ServiceConnectionForm(chat: chat, provider: provider)
            } else {
                Button(title) {
                    chat.connectGoogle(chat.connectionPrompt ?? "google_connect")
                }
                    .buttonStyle(.borderedProminent)
            }
            if !chat.connectionError.isEmpty { Text(chat.connectionError).font(.caption).foregroundStyle(.secondary) }
        }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 14))
    }
}

struct ServiceSetup {
    let name: String
    let url: String
    let instructions: String
    static let entries = Dictionary(uniqueKeysWithValues: IntegrationCatalog.accounts.map {
        ($0.id, ServiceSetup(name: $0.name, url: $0.setupURL, instructions: $0.instructions))
    })
}

struct ServiceConnectionForm: View {
    @ObservedObject var chat: Chat
    let provider: String
    @State private var token = ""
    var body: some View {
        if chat.serviceConfigured[provider] == nil {
            ProgressView("Checking sign-in availability…").controlSize(.small)
        } else if chat.serviceConfigured[provider] == false {
            Text("I can’t open \(ServiceSetup.entries[provider]?.name ?? provider) sign-in yet. The app’s developer registration needs to be completed first. There’s nothing to approve in your browser.").font(.callout).foregroundStyle(.secondary)
        } else if let definition = IntegrationCatalog.find(provider), (definition.localAuth ?? definition.auth) != "token" {
            Button("Sign in to \(ServiceSetup.entries[provider]?.name ?? provider)") { chat.connectService(provider) }.buttonStyle(.borderedProminent).disabled(chat.googleConnecting)
        } else if let setup = ServiceSetup.entries[provider] {
            VStack(alignment: .leading, spacing: 8) {
                Text(setup.instructions).font(.callout).foregroundStyle(.secondary)
                Link("Open " + setup.name, destination: URL(string: setup.url)!)
                SecureField("Access token", text: $token).textFieldStyle(.roundedBorder)
                Text("Stored in this Mac’s Keychain. Never sent to the chat.").font(.caption).foregroundStyle(.secondary)
                Button("Connect " + setup.name) {
                    chat.connectService(provider, token: token)
                    token = ""
                }.disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || chat.googleConnecting)
                    .buttonStyle(.borderedProminent)
            }.onDisappear { token = "" }
        }
    }
}

struct ConnectionsView: View {
    @ObservedObject var chat: Chat
    @State private var serviceSetup: String? = nil
    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 20) {
            Text("Connections").font(.title2.weight(.semibold))
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "cloud.sun").font(.title2)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Weather").font(.headline)
                    Text("Available automatically. No account needed.").font(.callout).foregroundStyle(.secondary)
                    Link("Forecasts by Open-Meteo", destination: URL(string: "https://open-meteo.com/")!).font(.caption)
                }
            }
            Divider()
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "calendar").font(.title2)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Google").font(.headline)
                    Text("Read your calendar and recent email to help plan your day.").font(.callout).foregroundStyle(.secondary)
                    if chat.googleConnecting {
                        HStack { ProgressView().controlSize(.small); Text("Finish connecting in your browser…").font(.callout) }
                    } else if chat.googleConnected {
                        Text("Connected").foregroundStyle(.green)
                        if !chat.googleCalendarWrite {
                            Button("Enable calendar editing") { chat.connectGoogle() }.buttonStyle(.borderedProminent)
                        }
                        Button("Disconnect this device") { chat.disconnectGoogle() }
                    } else if chat.googleConfigured {
                        Button("Connect Google") { chat.connectGoogle() }.buttonStyle(.borderedProminent)
                    } else {
                        Text("Google sign-in isn’t available in this build yet.").font(.callout).foregroundStyle(.secondary)
                    }
                    Text("I can add calendar events when you ask. I can read your email, but I can’t send it.").font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            ForEach(IntegrationCatalog.googleGrants.filter { $0.slot != "google_connect" }) { grant in
                let action = grant.action
                let title = grant.name
                let detail = grant.description
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(title).font(.headline)
                        Spacer()
                        if chat.googleCapabilities[action] == true {
                            Button("Disconnect") { chat.disconnectGoogle(action) }
                        } else {
                            Button("Connect") { chat.connectGoogle(action) }
                        }
                    }
                    Text(detail + " · Read only").font(.caption).foregroundStyle(.secondary)
                }.disabled(chat.googleConnecting || !chat.googleConfigured)
            }
            Divider()
            ForEach(IntegrationCatalog.accounts.map(\.id), id: \.self) { provider in
                HStack {
                    Text(ServiceSetup.entries[provider]!.name).font(.headline)
                    Spacer()
                    if chat.serviceConnections[provider] == true {
                        if provider == "plaid" { Button("Add bank") { chat.connectService(provider) } }
                        Button("Disconnect") { chat.disconnectService(provider) }
                    } else {
                        Button("Connect") { serviceSetup = serviceSetup == provider ? nil : provider }
                    }
                }.disabled(chat.googleConnecting)
                if serviceSetup == provider && chat.serviceConnections[provider] != true {
                    ServiceConnectionForm(chat: chat, provider: provider)
                }
            }
            if !chat.connectionError.isEmpty { Text(chat.connectionError).font(.callout).foregroundStyle(.secondary) }
        }.padding(22).frame(width: 380)
        }.frame(maxHeight: 650).onAppear { chat.refreshConnections() }
    }
}

struct SettingsPopover: View {
    @ObservedObject var chat: Chat
    var body: some View {
        Form {
            AppearancePicker()
            Picker("Model", selection: $chat.runtime) {
                Text("Claude").tag("claude-agent-sdk")
                Text("ChatGPT").tag("codex")
            }.pickerStyle(.segmented).disabled(chat.busy || chat.voice)
            Toggle("Use the test memory", isOn: $chat.test).disabled(chat.busy || chat.voice || chat.meetingCapture.active)
            Text("Changing either reconnects. The conversation continues either way.").font(.caption).foregroundStyle(.secondary)
        }.formStyle(.grouped).frame(width: 300).padding(4)
    }
}

@MainActor struct VoiceConversation: View {
    @ObservedObject var chat: Chat
    let palette: Palette
    private var title: String {
        if !chat.liveVoice.active { return chat.liveVoice.startupMessage }
        if !chat.spokenDraft.isEmpty { return "Listening" }
        if chat.liveVoice.speaking { return "Speaking" }
        return chat.busy ? "Thinking" : "Listening"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Mark(palette: palette, thinking: chat.busy || chat.liveVoice.speaking)
                    .frame(width: 26, height: 26)
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                Button { chat.endVoice() } label: { Image(systemName: "xmark").frame(width: 28, height: 28) }
                    .buttonStyle(.plain).accessibilityLabel("End voice conversation").help("End voice conversation")
            }
            if !chat.spokenDraft.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(chat.spokenDraft).font(.body).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Color.clear.frame(height: 1).id("live-words")
                        }
                    }.frame(maxHeight: 76)
                    .onChange(of: chat.spokenDraft) { _ in proxy.scrollTo("live-words", anchor: .bottom) }
                }.accessibilityLabel("Live transcript")
            }
        }.foregroundStyle(palette.ink).padding(.horizontal, 14).padding(.vertical, 8)
    }
}

@MainActor struct ConversationView: View {
    @ObservedObject private var focusTimer = Pomodoro.shared
    @StateObject private var chat = Chat()
    @ObservedObject private var browser = WebsiteBrowser.shared
    @State private var showMemory = true
    @State private var showSettings = false
    @State private var showConnections = false
    @State private var showImport = false
    @State private var showMeetings = false
    @State private var showMoney = false
    private let palette = Palette()
    private let column: CGFloat = 680

    var body: some View {
        HSplitView {
            conversation.frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
            if showMemory {
                DayPanel(chat: chat, palette: palette).frame(minWidth: 220, idealWidth: 260, maxWidth: 340, maxHeight: .infinity)
            }
        }
        .background(palette.background)
        .frame(minWidth: 860, minHeight: 580)
        .navigationTitle(AssistantIdentity.name)
        .task {
            while !Task.isCancelled {
                if NSApplication.shared.isActive && !showSettings && !showConnections && !showImport && !chat.showInbox { await chat.receiveWorkUpdates() }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                HStack(spacing: 8) {
                    Mark(palette: palette).frame(width: 22, height: 22)
                    Text(Date().formatted(.dateTime.weekday(.wide).month(.abbreviated).day())).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button { chat.showInbox = true } label: { Label("Inbox", systemImage: "tray") }
                    .help("Open inbox")
                Menu {
                    Button("Connections", systemImage: "link") { showConnections = true }
                    Button("Money", systemImage: "creditcard") { showMoney = true }
                    Button("Focus timer", systemImage: "timer") { focusTimer.refresh(); focusTimer.presented = true }
                    Button("Recordings", systemImage: "waveform") { showMeetings = true }
                    Button("Import context", systemImage: "tray.and.arrow.down") { showImport = true }
                    Divider()
                    Button("Clear chat", systemImage: "eraser") { chat.draft = ""; chat.connect(clear: true) }
                        .disabled(!chat.connected || chat.busy)
                    Button("Settings", systemImage: "gearshape") { showSettings = true }
                } label: {
                    Label("More options", systemImage: "ellipsis.circle")
                }
                .popover(isPresented: $showSettings) { SettingsPopover(chat: chat) }
                .popover(isPresented: $showConnections) { ConnectionsView(chat: chat) }
                Button { withAnimation(.easeInOut(duration: 0.2)) { showMemory.toggle() } } label: { Label("Calendar", systemImage: "calendar") }
                    .help(showMemory ? "Hide the day" : "Show the day")
            }
        }
        .toolbarBackground(palette.background, for: .windowToolbar)
        .sheet(item: $browser.review) { BrowserReviewView(browser: browser, request: $0) }
        .sheet(isPresented: $chat.showInbox) { MessageInbox(palette: palette, request: chat.inboxRequest, open: chat.openInbox).frame(minWidth: 480, minHeight: 500) }
        .sheet(isPresented: $chat.showEmailDrafts) { EmailDraftsView(initialID: chat.emailDraftID, request: chat.emailRequest).frame(minWidth: 540, minHeight: 580) }
        .sheet(isPresented: $showImport) { ContextImportView(upload: chat.importPart, refresh: chat.imports, runtime: chat.runtime) }
        .sheet(isPresented: $showMoney) { MoneyView(palette: palette, load: chat.moneyRequest) }
        .sheet(isPresented: $focusTimer.presented) { PomodoroView(timer: focusTimer, palette: palette) }
        .sheet(isPresented: $showMeetings) { MeetingView(library: chat.meetings, capture: chat.meetingCapture, runtime: chat.runtime) }
        .onAppear {
            chat.liveVoice.prepare()
            if !chat.connected && !chat.busy { chat.connect() }
        }
        .onChange(of: chat.runtime) { _ in chat.connect() }
        .onChange(of: chat.test) { _ in chat.connect() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if chat.voice { chat.endVoice() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { _ in
            if chat.voice { chat.endVoice() }
        }
        .onDisappear { chat.disconnect() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            chat.disconnect(immediately: true)
        }
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            ChatScrollView(latestInput: chat.messages.last(where: { $0.role == "user" })?.id,
                           focusedMessage: chat.focusedMessage) {
                    VStack(alignment: .leading, spacing: 22) {
                        if chat.messages.isEmpty {
                            ChatWelcome(palette: palette)
                        }
                        ForEach(Array(chat.messages.enumerated()), id: \.element.id) { index, message in
                            if index == 0 || !Calendar.current.isDate(chat.messages[index - 1].at, inSameDayAs: message.at) {
                                DayMarker(date: message.at, palette: palette)
                            }
                            MessageRow(onReply: { chat.reply(to: message) }, message: message, palette: palette)
                                .padding(8).overlay(RoundedRectangle(cornerRadius: 8).stroke(message.id == chat.focusedMessage ? palette.accent : .clear, lineWidth: 1))
                            .overlay(alignment: .topTrailing) {
                                if message.databaseID != nil && message.databaseID == chat.selectedInboxMessageID {
                                    Button { chat.cancelInboxReply() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(palette.muted).padding(4).background(palette.background, in: Circle()) }
                                        .buttonStyle(.plain).disabled(chat.busy).accessibilityLabel("Cancel notification reply")
                                }
                            }.id(message.id)
                        MessageImages(ids: message.images, load: chat.imageURL)
                        ForEach(message.emailDrafts, id: \.self) { id in
                            EmailDraftPreview(id: id, request: chat.emailRequest) {
                                chat.emailDraftID = id; chat.showEmailDrafts = true
                            }.tint(palette.accent)
                        }
                        }
                        if chat.connectionPrompt != nil { ChatConnectionPrompt(chat: chat) }
                    }.padding(.horizontal, 32).padding(.top, 16).padding(.bottom, 14)
                        .frame(maxWidth: column).frame(maxWidth: .infinity)
            }
            BrowserTaskBar(browser: browser)
            PomodoroButton(timer: focusTimer, accent: palette.accent).frame(maxWidth: column).padding(.horizontal, 32)
            MeetingBanner(library: chat.meetings, capture: chat.meetingCapture) { showMeetings = true }
                .frame(maxWidth: column).padding(.horizontal, 32).padding(.bottom, 8)
            if chat.voice {
                VoiceConversation(chat: chat, palette: palette).frame(maxWidth: column)
                    .padding(.horizontal, 32)
            }
            Composer(chat: chat, palette: palette)
                .frame(maxWidth: column).frame(maxWidth: .infinity)
                .padding(.horizontal, 32).padding(.bottom, 16)
        }
    }
}

@main struct PersonalAssistantApp: App {
    @AppStorage(AppAppearance.key) private var appearance = AppAppearance.system
    init() { signal(SIGPIPE, SIG_IGN) }
    var body: some Scene {
        WindowGroup { ConversationView().preferredColorScheme(appearance.colorScheme) }
    }
}
