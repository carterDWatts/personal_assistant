import SwiftUI
import AVFoundation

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
        Text(dayLabel(date))
            .font(.caption.weight(.medium)).foregroundStyle(palette.muted)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
    }
}

struct MessageRow: View, Equatable {
    var onReply: (() -> Void)? = nil
    let message: ChatMessage
    let palette: Palette
    static func == (a: MessageRow, b: MessageRow) -> Bool { a.message.id == b.message.id && a.message.text == b.message.text && a.message.pending == b.message.pending }
    var body: some View {
        if message.role == "user" {
            HStack(alignment: .top) {
                Spacer(minLength: 56)
                Text(inlineMarkdown(message.text))
                    .font(.body).lineSpacing(3).foregroundStyle(palette.ink)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(palette.bubble, in: RoundedRectangle(cornerRadius: 14))
                    .contextMenu {
                            Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = message.text }
                            if message.reference != nil { Button("Reply", systemImage: "arrowshape.turn.up.left") { onReply?() } }
                        }
            }
        } else {
            Group {
                if message.pending && message.text.isEmpty {
                    ThinkingDots(color: palette.accent).padding(.leading, 32)
                } else {
                    AssistantReply(text: message.text, palette: palette)
                        .foregroundStyle(palette.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contextMenu {
                            Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = message.text }
                            if message.reference != nil { Button("Reply", systemImage: "arrowshape.turn.up.left") { onReply?() } }
                        }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .topLeading) {
                Mark(palette: palette).frame(width: 22, height: 22).padding(.top, 2)
            }
        }
    }
}

struct Composer: View {
    @ObservedObject var chat: Chat
    let palette: Palette
    @FocusState private var focused: Bool
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.dynamicTypeSize) private var typeSize

    private var hasDraft: Bool {
        !chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chat.pendingImages.isEmpty
    }
    private var modelName: String {
        chat.models.first(where: { $0.id == chat.selectedModel })?.name ?? "Model"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !chat.pendingImages.isEmpty || !chat.imageError.isEmpty {
                PendingImageStrip(images: $chat.pendingImages, error: chat.imageError,
                                  thumbnailSize: heightClass == .compact ? 60 : 96)
                    .disabled(chat.busy)
                    .padding(.horizontal, 5).padding(.top, 4).padding(.bottom, 5)
            }
            TextField("Message \(AssistantIdentity.name)…", text: $chat.draft, axis: .vertical)
                .font(.body).foregroundStyle(palette.ink)
                .lineLimit(1...(heightClass == .compact ? 3 : typeSize.isAccessibilitySize ? 5 : 9))
                .fixedSize(horizontal: false, vertical: true)
                .textFieldStyle(.plain).focused($focused)
                .accessibilityLabel("Message").accessibilityIdentifier("chat-composer-input")
                .padding(.horizontal, 14).padding(.vertical, 8)
            HStack(spacing: 4) {
                ImageAttachmentPicker(images: $chat.pendingImages, error: $chat.imageError).disabled(chat.busy)
                Menu {
                    Picker("Model", selection: $chat.selectedModel) {
                        Text("Host default").tag("")
                        ForEach(chat.models) { Text($0.name).tag($0.id) }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(modelName).lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2)
                    }.font(.footnote.weight(.medium)).foregroundStyle(palette.muted)
                        .frame(minHeight: 44)
                }
                .disabled(chat.busy || chat.models.isEmpty).accessibilityLabel("Choose model")
                Spacer()
                if !chat.voice && (hasDraft || chat.busy) {
                    Button { focused = false; chat.toggleVoice() } label: {
                        Image(systemName: "waveform").frame(width: 44, height: 44)
                    }.disabled(!chat.connected).accessibilityLabel("Talk instead of typing")
                }
                if chat.busy {
                    primaryButton("Stop reply", icon: "stop.fill") { chat.stop() }
                } else if hasDraft || chat.voice {
                    primaryButton("Send message", icon: "arrow.up") { focused = false; chat.send() }
                        .disabled(!chat.connected || !hasDraft)
                } else {
                    primaryButton("Talk instead of typing", icon: "waveform") { focused = false; chat.toggleVoice() }
                        .disabled(!chat.connected)
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 4)
        }
        .padding(5)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(palette.line, lineWidth: 0.5))
    }

    private func primaryButton(_ label: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.body.weight(.semibold))
                .foregroundStyle(palette.background).frame(width: 34, height: 34)
                .background(palette.ink, in: Circle()).frame(width: 44, height: 44)
        }.accessibilityLabel(label)
    }
}

