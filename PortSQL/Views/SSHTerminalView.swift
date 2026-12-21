import SwiftUI
@preconcurrency import SwiftTerm

struct SSHTerminalView: View {
    let profile: ConnectionProfile
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var sessions = [1]
    @State private var selected = 1
    @State private var counter = 1
    @State private var snippets = ["pwd", "uptime", "df -h"]
    @State private var adding = false
    @State private var command = ""

    var body: some View {
        let address = try? SSHBastionStore.shared.login(for: profile).address
        PortbaseSheet(L10n.text("SSH Terminal"), subtitle: address) {
            VStack(spacing: 0) {
                HStack {
                    Picker("SSH Terminal", selection: $selected) {
                        ForEach(sessions, id: \.self) { number in
                            Text(verbatim: "#\(number)").tag(number)
                        }
                    }.pickerStyle(.segmented).labelsHidden()
                    Button("New Terminal", systemImage: "plus") {
                        counter += 1
                        sessions.append(counter)
                        selected = counter
                    }
                    .labelStyle(.iconOnly)
                    .disabled(sessions.count >= 4)
                }.padding(.horizontal)
                ZStack {
                    ForEach(sessions, id: \.self) { number in
                        TerminalPane(profile: profile, snippets: snippets, add: { adding = true }) {
                            sessions.removeAll { $0 == number }
                            if let last = sessions.last { selected = last } else { dismiss() }
                        }
                        .opacity(selected == number ? 1 : 0)
                        .allowsHitTesting(selected == number)
                        .accessibilityHidden(selected != number)
                        .disabled(selected != number)
                    }
                }
            }
        }
        .alert("Snippet", isPresented: $adding) {
            TextField("Command", text: $command)
            Button("Save") {
                snippets.append(command)
                command = ""
            }.disabled(command.isEmpty || command.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains))
            Button("Cancel", role: .cancel) { command = "" }
        }
#if os(macOS)
        .frame(minWidth: 650, minHeight: 470)
#else
        .presentationDetents([.large])
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { dismiss() }
        }
#endif
    }
}

private struct TerminalPane: View {
    let profile: ConnectionProfile
    let snippets: [String]
    let add: () -> Void
    let disconnect: () -> Void
    @State private var attempt = UUID()
    @State private var terminal = SSHTerminalModel()

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                switch terminal.phase {
                case .starting:
                    ProgressView().padding(Spacing.s)
                case .open:
                    EmptyView()
                case .ended:
                    Text("SSH session ended").foregroundStyle(.secondary).padding(Spacing.s)
                case .failed(let message):
                    Label(message, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red).textSelection(.enabled).padding(Spacing.s)
                }
                SSHTerminalSurface(terminal: terminal).id(attempt)
            }
            HStack {
                Menu {
                    ForEach(snippets.indices, id: \.self) { position in
                        Button(snippets[position]) { terminal.insert(snippets[position]) }
                    }
                    Button("New Snippet", action: add)
                } label: { Label("Snippet", systemImage: "text.insert").labelStyle(.iconOnly) }
                .disabled(!terminal.isOpen)
                Button("Paste", systemImage: "clipboard") { terminal.paste() }
                    .disabled(!terminal.isOpen)
                Button { terminal.interrupt() } label: { Text(verbatim: "Ctrl-C") }
                    .accessibilityLabel("Interrupt")
                    .disabled(!terminal.isOpen)
                if terminal.canReconnect {
                    Button("Reconnect") {
                        terminal = SSHTerminalModel()
                        attempt = UUID()
                    }
                }
                Button(terminal.isOpen ? L10n.text("Disconnect") : L10n.text("Close"), action: disconnect)
            }.padding(.vertical)
        }
        .buttonStyle(.portbaseSecondary)
        .onDisappear { terminal.close() }
        .task(id: attempt) { [terminal] in
            do {
                let login = try SSHBastionStore.shared.login(for: profile)
                try await terminal.run(login)
            } catch {
                if !Task.isCancelled { terminal.showError(error) }
            }
        }
    }

}

@MainActor @Observable
private final class SSHTerminalModel: @preconcurrency TerminalViewDelegate {
    enum Phase { case starting, open, ended, failed(String) }

    private(set) var phase = Phase.starting
    var canReconnect: Bool {
        switch phase { case .ended, .failed: true; default: false }
    }
    func insert(_ command: String) { session?.send(Array(command.utf8)) }
    private weak var view: TerminalView?
    private var size = SSHTerminalSize()
    private var session: SSHTerminalSession?
    private var closing = false

    var isOpen: Bool { if case .open = phase { true } else { false } }

    func attach() -> TerminalView {
        let view = TerminalView(frame: .zero, font: nil, options: .init(
            scrollback: 1000, enableSixelReported: false, kittyImageCacheLimitBytes: 4 * 1024 * 1024
        ))
        view.terminalDelegate = self
        self.view = view
#if os(macOS)
        view.setAccessibilityLabel(L10n.text("SSH Terminal"))
#else
        view.accessibilityLabel = L10n.text("SSH Terminal")
#endif
        return view
    }

    func run(_ login: SSHLogin) async throws {
        try Task.checkCancellation()
        let session = try await SSHTerminalSession.open(login, size: size)
        defer {
            session.close()
            self.session = nil
        }
        guard !closing, !Task.isCancelled else { return }
        self.session = session
        session.resize(size)
        phase = .open
        for try await bytes in session.output {
            guard !closing, !Task.isCancelled else { return }
            view?.feed(byteArray: bytes[...])
        }
        phase = .ended
    }

    func close() {
        closing = true
        session?.close()
    }

    func showError(_ error: Error) {
        phase = .failed(DatabaseErrorFormatter.message(for: error))
    }

    func paste() { view?.paste(self) }

    func interrupt() { session?.send([0x03]) }

    func send(source: TerminalView, data: ArraySlice<UInt8>) { session?.send(Array(data)) }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        let newSize = SSHTerminalSize(columns: newCols, rows: newRows)
        guard size != newSize else { return }
        size = newSize
        session?.resize(size)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }
}

private struct SSHTerminalSurface {
    let terminal: SSHTerminalModel
    @Environment(\.isEnabled) var active
}

#if os(macOS)
extension SSHTerminalSurface: NSViewRepresentable {
    func makeNSView(context: Context) -> TerminalView { terminal.attach() }
    func updateNSView(_ view: TerminalView, context: Context) {
        if active && view.window?.firstResponder !== view { view.window?.makeFirstResponder(view) }
        else if !active && view.window?.firstResponder === view { view.window?.makeFirstResponder(nil) }
    }
}
#else
extension SSHTerminalSurface: UIViewRepresentable {
    func makeUIView(context: Context) -> TerminalView { terminal.attach() }
    func updateUIView(_ view: TerminalView, context: Context) {
        view.isUserInteractionEnabled = active
        if !active { _ = view.resignFirstResponder() }
    }
}
#endif
