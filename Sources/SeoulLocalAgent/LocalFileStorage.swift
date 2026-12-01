import Foundation

/// Every local file this app owns holds personal data, so it is written with
/// owner-only permissions from the moment it is created rather than being
/// relaxed for the window between `write` and a later `chmod`. The write is
/// staged through a temporary file so a crash or a full disk can never leave a
/// truncated state file, preference file, or transcript archive behind.
enum LocalFileStorage {
    enum LoadResult<Value> {
        case missing
        case loaded(Value)
        case damaged(String)

        var issue: String? {
            if case .damaged(let message) = self { return message }
            return nil
        }
        func value(or fallback: @autoclosure () -> Value) -> Value {
            if case .loaded(let value) = self { return value }
            return fallback()
        }
    }

    static func loadJSON<Value: Decodable>(_ type: Value.Type, from url: URL, decoder: JSONDecoder = JSONDecoder()) -> LoadResult<Value> {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        let identity = FileIdentity(of: url)
        do {
            let value = try decoder.decode(type, from: Data(contentsOf: url))
            KnownGoodFiles.shared.record(url, as: identity, decodes: type)
            return .loaded(value)
        }
        catch { return .damaged("저장 파일을 읽지 못했습니다. 원본을 보존하고 덮어쓰기를 중단했습니다: \(url.lastPathComponent) · \(error.localizedDescription)") }
    }

    /// Refuses to overwrite a file that no longer decodes. A file that is still
    /// byte-for-byte the one this process last wrote or decoded — same inode, size
    /// and modification time — cannot reach a different verdict, so it is not
    /// decoded again: for `state.json` that second decode was most of a save, and
    /// the harvest journal is saved after every classification batch.
    static func validateExisting<Value: Decodable>(_ type: Value.Type, at url: URL, decoder: JSONDecoder = JSONDecoder()) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        if KnownGoodFiles.shared.contains(url, decoding: type) { return }
        if let issue = loadJSON(type, from: url, decoder: decoder).issue {
            throw AgentError.processFailed(issue)
        }
    }

    /// `write` for a value this app encodes itself. The file it leaves is known to
    /// decode as `Value`, so the next `validateExisting` does not decode it again.
    static func writeJSON<Value: Encodable>(_ value: Value, to url: URL, keepsPrevious: Bool = true, encoder: JSONEncoder = JSONEncoder()) throws {
        try write(try encoder.encode(value), to: url, keepsPrevious: keepsPrevious)
        KnownGoodFiles.shared.record(url, as: FileIdentity(of: url), decodes: Value.self)
    }

    static func copyPreservingDestination(_ source: URL, to target: URL) throws {
        if source.standardizedFileURL == target.standardizedFileURL { return }
        let staged = target.deletingLastPathComponent().appending(path: ".export-\(UUID().uuidString)")
        try FileManager.default.copyItem(at: source, to: staged)
        defer { try? FileManager.default.removeItem(at: staged) }
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: staged)
        } else {
            try FileManager.default.moveItem(at: staged, to: target)
        }
    }
    static func write(_ data: Data, to url: URL, keepsPrevious: Bool = true) throws {
        let directory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw AgentError.processFailed("폴더를 만들지 못했습니다 [\(directory.path)]: \(error.localizedDescription)")
        }
        if url.pathExtension == "json", FileManager.default.fileExists(atPath: url.path) {
            let previousIsKnownGood = KnownGoodFiles.shared.containsAnyType(url)
            let previous = try Data(contentsOf: url)
            if previous == data {
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                return
            }
            // Only a readable file is worth keeping as the fallback copy. One this
            // process already decoded or wrote is known to be readable.
            if keepsPrevious, previousIsKnownGood
                || (try? JSONSerialization.jsonObject(with: previous, options: [.fragmentsAllowed])) != nil {
                try write(previous, to: url.appendingPathExtension("previous"))
            }
        }
        let temporary = directory.appending(path: ".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw AgentError.processFailed("파일을 쓰지 못했습니다 [\(url.path)]")
        }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw AgentError.processFailed("파일을 교체하지 못했습니다 [\(url.path)]: \(error.localizedDescription)")
        }
        // `replaceItemAt` can carry the previous file's permissions forward.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// Which file is on disk at a path right now. A replaced file gets a new inode, and
/// an edit in place changes the size or the nanosecond modification time.
private struct FileIdentity: Equatable {
    let inode: UInt64
    let size: UInt64
    let modified: Date

    init?(of url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        self.inode = inode
        self.size = size
        self.modified = modified
    }
}