/// Voice lives in the same conversation: words build here, land as bubbles, and replies stream above.
struct VoiceBar: View {
    @ObservedObject var chat: Chat
    @ObservedObject var voice: LiveVoice
    let palette: Palette
    @Binding var typing: Bool
    private var title: String {
        if voice.speaking { return "Speaking" }
        if chat.busy { return "Thinking" }
        if voice.muted { return "Muted" }
        if !voice.transcript.isEmpty { return "Listening" }
        return voice.ready ? "Go ahead" : "Starting"
    }
    private var draft: String {
        [chat.pendingSpeech, voice.transcript.isEmpty ? nil : voice.transcript].compactMap { $0 }.joined(separator: " ")
    }
    var body: some View {
        VStack(spacing: 10) {
            Group {
                if draft.isEmpty {
                    Text(title).font(.subheadline).foregroundStyle(palette.muted)
                } else {
                    LiveTranscript(text: draft, color: palette.ink)
                }
            }
            .multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 24)
            HStack(spacing: 12) {
                Button { chat.toggleMute() } label: { Image(systemName: voice.muted ? "mic.slash.fill" : "mic.slash") }
                    .buttonStyle(SquareButton(palette: palette, prominent: voice.muted))
                    .accessibilityLabel(voice.muted ? "Unmute microphone" : "Mute microphone")
                Spacer()
                Mark(palette: palette, thinking: voice.speaking || chat.busy).frame(width: 32, height: 32)
                Spacer()
                Button { typing.toggle() } label: { Image(systemName: "keyboard") }
                    .buttonStyle(SquareButton(palette: palette)).accessibilityLabel("Type instead")
                Button { chat.endVoice() } label: { Image(systemName: "xmark") }
                    .buttonStyle(SquareButton(palette: palette)).accessibilityLabel("End the voice conversation")
            }
        }
    }
}

private struct TranscriptHeight: PreferenceKey {
    static var defaultValue: CGFloat = 24
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct LiveTranscript: View {
    let text: String
    let color: Color
    @State private var contentHeight: CGFloat = 24
    @ScaledMetric(relativeTo: .body) private var maximumHeight: CGFloat = 150

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Text(text).font(.body).italic().lineSpacing(3).foregroundStyle(color)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                    Color.clear.frame(height: 1).id("transcript-end")
                }
                .background(GeometryReader { geometry in
                    Color.clear.preference(key: TranscriptHeight.self, value: geometry.size.height)
                })
            }
            .frame(height: min(max(24, contentHeight), maximumHeight))
            .onPreferenceChange(TranscriptHeight.self) { contentHeight = $0 }
            .onChange(of: contentHeight) { proxy.scrollTo("transcript-end", anchor: .bottom) }
            .onChange(of: text) { proxy.scrollTo("transcript-end", anchor: .bottom) }
            .accessibilityLabel("Live transcript")
        }
    }
}

