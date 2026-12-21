import SwiftUI

struct SSHLoginFields: View {
    @Binding var profile: ConnectionProfile

    var body: some View {
        LabeledTextField("SSH Host", text: $profile.sshHost, prompt: "bastion.example.com")
            .portbaseTextCapitalization(.never)
            .autocorrectionDisabled()
        LabeledTextField("SSH Port", text: Binding(
            get: { profile.sshPort == 0 ? "" : String(profile.sshPort) },
            set: { profile.sshPort = Int($0.filter(\.isNumber)) ?? 0 }
        ))
        .portbaseKeyboardType(.numberPad)
        LabeledTextField("SSH Username", text: $profile.sshUsername)
            .portbaseTextCapitalization(.never)
            .autocorrectionDisabled()
        LabeledTextField("SSH Password", text: $profile.sshPassword, isSecure: true)
        LabeledTextArea(title: "Private Key", text: $profile.sshPrivateKey)
            .font(.codeCaption)
            .portbaseTextCapitalization(.never)
            .autocorrectionDisabled()
        if SSHTunnelPrivateKeyParser.isEncrypted(profile.sshPrivateKey) || !profile.sshPassphrase.isEmpty {
            LabeledTextField("Key Passphrase", text: $profile.sshPassphrase, isSecure: true)
        }
        SSHHostKeyTrustRows(host: profile.sshHost, port: profile.sshPort)
        Text(ConnectionSecretLocation.sshNote)
            .font(.captionText)
            .foregroundStyle(.secondary)
    }
}

struct SSHBastionsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = SSHBastionStore.shared
    @State private var editor: ConnectionProfile?
    @State private var pendingDeletion: SSHBastion?
    @State private var terminal: ConnectionProfile?
    @State private var files: ConnectionProfile?

    var body: some View {
        PortbaseSheet(L10n.text("SSH Bastions")) {
            Form {
                ForEach(store.bastions) { bastion in
                    LabeledContent {
                        Menu {
                            Button("Open SSH Terminal", systemImage: "terminal") { terminal = store.draft(for: bastion) }
                            Button { files = store.draft(for: bastion) } label: { Label { Text(verbatim: "SFTP") } icon: { Image(systemName: "folder") } }
                        } label: {
                            Label("SSH Terminal", systemImage: "terminal").labelStyle(.iconOnly)
                                .frame(minWidth: Sizes.control, minHeight: Sizes.control)
                        }
                        Button("Edit", systemImage: "pencil") { editor = store.draft(for: bastion) }
                            .buttonStyle(.borderless)
                            .frame(minHeight: Sizes.control)
                        Button("Delete", systemImage: "trash", role: .destructive) { pendingDeletion = bastion }
                            .buttonStyle(.borderless)
                            .labelStyle(.iconOnly)
                            .frame(minWidth: Sizes.control, minHeight: Sizes.control)
                    } label: {
                        Text(bastion.name)
                        Text(SSHLogin.address(host: bastion.host, port: bastion.port, username: bastion.username))
                    }
                }
                if let error = store.errorMessage { Text(error).foregroundStyle(.red) }
            }
            .portbaseForm()
        } footer: {
            Button("Done") { dismiss() }.buttonStyle(.portbaseSecondary)
            Button("New Bastion", systemImage: "plus") { editor = store.draft() }.buttonStyle(.portbasePrimary)
        }
        .portbaseSheetNavigation()
        .sheet(item: $editor) { SSHBastionEditor(original: $0) }
        .sheet(item: $terminal) { SSHTerminalView(profile: $0) }
        .sheet(item: $files) { SFTPBrowser(profile: $0) }
        .alert("Delete SSH Bastion?", isPresented: Binding(
            get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
        ), presenting: pendingDeletion) { bastion in
            Button("Delete", role: .destructive) { store.delete(bastion.id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Connections using this bastion will need a different SSH configuration.")
        }
    }
}

private struct SSHBastionEditor: View {
    @Environment(\.dismiss) private var dismiss
    let original: ConnectionProfile
    @State private var draft: ConnectionProfile
    @State private var error: String?

    init(original: ConnectionProfile) {
        self.original = original
        _draft = State(initialValue: original)
    }

    var body: some View {
        PortbaseSheet(L10n.text("SSH Bastion")) {
            Form {
                SecretConflictSection(profile: $draft)
                LabeledTextField("Name", text: $draft.name)
                SSHLoginFields(profile: $draft)
                if let error { Text(error).foregroundStyle(.red) }
            }
            .portbaseForm()
        } footer: {
            Button("Cancel") { dismiss() }.buttonStyle(.portbaseSecondary)
            Button("Save") {
                do {
                    try SSHBastionStore.shared.save(draft, from: original)
                    dismiss()
                } catch {
                    self.error = DatabaseErrorFormatter.message(for: error)
                }
            }
            .buttonStyle(.portbasePrimary)
            .keyboardShortcut(.defaultAction)
            .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .portbaseSheetNavigation()
    }
}
