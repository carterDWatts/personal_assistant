import SwiftUI

@main struct BunnyWatch: App {
    @StateObject private var chat = WatchChat()
    @State private var tooLong = false
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            NavigationStack {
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
                    if !chat.issue.isEmpty || !chat.pendingText.isEmpty && !chat.sending {
                        Button(chat.pendingText.isEmpty ? "Retry connection" : "Retry message") {
                            if chat.pendingText.isEmpty { chat.refresh() } else { chat.ask(chat.pendingText) }
                        }
                    } else {
                        TextFieldLink(prompt: Text("Message Bunny Man")) {
                            Label("Ask Bunny Man", systemImage: "waveform")
                        } onSubmit: { text in
                            if text.count > 4000 { tooLong = true } else { chat.ask(text) }
                        }
                        .buttonStyle(.borderedProminent).tint(.white).foregroundStyle(.black)
                        .disabled(chat.loading || chat.waiting || chat.sending)
                    }
                }
                .alert("Try a shorter message", isPresented: $tooLong) {
                    Button("OK", role: .cancel) {}
                }
                .navigationTitle("Bunny Man")
            }
            .onAppear { chat.foreground(phase == .active) }
            .onChange(of: phase) { _, phase in chat.foreground(phase == .active) }
        }
    }
}
