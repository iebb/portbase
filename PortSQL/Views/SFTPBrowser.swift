import SwiftUI
import UniformTypeIdentifiers

private struct RemoteFile: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw SFTPFailure.invalidReply }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

struct SFTPBrowser: View {
    let profile: ConnectionProfile
    @State private var path = ["."]
    @State private var entries: [SFTPEntry] = []
    @State private var importing = false
    @State private var exporting = false
    @State private var document: RemoteFile?
    @State private var filename = ""
    @State private var uploading: URL?
    @State private var errorMessage: String?
    @State private var operation: Task<Void, Never>?
    @Environment(\.scenePhase) private var phase

    var body: some View {
        PortbaseSheet("SFTP", subtitle: profile.name + " · " + path.joined(separator: "/")) {
            VStack {
                if let errorMessage { Text(errorMessage).foregroundStyle(.red).textSelection(.enabled) }
                if operation != nil { ProgressView() }
                List(entries) { entry in
                    Button {
                        if entry.directory { load(path + [entry.name]) }
                        else { load(path, download: entry) }
                    } label: {
                        HStack {
                            Label(entry.name, systemImage: entry.directory ? "folder" : "arrow.down.doc")
                            Spacer()
                            if !entry.directory, let size = entry.size {
                                Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file))
                                    .foregroundStyle(.secondary)
                            }
                        }.frame(minHeight: Sizes.control)
                    }.buttonStyle(.plain)
                }.disabled(operation != nil)
            }
        } footer: {
            Button("Back") { load(Array(path.dropLast())) }.disabled(path.count <= 1 || operation != nil)
            Button("Refresh", systemImage: "arrow.clockwise") { load(path) }.disabled(operation != nil)
            if operation != nil {
                Button("Cancel", role: .cancel) { operation?.cancel() }
            } else {
                Button("Upload", systemImage: "arrow.up.doc") { importing = true }
            }
        }
        .portbaseDesktopSheetSize(width: 640, height: 500)
        .onAppear { load(path) }
        .onDisappear { operation?.cancel() }
        .onChange(of: phase) { if phase == .background { operation?.cancel() } }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { outcome in
            do { uploading = try outcome.get() } catch { errorMessage = DatabaseErrorFormatter.message(for: error) }
        }
        .confirmationDialog(uploading?.lastPathComponent ?? "", isPresented: Binding(
            get: { uploading != nil }, set: { if !$0 { uploading = nil } }
        ), titleVisibility: .visible, presenting: uploading) { url in
            Button("Upload") { load(path, upload: url) }
        } message: { _ in Text("Existing files are never replaced. Interrupted uploads may leave a partial file.") }
        .fileExporter(isPresented: $exporting, document: document, contentType: .data, defaultFilename: filename) { outcome in
            document = nil
            if case .failure(let error) = outcome { errorMessage = DatabaseErrorFormatter.message(for: error) }
        }
    }

    private func load(_ components: [String], download: SFTPEntry? = nil, upload: URL? = nil) {
        guard operation == nil else { return }
        errorMessage = nil
        operation = Task {
            defer { operation = nil }
            do {
                let login = try SSHBastionStore.shared.login(for: profile)
                let directory = components.joined(separator: "/")
                var client = try await SFTPClient.open(login)
                defer { client.close() }
                if let download {
                    guard (download.size ?? 0) <= UInt64(SFTPClient.limit) else { throw SFTPFailure.limit }
                    let data = try await client.transfer(directory + "/" + download.name)
                    try Task.checkCancellation()
                    filename = download.name
                    document = RemoteFile(data: data)
                    exporting = true
                } else {
                    if let upload {
                        let bytes = try await Self.read(upload)
                        _ = try await client.transfer(directory + "/" + upload.lastPathComponent, upload: bytes)
                    }
                    let listing = try await client.list(directory)
                    try Task.checkCancellation()
                    path = components
                    entries = listing
                }
            } catch {
                if !Task.isCancelled { errorMessage = DatabaseErrorFormatter.message(for: error) }
            }
        }
    }

    private nonisolated static func read(_ url: URL) async throws -> Data {
        guard SFTPEntry.validName(url.lastPathComponent) else { throw SFTPFailure.invalidReply }
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw SFTPFailure.invalidReply }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while let bytes = try file.read(upToCount: 65536), !bytes.isEmpty {
            try Task.checkCancellation()
            data.append(bytes)
            guard data.count <= SFTPClient.limit else { throw SFTPFailure.limit }
        }
        return data
    }
}