struct SettingsView: View {
    @ObservedObject var chat: Chat
    let palette: Palette
    let signOut: (() -> Void)?
    @State private var showImport = false
    @AppStorage("voice") private var voice = ""
    @AppStorage("hostedVoice") private var hostedVoice = ""
    @AppStorage("onDeviceRecognition") private var onDevice = true
    @Environment(\.dismiss) private var dismiss
    @State private var preview = AVSpeechSynthesizer()
    @StateObject private var hostedPreview = VoicePreview()
    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
    }
    private var appBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown"
    }
    var body: some View {
        NavigationStack {
            List {
                Section("Appearance") { AppearancePicker().pickerStyle(.segmented) }
                Section {
                    NavigationLink {
                        ConnectionsView(chat: chat, palette: palette)
                    } label: {
                        Label("Connections", systemImage: "link")
                    }
                    Button { showImport = true } label: {
                        Label { Text("Import context").foregroundStyle(palette.ink) } icon: { Image(systemName: "doc.badge.plus") }
                    }
                }
                Section("Model") {
                    Picker("Model", selection: $chat.selectedModel) {
                        Text("Host default").tag("")
                        ForEach(chat.models) { model in Text(model.name).tag(model.id) }
                    }.disabled(chat.busy)
                    Text("Available subscription models. Changes apply to your next message; memory stays shared.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if !chat.models.contains(where: { $0.id.hasPrefix("claude-agent-sdk/") }) {
                        Text("Claude isn’t signed in on the host yet.").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if chat.hostSpeaks {
                    Section("Speech") {
                        Picker("Voice", selection: $hostedVoice) {
                            Text("Michael · default").tag("")
                            ForEach(chat.hostVoices) { choice in Text(choice.name).tag(choice.id) }
                        }
                        .onChange(of: hostedVoice) { _, choice in
                            WatchBridge.shared.syncSettings()
                            hostedPreview.play(choice, voice: chat.liveVoice) { !chat.busy && !chat.liveVoice.speaking }
                        }
                        Button("Hear it again") {
                            hostedPreview.play(hostedVoice, voice: chat.liveVoice) { !chat.busy && !chat.liveVoice.speaking }
                        }
                        if !hostedPreview.status.isEmpty {
                            Text(hostedPreview.status).font(.footnote).foregroundStyle(.secondary)
                        }
                        Text("Changes apply to the next reply. All voices use Pocket TTS on your host.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .onDisappear { hostedPreview.stop() }
                } else {
                Section {
                    Picker("Voice", selection: $voice) {
                        Text("Best available").tag("")
                        ForEach(LiveVoice.candidates, id: \.identifier) { candidate in
                            Text("\(candidate.name), \(LiveVoice.qualityLabel(candidate))").tag(candidate.identifier)
                        }
                    }.pickerStyle(.navigationLink)
                    Button("Hear it") {
                        let utterance = AVSpeechUtterance(string: "Morning. Nothing is on the calendar until the afternoon.")
                        utterance.voice = LiveVoice.voice
                        preview.stopSpeaking(at: .immediate)
                        preview.speak(utterance)
                    }
                } header: { Text("Speech") } footer: {
                    Text("Premium voices are downloads under Settings › Accessibility › Spoken Content › Voices. They sound far better than the built-in ones.")
                }
                }
                Section {
                    if #available(iOS 18, *) {
                        NavigationLink { QuickVoiceSettings() } label: {
                            Label("Lock Screen voice", systemImage: "waveform")
                        }
                    }
                    Toggle("Recognize speech on this phone", isOn: $onDevice)
                } footer: {
                    Text("On-device recognition avoids network delays. Turn this off to try network recognition. Applies when you next start Talk.")
                }
                Section("About") {
                    LabeledContent("Version", value: appVersion)
                    LabeledContent("Build", value: appBuild)
                }
                if let signOut {
                    Section {
                        Button("Sign out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive, action: signOut)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(palette.background)
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .sheet(isPresented: $showImport) {
                ContextImportView(upload: chat.importPart, refresh: chat.imports,
                                  runtime: chat.selectedModel.hasPrefix("claude-agent-sdk/") ? "claude-agent-sdk" : "codex")
            }
        }.tint(palette.accent)
    }
}

struct SignInView: View {
    let palette: Palette
    @ObservedObject private var account = Account.shared
    @State private var email = UserDefaults.standard.string(forKey: "email") ?? ""
    @State private var sent = false
    @State private var working = false
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Spacer()
            Mark(palette: palette).frame(width: 64, height: 64)
            Text(AssistantIdentity.name).font(.largeTitle.weight(.semibold)).foregroundStyle(palette.ink)
            Text(Relay.googleSignIn ? "Sign in with your Google account to continue."
                      : sent ? "Open the email on this phone and tap the link. It brings you back here signed in."
                      : "Sign in with the address on the account. A link will be emailed to you.")
                .font(.callout).foregroundStyle(palette.muted)
            if !sent && !Relay.googleSignIn {
                TextField("Email", text: $email).keyboardType(.emailAddress).textContentType(.emailAddress)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .font(.body).foregroundStyle(palette.ink).tint(palette.accent)
                    .padding(12).background(palette.surface).overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.line, lineWidth: 0.7))
            }
            if !account.problem.isEmpty { Text(account.problem).font(.caption).foregroundStyle(Color.orange) }
            HStack {
                if sent && !Relay.googleSignIn { Button("Use another address") { sent = false; account.problem = "" }.foregroundStyle(palette.muted) }
                Spacer()
                Button { Task { await send() } } label: { Text(Relay.googleSignIn ? "Continue with Google" : sent ? "Send again" : "Send link").padding(.horizontal, 10) }
                    .buttonStyle(SquareButton(palette: palette, prominent: true))
                    .disabled(working || (!Relay.googleSignIn && !email.contains("@")))
            }
            Spacer()
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(palette.background.ignoresSafeArea())
    }

    private func send() async {
        working = true; account.problem = ""
        defer { working = false }
        let address = email.trimmingCharacters(in: .whitespaces)
        do {
            if Relay.googleSignIn {
                try await account.signInWithGoogle()
                return
            }
            try await account.requestLink(email: address)
            UserDefaults.standard.set(address, forKey: "email")
            sent = true
        } catch {
            account.problem = error.localizedDescription
        }
    }
}

struct ConversationView: View {
    @ObservedObject private var focusTimer = Pomodoro.shared
    @StateObject private var chat = Chat()
    @ObservedObject private var browser = WebsiteBrowser.shared
    @ObservedObject private var account = Account.shared
    @State private var showDay = false
    @State private var showSettings = false
    @State private var signOutAfterSettings = false
    @State private var showMeetings = false
    @State private var showMoney = false
    @State private var typing = false
    @Environment(\.scenePhase) private var phase
    private let palette = Palette()
    private let sample = ProcessInfo.processInfo.arguments.contains("--sample")

    var body: some View {
        VStack(spacing: 0) {
            conversation
                .clipped()
                .overlay(alignment: .top) { chatControls }
            QuickVoiceBar(chat: chat)
            BrowserTaskBar(browser: browser)
            PomodoroButton(timer: focusTimer, accent: palette.accent).padding(.horizontal, 20)
            if let error = chat.voiceError {
                Text(error).font(.caption).foregroundStyle(palette.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.bottom, 6)
            }
            AlarmStatusView(alarms: chat.alarms, retry: chat.syncAlarms)
            if chat.voice {
                VStack(spacing: 6) {
                    VoiceBar(chat: chat, voice: chat.liveVoice, palette: palette, typing: $typing)
                    if typing { Composer(chat: chat, palette: palette) }
                }.padding(.horizontal, 16).padding(.bottom, 6)
            } else {
                if chat.busy || !chat.connected {
                    Text(chat.status).font(.caption).foregroundStyle(palette.muted).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20).padding(.bottom, 6)
                }
                MeetingBanner(library: chat.meetings, capture: chat.meetingCapture) { showMeetings = true }.padding(.horizontal, 16)
                Composer(chat: chat, palette: palette).padding(.horizontal, 16).padding(.bottom, 10)
            }
        }
        .onChange(of: chat.voice) { _, active in if !active { typing = false } }
        .background(palette.background.ignoresSafeArea())
        .tint(palette.accent)
        .sheet(item: $browser.review) { BrowserReviewView(browser: browser, request: $0) }
        .sheet(isPresented: $showMoney) {
            MoneyView(palette: palette, load: chat.moneyRequest, connect: {
                try await chat.authorize(provider: "plaid", grant: nil)
            })
        }
        .sheet(isPresented: $focusTimer.presented) { PomodoroView(timer: focusTimer, palette: palette) }
        .sheet(isPresented: $showDay) {
            DayPanel(chat: chat).presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $chat.showInbox) { MessageInbox(palette: palette, request: chat.inboxRequest, open: chat.openInbox) }
        .sheet(isPresented: $chat.showEmailDrafts) { EmailDraftsView(initialID: chat.emailDraftID, request: chat.emailRequest) }
        .sheet(isPresented: $showSettings, onDismiss: {
            // Present sign-in only once Settings is out of the way.
            if signOutAfterSettings { signOutAfterSettings = false; account.signOut() }
        }) {
            SettingsView(chat: chat, palette: palette, signOut: account.signedIn ? {
                signOutAfterSettings = true
                showSettings = false
            } : nil)
        }
        .sheet(isPresented: $showMeetings) { MeetingView(library: chat.meetings, capture: chat.meetingCapture, runtime: chat.selectedModel.hasPrefix("claude-agent-sdk/") ? "claude-agent-sdk" : "codex", beforeRecording: chat.prepareMeeting) }
        .sheet(isPresented: Binding(get: { chat.tokenForm != nil }, set: { if !$0 { chat.tokenForm = nil } })) {
            if let provider = chat.tokenForm { TokenForm(chat: chat, provider: provider, palette: palette) }
        }
        .fullScreenCover(isPresented: Binding(get: { !account.signedIn && !sample }, set: { _ in })) { SignInView(palette: palette) }
        .onAppear { if !chat.connected && !chat.busy { chat.connect() } }
        .onChange(of: account.signedIn) { _, now in if now { chat.connect() } }
        .onOpenURL { url in
            if !Spotify.shared.receive(url), !WebAuth.shared.receive(url) { Task { await account.open(url) } }
        }
        .onChange(of: phase) { _, now in chat.foreground(now == .active) }
        .task {
            while !Task.isCancelled {
                if phase == .active && !showSettings && !chat.showInbox { await chat.receiveWorkUpdates() }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }

    private var chatControls: some View {
        HStack {
            Button { chat.showInbox = true } label: {
                Mark(palette: palette, thinking: chat.busy)
                    .frame(width: 28, height: 28)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .accessibilityLabel("Open inbox")
            .modifier(ChatControlBackground())
            Spacer()
            HStack(spacing: 0) {
                Button { showDay = true } label: {
                    Image(systemName: "calendar").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Open calendar")
                moreOptions
            }
            .padding(.horizontal, 3)
            .modifier(ChatControlBackground())
        }
        .buttonStyle(.plain)
        .font(.system(size: 19, weight: .medium))
        .foregroundStyle(palette.ink)
        .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 8)
        .background {
            LinearGradient(colors: [palette.background, palette.background.opacity(0.65), palette.background.opacity(0)],
                           startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
        }
    }

    private var moreOptions: some View {
        Menu {
            Button("Clear", systemImage: "eraser") { chat.draft = ""; chat.connect(clear: true) }.disabled(!chat.connected || chat.busy)
            Button("Money", systemImage: "creditcard") { showMoney = true }
            Button("Focus timer", systemImage: "timer") { focusTimer.refresh(); focusTimer.presented = true }
            Button("Record or import conversation", systemImage: "waveform") { showMeetings = true }
            Button("Settings", systemImage: "gearshape") { showSettings = true }
            if !chat.connected && !chat.busy { Button("Reconnect", systemImage: "arrow.clockwise") { chat.connect() } }
        } label: {
            Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("More options")
    }

    private var conversation: some View {
        ChatScrollView(latestInput: chat.messages.last(where: { $0.role == "user" })?.id,
                       focusedMessage: chat.focusedMessage) {
            VStack(alignment: .leading, spacing: 20) {
                if chat.messages.isEmpty {
                    ChatWelcome(palette: palette)
                }
                ForEach(Array(chat.messages.enumerated()), id: \.element.id) { index, message in
                    if index == 0 || !Calendar.current.isDate(chat.messages[index - 1].at, inSameDayAs: message.at) {
                        DayMarker(date: message.at, palette: palette)
                    }
                    VStack(alignment: message.role == "user" ? .trailing : .leading, spacing: 5) {
                        if message.role == "user" {
                            MessageImages(ids: message.images, alignment: .trailing, load: chat.imageURL)
                        }
                        if !message.text.isEmpty || message.pending || message.images.isEmpty {
                            MessageRow(onReply: { chat.reply(to: message) }, message: message, palette: palette)
                                .equatable()
                        }
                        if message.role != "user" {
                            MessageImages(ids: message.images, alignment: .center,
                                          bounds: CGSize(width: CGFloat.infinity, height: 360), load: chat.imageURL)
                                .padding(.horizontal, -8)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: message.role == "user" ? .trailing : .leading)
                    .padding(8)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(message.id == chat.focusedMessage ? palette.accent : .clear, lineWidth: 1))
                    .overlay(alignment: .topTrailing) {
                        if message.databaseID != nil && message.databaseID == chat.selectedInboxMessageID {
                            Button { chat.cancelInboxReply() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(palette.muted).padding(4).background(palette.background, in: Circle()) }
                                .buttonStyle(.plain).disabled(chat.busy).accessibilityLabel("Cancel notification reply")
                        }
                    }.id(message.id)
                    ForEach(message.emailDrafts, id: \.self) { id in
                        EmailDraftPreview(id: id, request: chat.emailRequest) {
                            chat.emailDraftID = id; chat.showEmailDrafts = true
                        }.tint(palette.accent)
                    }
                }
                if let prompt = chat.connectionPrompt {
                    ConnectionCard(chat: chat, prompt: prompt, palette: palette)
                }
            }
            .padding(.horizontal, 18)
            // Keep the first row clear of the controls, then scroll through that space.
            .padding(.top, 52)
            .padding(.bottom, 12)
        }
        .scrollDismissesKeyboard(.interactively)
    }
}

private struct ChatControlBackground: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), !reduceTransparency {
            content.glassEffect(.regular, in: Capsule())
        } else {
            content
                .background(reduceTransparency ? AnyShapeStyle(Color(uiColor: .secondarySystemBackground))
                                               : AnyShapeStyle(.regularMaterial), in: Capsule())
                .overlay(Capsule().stroke(.primary.opacity(0.1), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        }
    }
}

/// A connection prompt that disappears once access is granted.
struct ConnectionCard: View {
    @ObservedObject var chat: Chat
    let prompt: ConnectionPrompt
    let palette: Palette
    private var service: String { Service.name(prompt.provider, grant: prompt.grant) }
    private var detail: String {
        switch prompt.phase {
        case .failed(let text): return text
        case .connecting: return Service.usesToken(prompt.provider) ? "Checking the token." : "Finish signing in to continue."
        case .needed where prompt.provider == "sunday": return "Approve read-only access here. Your fitness log stays in Sunday."
        case .needed: return Service.usesToken(prompt.provider)
            ? "Add your access token securely."
            : "Sign in to grant the access this request needs."
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "link").foregroundStyle(palette.accent)
                Text("Connect \(service)")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
                Spacer()
                Button { chat.connectionPrompt = nil } label: { Image(systemName: "xmark") }.accessibilityLabel("Dismiss connection")
            }
            Text(detail).font(.callout).foregroundStyle({ if case .failed = prompt.phase { return Color.orange } else { return palette.muted } }())
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                switch prompt.phase {
                case .needed:
                    Button { chat.connectService() } label: { Text("Connect \(Service.name(prompt.provider))").padding(.horizontal, 10) }
                        .buttonStyle(SquareButton(palette: palette, prominent: true))
                case .failed:
                    Button("Try again") { chat.connectService() }
                        .buttonStyle(SquareButton(palette: palette, prominent: true))
                case .connecting:
                    ProgressView().tint(palette.accent)
                    Text("Waiting for \(Service.name(prompt.provider))…").font(.callout).foregroundStyle(palette.muted)

                }
            }
        }
        .padding(14)
        .background(palette.surface.opacity(0.85))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.line, lineWidth: 0.7))
        .padding(.leading, 32)
    }
}

/// Guided token setup for the services without a sign-in flow. The token goes to the host's secure setup path only.
struct TokenForm: View {
    @ObservedObject var chat: Chat
    let provider: String
    let palette: Palette
    @State private var token = ""
    @State private var working = false
    @State private var problem = ""
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text(Service.instructions(provider)).font(.callout).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                if let setup = IntegrationCatalog.find(provider), let url = URL(string: setup.setupURL),
                   url.scheme == "https" {
                    Link(destination: url) {
                        Label("Open \(setup.name)", systemImage: "arrow.up.right.square")
                    }
                }
                SecureField("Token", text: $token).textContentType(.password).autocorrectionDisabled().textInputAutocapitalization(.never)
                    .font(.body.monospaced()).foregroundStyle(palette.ink).tint(palette.accent)
                    .padding(12).background(palette.surface).overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.line, lineWidth: 0.7))
                if !problem.isEmpty { Text(problem).font(.caption).foregroundStyle(Color.orange) }
                HStack {
                    Spacer()
                    Button {
                        Task {
                            working = true
                            problem = await chat.submitToken(provider: provider, token: token.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
                            working = false
                            if problem.isEmpty { dismiss() }
                        }
                    } label: { Text(working ? "Checking…" : "Save").padding(.horizontal, 10) }
                    .buttonStyle(SquareButton(palette: palette, prominent: true)).disabled(working || token.count < 8)
                }
                Spacer()
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(palette.background.ignoresSafeArea())
            .navigationTitle(Service.name(provider)).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }.tint(palette.accent)
    }
}