/// Files this process last decoded or encoded itself, by the identity they had then
/// and the types they are known to decode as.
private final class KnownGoodFiles: @unchecked Sendable {
    static let shared = KnownGoodFiles()
    private let lock = NSLock()
    private var entries: [String: (identity: FileIdentity, types: Set<String>)] = [:]

    func record(_ url: URL, as identity: FileIdentity?, decodes type: Any.Type) {
        let key = url.standardizedFileURL.path
        let name = String(reflecting: type)
        lock.lock(); defer { lock.unlock() }
        guard let identity else { entries[key] = nil; return }
        if let existing = entries[key], existing.identity == identity {
            entries[key] = (identity, existing.types.union([name]))
        } else {
            entries[key] = (identity, [name])
        }
    }

    func contains(_ url: URL, decoding type: Any.Type) -> Bool {
        guard let types = currentTypes(url) else { return false }
        return types.contains(String(reflecting: type))
    }

    /// Known to decode as something, so it is at least well-formed JSON.
    func containsAnyType(_ url: URL) -> Bool { currentTypes(url) != nil }

    private func currentTypes(_ url: URL) -> Set<String>? {
        let key = url.standardizedFileURL.path
        lock.lock()
        let known = entries[key]
        lock.unlock()
        guard let known, let current = FileIdentity(of: url), known.identity == current else { return nil }
        return known.types
    }
}

/// Where the Python helpers and their environments live.
///
/// Four features shell out to a Python environment. The app reaches them in two
/// shapes, and both have to work:
///
/// - **Built from a checkout.** The app walks up from its own binary to the folder
///   that holds `scripts/`, which is right both for `swift run` out of `.build` and
///   for the bundle `build-app-bundle.sh` writes into `dist/`. `SEOUL_LOCAL_AGENT_ROOT`
///   can name the folder outright.
/// - **Installed from the `.dmg`.** There is no checkout at all. `build-app-bundle.sh`
///   copies the runners and setup scripts into `Contents/Resources/scripts`, and the
///   setup scripts create their environments under
///   `~/Library/Application Support/SeoulLocalAgent/venvs`, because a signed bundle
///   cannot be written into.
///
/// 1.2.0 looked only in the checkout, so an app installed from the `.dmg` never found
/// the environments its own setup scripts had made. `resolving` now tries every
/// place in order and answers with the first one that exists.
enum ProjectRoot {
    /// A folder is the checkout when it holds the `scripts` directory these
    /// helpers live in — a cheap check that cannot match a random ancestor.
    private static func isCheckout(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        let scripts = url.appending(path: "scripts", directoryHint: .isDirectory)
        return FileManager.default.fileExists(atPath: scripts.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// The checkout this app was built from, or `nil` for an app installed from the `.dmg`.
    static let checkout: String? = {
        if let declared = ProcessInfo.processInfo.environment["SEOUL_LOCAL_AGENT_ROOT"],
           isCheckout(URL(fileURLWithPath: declared, isDirectory: true)) {
            return declared
        }
        var directory = URL(fileURLWithPath: Bundle.main.bundlePath).resolvingSymlinksInPath()
        for _ in 0..<8 {
            directory.deleteLastPathComponent()
            guard directory.path != "/" else { break }
            if isCheckout(directory) { return directory.path }
        }
        return nil
    }()

    /// Where the setup scripts put the Python environments.
    static let environmentRoot = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        .appending(path: "Library/Application Support/SeoulLocalAgent/venvs", directoryHint: .isDirectory).path

    /// The scripts copied into the app bundle.
    static var bundledResources: String? { Bundle.main.resourceURL?.path }

    /// Every place `relativePath` may be, most specific first.
    static func candidates(for relativePath: String) -> [String] {
        var roots: [String] = []
        if relativePath.hasPrefix(".venv") { roots.append(environmentRoot) }
        if let checkout { roots.append(checkout) }
        if let bundledResources { roots.append(bundledResources) }
        if roots.isEmpty { roots.append(environmentRoot) }
        return roots.map { URL(fileURLWithPath: $0, isDirectory: true).appending(path: relativePath).path }
    }

    /// The first candidate that exists. When none does, the first candidate, so a
    /// message about a missing environment names where the setup script will put it.
    static func resolving(_ relativePath: String) -> String {
        let all = candidates(for: relativePath)
        return all.first { FileManager.default.fileExists(atPath: $0) } ?? all[0]
    }

    /// A setup script as the user should type it in Terminal: an absolute, quoted
    /// path, because an app installed from the `.dmg` has no `scripts/` folder to
    /// `cd` into.
    static func setupCommand(_ scriptName: String) -> String {
        "\"" + resolving("scripts/" + scriptName) + "\""
    }
}
