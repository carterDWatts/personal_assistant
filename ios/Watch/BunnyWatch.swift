import SwiftUI

@main struct BunnyWatch: App {
    @StateObject private var chat = WatchChat()
    @StateObject private var voice = WristVoice()
    @State private var tooLong = false
    @State private var openForVoice = true
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                Group {
                    if voice.active {
                        VStack(spacing: 10) {
                            BunnyGlyph(ink: .white).frame(width: 38, height: 38)
                            Text(voice.status).font(.headline)
                            if !voice.partial.isEmpty {
                                Text(voice.partial).font(.footnote).lineLimit(3).truncationMode(.head).privacySensitive()
                            }
                            if voice.canInterruptByTap {
                                Button("Talk now", action: voice.interruptPlayback)
                            }
                            Button("End conversation", systemImage: "phone.down.fill") { voice.stop() }
                                .tint(.red)
                        }
                    } else if !voice.problem.isEmpty {
                        ScrollView {
                            Text(voice.problem).font(.footnote)
                            Button("Try again") { voice.start(using: chat) }
                            TextFieldLink(prompt: Text("Message Bunny Man")) {
                                Label("Dictate or type", systemImage: "mic")
                            } onSubmit: { text in
                                voice.dismissProblem()
                                if text.count > 4000 { tooLong = true } else { chat.ask(text) }
                            }
                            .disabled(chat.waiting || chat.sending)
                            Button("Back to chat") { voice.dismissProblem() }
                        }
                    } else {
                        transcript
                    }
                }
                .alert("Try a shorter message", isPresented: $tooLong) {
                    Button("OK", role: .cancel) {}
                }
                .navigationTitle("Bunny Man")
            }
            .onAppear { enter(phase) }
            .onChange(of: phase) { _, phase in
                enter(phase)
            }
            .onChange(of: voice.active) { _, active in chat.foreground(phase == .active && !active) }
            .onOpenURL { url in
                guard url.scheme == "bunnyman-watch", url.host == "talk" else { return }
                openForVoice = true
                enter(phase)
            }
        }
    }

    private func enter(_ phase: ScenePhase) {
        #if DEBUG
        if ProcessInfo.processInfo.environment["ASSISTANT_WATCH_AUDIO_TEST"] == "1" { return }
        #endif
        if phase == .active && openForVoice {
            openForVoice = false
            voice.start(using: chat)
        }
        chat.foreground(phase == .active && !voice.active)
    }

    private var transcript: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if chat.messages.isEmpty && !chat.loading {
                        BunnyGlyph(ink: .white).frame(width: 54, height: 54)
                            .frame(maxWidth: .infinity).padding(.vertical, 4)
                    }
                    ForEach(chat.messages) { message in
                        let mine = message.role == "user"
                        Text(message.text)
                            .font(.body)
                            .padding(mine ? 8 : 0)
                            .background { if mine { RoundedRectangle(cornerRadius: 12).fill(.quaternary) } }
                            .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
                            .privacySensitive()
                            .accessibilityLabel((mine ? "You. " : "Bunny Man. ") + message.text)
                            .id(message.id)
                    }
                    if chat.loading || chat.sending || chat.waiting {
                        ProgressView(chat.waiting ? "Thinking…" : chat.sending ? "Sending…" : "Connecting…")
                            .frame(maxWidth: .infinity)
                    }
                    if !chat.issue.isEmpty {
                        Text(chat.issue).font(.footnote).foregroundStyle(.secondary).id("issue")
                    }
                    if !chat.pendingText.isEmpty && !chat.sending {
                        Text(chat.pendingText).font(.footnote).privacySensitive()
                        Button("Dismiss draft", action: chat.discard)
                    }
                }.padding(.horizontal, 4)
            }
            .onChange(of: chat.messages.last?.id) { _, id in if let id { scroll.scrollTo(id, anchor: .top) } }
            .onChange(of: chat.issue) { _, issue in if !issue.isEmpty && !chat.messages.isEmpty { scroll.scrollTo("issue", anchor: .top) } }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button { voice.start(using: chat) } label: { Image(systemName: "waveform") }
                    .accessibilityLabel("Talk to Bunny Man")
                if !chat.issue.isEmpty || !chat.pendingText.isEmpty && !chat.sending {
                    Button(chat.pendingText.isEmpty ? "Retry" : "Retry message") {
                        if chat.pendingText.isEmpty { chat.refresh() } else { chat.ask(chat.pendingText) }
                    }
                } else {
                    TextFieldLink(prompt: Text("Message Bunny Man")) {
                        Label("Write", systemImage: "square.and.pencil")
                    } onSubmit: { text in
                        if text.count > 4000 { tooLong = true } else { chat.ask(text) }
                    }
                    .disabled(chat.loading || chat.waiting || chat.sending)
                }
            }
        }
    }
}