/// Every service the host can read from, with its state on the host, not on this phone.
struct ConnectionsView: View {
    @ObservedObject var chat: Chat
    let palette: Palette
    @State private var working: String? = nil
    @State private var problem = ""
    @State private var tokenProvider: String?
    private func connection(_ provider: String) -> Connection? { chat.connections.first { $0.id == provider } }
    var body: some View {
        List {
            Section {
                ForEach(Service.grants, id: \.self) { grant in
                    let linked = connection("google")?.grants.contains(grant) == true
                    row(Service.name("google", grant: grant), linked: linked, configured: connection("google")?.configured ?? false, key: "google/" + grant) {
                        if linked { chat.disconnect("google", grant: grant) } else { authorize("google", grant) }
                    }
                }
            } header: { Text("Google") } footer: { Text(connection("google")?.account.map { "Signed in as \($0)." } ?? "Each permission is approved separately.") }
            Section {
                ForEach(IntegrationCatalog.accounts.map(\.id), id: \.self) { provider in
                    let linked = connection(provider)?.state == "connected"
                    row(Service.name(provider), linked: linked, configured: connection(provider)?.configured ?? false, key: provider) {
                        if linked { chat.disconnect(provider) } else if Service.usesToken(provider) { tokenProvider = provider } else { authorize(provider, nil) }
                    }
                }
                if connection("plaid")?.state == "connected" {
                    Button("Connect another bank") { authorize("plaid", nil) }.disabled(working != nil)
                }
            } header: { Text("Apps") } footer: { Text("Each service uses its supported sign-in or secure setup flow. Disconnect removes the saved connection.") }
            if !chat.connectionError.isEmpty { Section { Text(chat.connectionError).font(.caption).foregroundStyle(Color.orange) } }
            if !problem.isEmpty { Section { Text(problem).font(.caption).foregroundStyle(Color.orange) } }
        }
        .scrollContentBackground(.hidden)
        .background(palette.background)
        .sheet(isPresented: Binding(get: { tokenProvider != nil }, set: { if !$0 { tokenProvider = nil } })) {
            if let provider = tokenProvider { TokenForm(chat: chat, provider: provider, palette: palette) }
        }
        .navigationTitle("Connections").navigationBarTitleDisplayMode(.inline)
        .onAppear { chat.refreshConnections() }
    }

