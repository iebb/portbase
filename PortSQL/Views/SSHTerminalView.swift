import SwiftUI
@preconcurrency import SwiftTerm

struct SSHTerminalView: View {
    let profile: ConnectionProfile
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var terminal = SSHTerminalModel()
    @State private var destination: String?

    var body: some View {
        PortbaseSheet(L10n.text("SSH Terminal"), subtitle: destination, onClose: disconnect) {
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
                SSHTerminalSurface(terminal: terminal)
            }
        } footer: {
            Button("Paste", systemImage: "clipboard") { terminal.paste() }
                .disabled(!terminal.isOpen)
            Button { terminal.interrupt() } label: { Text(verbatim: "Ctrl-C") }
                .accessibilityLabel("Interrupt")
                .disabled(!terminal.isOpen)
            Button(terminal.isOpen ? L10n.text("Disconnect") : L10n.text("Close"), action: disconnect)
        }
        .buttonStyle(.portbaseSecondary)
#if os(macOS)
        .frame(minWidth: 650, minHeight: 470)
#else
        .presentationDetents([.large])
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { disconnect() }
        }
#endif
        .task {
            do {
                let login = try SSHBastionStore.shared.login(for: profile)
                destination = login.address
                try await terminal.run(login)
            } catch {
                if !Task.isCancelled { terminal.showError(error) }
            }
        }
    }

    private func disconnect() {
        terminal.close()
        dismiss()
    }
}

@MainActor
private final class SSHTerminalModel: ObservableObject, @preconcurrency TerminalViewDelegate {
    enum Phase { case starting, open, ended, failed(String) }

    @Published private(set) var phase = Phase.starting
    private static var isRunning = false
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
        guard !Self.isRunning else { throw SSHTerminalError.alreadyOpen }
        Self.isRunning = true
        defer { Self.isRunning = false }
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
}

#if os(macOS)
extension SSHTerminalSurface: NSViewRepresentable {
    func makeNSView(context: Context) -> TerminalView { terminal.attach() }
    func updateNSView(_ view: TerminalView, context: Context) {}
}
#else
extension SSHTerminalSurface: UIViewRepresentable {
    func makeUIView(context: Context) -> TerminalView { terminal.attach() }
    func updateUIView(_ view: TerminalView, context: Context) {}
}
#endif
