import Foundation

/// App-wide diagnostic log store backed by `Documents/Diagnostics`.
/// Keeps a short rolling log and retains more history in Debug Mode. Excluded from backups.
enum LocalDiagnosticLog {
    private static let store = DiagnosticLogStore(
        directory: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Diagnostics", isDirectory: true),
        keepsBasicLog: true
    )

    static var isDebugModeEnabled: Bool {
        get { store.isDebugModeEnabled }
        set { store.isDebugModeEnabled = newValue }
    }

    static func append(_ line: String, completion: (() -> Void)? = nil) {
        store.append(line, completion: completion)
    }

    static func storageSummary() -> DiagnosticLogStore.StorageSummary {
        store.storageSummary()
    }

    static func listFiles() -> [DiagnosticLogStore.LogFile] {
        store.listFiles()
    }

    static func readPreview(of fileURL: URL, completion: @escaping (DiagnosticLogStore.ContentPreview?) -> Void) {
        store.readPreview(of: fileURL, completion: completion)
    }

    static func export(_ completion: @escaping (URL?) -> Void) {
        store.exportForSharing(completion: completion)
    }

    static func exportTransientLines(_ lines: [String], completion: @escaping (URL?) -> Void) {
        store.exportTransientLines(lines, completion: completion)
    }

    static func clear(_ completion: (() -> Void)? = nil) {
        store.clear(completion: completion)
    }
}