    private func row(_ name: String, linked: Bool, configured: Bool, key: String, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: linked ? "checkmark.square.fill" : "square").foregroundStyle(linked ? palette.accent : palette.muted)
            Text(name).foregroundStyle(palette.ink)
            Spacer()
            if working == key { ProgressView().tint(palette.accent) }
            else if !linked && !configured { Text("Setup unavailable").font(.caption).foregroundStyle(palette.muted) }
            else { Button(linked ? "Disconnect" : "Connect", action: action).disabled(working != nil).font(.callout).foregroundStyle(linked ? palette.muted : palette.accent) }
        }
    }

    private func authorize(_ provider: String, _ grant: String?) {
        working = grant.map { provider + "/" + $0 } ?? provider; problem = ""
        Task {
            do { try await chat.authorize(provider: provider, grant: grant) } catch { problem = error.localizedDescription }
            working = nil
        }
    }
}

struct AlarmStatusView: View {
    @ObservedObject var alarms: NativeAlarms
    var reminderID: String? = nil
    let retry: () -> Void
    var body: some View {
        if let id = reminderID ?? alarms.statuses.first(where: { ["denied", "unsupported", "failed"].contains($0.value) })?.key {
            Button {
                if alarms.statuses[id.lowercased()] == "denied", let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                else { retry() }
            } label: { Label(alarms.label(id), systemImage: "alarm").font(.caption) }
        } else if !alarms.problem.isEmpty {
            Button(alarms.problem, action: retry).font(.caption)
        }
    }
}
