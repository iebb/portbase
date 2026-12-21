import SwiftUI
import LocalAuthentication

@MainActor
final class WorkspaceLock: ObservableObject {
    static let shared = WorkspaceLock()
    private let key = "Portbase.requireAuthentication"
    @Published private(set) var enabled: Bool
    @Published private(set) var locked: Bool
    @Published private(set) var busy = false
    @Published private(set) var failure: String?
    private var authentication: LAContext?

    private init() {
        let initial = UserDefaults.standard.bool(forKey: key) && !WorkspaceFileStore.isTestHost
        enabled = initial
        locked = initial
    }

    func protect() {
        guard enabled else { return }
        locked = true
        authentication?.invalidate()
        authentication = nil
    }

    func authenticate(setting: Bool? = nil) async {
        guard !busy else { return }
        let context = LAContext()
        authentication = context
        busy = true
        failure = nil
        defer { busy = false; authentication = nil }
        do {
            guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: L10n.text("Unlock Portbase")),
                  authentication === context, !Task.isCancelled else { return }
            if let setting {
                enabled = setting
                UserDefaults.standard.set(setting, forKey: key)
            }
            locked = false
        } catch {
            if authentication === context { failure = DatabaseErrorFormatter.message(for: error) }
        }
    }
}

struct PrivacySettings: View {
    @ObservedObject private var lock = WorkspaceLock.shared
    @State private var shortcuts = false

    var body: some View {
        Section {
            Toggle("App Lock", isOn: Binding(get: { lock.enabled }, set: { enabled in
                Task { await lock.authenticate(setting: enabled) }
            })).disabled(lock.busy)
            if let failure = lock.failure { Text(failure).foregroundStyle(.red) }
            Button("Apple Shortcuts") { shortcuts = true }
                .sheet(isPresented: $shortcuts) { ShortcutPermissions() }
        }
    }
}

struct ProtectedWorkspace<Content: View>: View {
    @ObservedObject private var lock = WorkspaceLock.shared
    @ViewBuilder var content: () -> Content

    var body: some View {
        Group {
            if lock.locked {
                VStack {
                    Button("Unlock Portbase", systemImage: "lock.open") {
                        Task { await lock.authenticate() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(lock.busy)
                    if let failure = lock.failure { Text(failure).foregroundStyle(.red) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { content() }
        }
#if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if !lock.busy { lock.protect() }
        }
#else
        .background(PrivacyCurtain(enabled: lock.enabled))
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            lock.protect()
        }
#endif
    }
}

#if os(iOS)
private struct PrivacyCurtain: UIViewRepresentable {
    let enabled: Bool
    func makeUIView(context: Context) -> Shield { Shield() }
    func updateUIView(_ view: Shield, context: Context) { view.enabled = enabled }

    final class Shield: UIView {
        var enabled = false
        private var overlay: UIWindow?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            overlay = nil
            guard let scene = window?.windowScene else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(cover), name: UIScene.willDeactivateNotification, object: scene)
            NotificationCenter.default.addObserver(self, selector: #selector(uncover), name: UIScene.didActivateNotification, object: scene)
            NotificationCenter.default.addObserver(self, selector: #selector(protect), name: UIScene.didEnterBackgroundNotification, object: scene)
        }

        @objc private func protect() { WorkspaceLock.shared.protect() }

        @objc private func cover() {
            guard enabled, let scene = window?.windowScene else { return }
            let shield = UIWindow(windowScene: scene)
            shield.windowLevel = .alert + 1
            let controller = UIViewController()
            controller.view.backgroundColor = .systemBackground
            shield.rootViewController = controller
            shield.isHidden = false
            overlay = shield
        }

        @objc private func uncover() { overlay = nil }
    }
}
#endif
