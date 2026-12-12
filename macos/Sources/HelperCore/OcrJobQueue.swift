import Foundation
import Security

public struct OcrJobInput: Sendable {
    public let pages: [PageImage]
    public let languages: [String]
    /// fake:ocr only: the text of each page, which FakeOcrEngine writes into the result.
    public let fakeTexts: [String]?
    public let createdAt: Date
}

/// Makes one searchable PDF. Throws when no searchable PDF could be made at all (the job then answers 500).
public protocol OcrEngine: Sendable {
    func makeSearchable(_ input: OcrJobInput) async throws -> Data
    /// A finished PDF (a network scanner's scan) with its text added; `languages` are protocol codes.
    func addText(toPdf pdf: Data, languages: [String]) async throws -> Data
}

extension OcrEngine {
    /// Vision over each page of the PDF, the page itself unchanged (`ButtonScanText`).
    public func addText(toPdf pdf: Data, languages: [String]) async throws -> Data {
        try await ButtonScanText.searchable(pdf, languages: languages)
    }
}

public enum OcrJobStatus: Equatable, Sendable {
    case pending(state: String, position: Int)
    case done(name: String, pages: Int, pdf: Data)
    case failed(String)
    case unknown
}

/// PROTOCOL.md "Background OCR": jobs run one at a time, live on disk until fetched (at most 7 days), and
/// resume after a restart. Layout: <root>/<id>/meta.json, page-<n>.img (or input.pdf), result.pdf.
/// A job is made either from scanned pages (the helper's own scanners) or from a finished PDF (0.11.0: a scanner on a
/// scanix500 server, whose scan comes without text; the helper adds it instead of the server's ocrmypdf).
public actor OcrJobQueue {
    public static let retention: TimeInterval = 7 * 24 * 3600
    public static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/dossiary-scan-helper/ocr-jobs")
    }

    struct Meta: Codable {
        var name: String
        var pages: Int
        var dpis: [Int]
        var languages: [String]
        var fakeTexts: [String]?
        var createdAt: Date
        var sequence: Int
        var state: String       // "queued", "done", "failed"
        var message: String?
        /// "pdf" for a job made from a finished PDF (input.pdf); nil for scanned pages.
        var source: String?
    }

    private let root: URL
    private let engine: OcrEngine
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    private let makeID: @Sendable () -> String
    private var order: [String] = []   // unfinished jobs, oldest first; order[0] runs
    private var running: String?
    private var nextSequence = 0
    private var started = false
    private var worker: Task<Void, Never>?
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    public init(root: URL, engine: OcrEngine, now: @escaping @Sendable () -> Date = { Date() },
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.init(root: root, engine: engine, now: now, log: log, newID: { OcrJobQueue.newID() })
    }

    /// Tests pass their own id source.
    init(root: URL, engine: OcrEngine, now: @escaping @Sendable () -> Date = { Date() },
         log: @escaping @Sendable (String) -> Void = { _ in }, newID: @escaping @Sendable () -> String) {
        self.root = root; self.engine = engine; self.now = now; self.log = log; self.makeID = newID
    }

    public static func isValidID(_ id: String) -> Bool {
        id.count >= 22 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    static func newID() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            bytes = bytes.map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func dir(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    private func readMeta(_ id: String) -> Meta? {
        guard let data = try? Data(contentsOf: dir(id).appendingPathComponent("meta.json")) else { return nil }
        return try? JSONDecoder().decode(Meta.self, from: data)
    }

    private func writeMeta(_ meta: Meta, _ id: String) throws {
        try JSONEncoder().encode(meta).write(to: dir(id).appendingPathComponent("meta.json"), options: .atomic)
    }

    private func remove(_ id: String) { try? FileManager.default.removeItem(at: dir(id)) }

    /// Scanned personal documents: only the user may read them.
    private static let ownerOnly: [FileAttributeKey: Any] = [.posixPermissions: 0o700]

    private func expired(_ meta: Meta) -> Bool { now().timeIntervalSince(meta.createdAt) > OcrJobQueue.retention }

    /// Loads jobs left from an earlier run: drops expired ones and resumes unfinished ones in their order.
    /// Idempotent; submit and fetch start the queue themselves, so earlier jobs always keep their place.
    public func start() { ensureStarted() }

    private func ensureStarted() {
        guard !started else { return }
        started = true
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                 attributes: OcrJobQueue.ownerOnly)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        var unfinished: [(Int, String)] = []
        for id in names where OcrJobQueue.isValidID(id) {
            guard let meta = readMeta(id), !expired(meta) else { remove(id); continue }
            nextSequence = max(nextSequence, meta.sequence + 1)
            if meta.state == "queued" { unfinished.append((meta.sequence, id)) }
        }
        order = unfinished.sorted { $0.0 < $1.0 }.map(\.1)
        if !order.isEmpty { log("Resuming \(order.count) text recognition job(s).") }
        kick()
    }

    public func submit(pages: [PageImage], name: String, languages: [String], fakeTexts: [String]?) throws -> String {
        ensureStarted()
        let id = makeID()
        let folder = dir(id)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: OcrJobQueue.ownerOnly)
        // Not withIntermediateDirectories: an id that already exists throws instead of writing into that job.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: OcrJobQueue.ownerOnly)
        do {
            for (index, page) in pages.enumerated() {
                try page.data.write(to: folder.appendingPathComponent("page-\(index + 1).img"))
            }
            let meta = Meta(name: name, pages: pages.count, dpis: pages.map(\.dpi), languages: languages,
                            fakeTexts: fakeTexts, createdAt: now(), sequence: nextSequence, state: "queued", message: nil)
            try writeMeta(meta, id)
        } catch {
            remove(id)
            throw error
        }
        nextSequence += 1
        order.append(id)
        log("Text recognition job \(id.prefix(6))… queued for \(name).")
        kick()
        return id
    }

    /// A job that adds the text to a finished PDF of `pages` pages.
    public func submit(pdf: Data, name: String, pages: Int, languages: [String]) throws -> String {
        ensureStarted()
        let id = makeID()
        let folder = dir(id)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: OcrJobQueue.ownerOnly)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: OcrJobQueue.ownerOnly)
        do {
            try pdf.write(to: folder.appendingPathComponent("input.pdf"))
            let meta = Meta(name: name, pages: pages, dpis: [], languages: languages, fakeTexts: nil, createdAt: now(),
                            sequence: nextSequence, state: "queued", message: nil, source: "pdf")
            try writeMeta(meta, id)
        } catch {
            remove(id)
            throw error
        }
        nextSequence += 1
        order.append(id)
        log("Text recognition job \(id.prefix(6))… queued for \(name).")
        kick()
        return id
    }

    public func fetch(_ id: String) -> OcrJobStatus {
        ensureStarted()
        guard OcrJobQueue.isValidID(id), let meta = readMeta(id) else { return .unknown }
        if expired(meta) {
            order.removeAll { $0 == id && $0 != running }
            if running != id { remove(id) }
            return .unknown
        }
        switch meta.state {
        case "done":
            guard let pdf = try? Data(contentsOf: dir(id).appendingPathComponent("result.pdf")) else {
                remove(id); return .failed("The searchable PDF went missing.")
            }
            remove(id)
            return .done(name: meta.name, pages: meta.pages, pdf: pdf)
        case "failed":
            remove(id)
            return .failed(meta.message ?? "Text recognition failed.")
        default:
            // Queued on disk but nothing will run it (its final write failed, or another queue wrote it):
            // answering 202 would keep the client waiting forever.
            guard id == running || order.contains(id) else { remove(id); return .unknown }
            let position = order.firstIndex(of: id) ?? 0
            return .pending(state: id == running ? "running" : "queued", position: position)
        }
    }

    /// Tests only: returns once no job is queued or running.
    public func waitUntilIdle() async {
        if worker == nil && order.isEmpty { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    private func kick() {
        guard worker == nil, !order.isEmpty else { return }
        worker = Task { await self.runAll() }
    }

    private func runAll() async {
        while let id = order.first {
            running = id
            await runOne(id)
            running = nil
            order.removeAll { $0 == id }
            expireFinished()
        }
        worker = nil
        let waiters = idleWaiters
        idleWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func runOne(_ id: String) async {
        guard let meta = readMeta(id), meta.state == "queued" else { return }
        if meta.source == "pdf" { await runPdf(meta, id) } else { await runPages(meta, id) }
    }

    private func runPdf(_ meta: Meta, _ id: String) async {
        var meta = meta
        let folder = dir(id)
        guard let input = try? Data(contentsOf: folder.appendingPathComponent("input.pdf")) else {
            meta.state = "failed"; meta.message = "The scan of this job went missing."
            finish(meta, id); return
        }
        let engine = self.engine, languages = meta.languages
        await complete(&meta, id) {
            try await Task.detached(priority: .utility) { try await engine.addText(toPdf: input, languages: languages) }.value
        }
        guard meta.state != "queued" else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent("input.pdf"))
    }

    private func runPages(_ meta: Meta, _ id: String) async {
        var meta = meta
        let folder = dir(id)
        var pages: [PageImage] = []
        for index in 0..<meta.pages {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("page-\(index + 1).img")) else {
                meta.state = "failed"; meta.message = "A scanned page of this job went missing."
                finish(meta, id); return
            }
            pages.append(PageImage(data: data, dpi: meta.dpis[safe: index] ?? 300))
        }
        let input = OcrJobInput(pages: pages, languages: meta.languages, fakeTexts: meta.fakeTexts,
                                createdAt: meta.createdAt)
        let engine = self.engine
        await complete(&meta, id) {
            // Off the actor, so fetch() keeps answering while the engine works.
            try await Task.detached(priority: .utility) { try await engine.makeSearchable(input) }.value
        }
        guard meta.state != "queued" else { return }
        for index in 0..<meta.pages {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent("page-\(index + 1).img"))
        }
    }

    /// Runs `work`, writes its PDF as the result and the job's final state. `meta.state` stays "queued" when the job
    /// expired meanwhile or its state couldn't be saved (the job is gone then), so the caller leaves its inputs alone.
    private func complete(_ meta: inout Meta, _ id: String, _ work: () async throws -> Data) async {
        let folder = dir(id)
        var final = meta
        do {
            let pdf = try await work()
            try pdf.write(to: folder.appendingPathComponent("result.pdf"), options: .atomic)
            final.state = "done"
            log("Text recognition job \(id.prefix(6))… done.")
        } catch {
            final.state = "failed"
            final.message = (error as? ProtocolError)?.message ?? "Text recognition failed: \(error.localizedDescription)"
            log("Text recognition job \(id.prefix(6))… failed: \(final.message ?? "")")
        }
        guard FileManager.default.fileExists(atPath: folder.path) else { return }  // expired meanwhile
        guard finish(final, id) else { return }
        meta = final
    }

    /// Writes the job's final state. If that fails the job is removed, so the client gets 404 and falls back
    /// to its own text recognition instead of waiting on a job that stays "queued" forever.
    @discardableResult
    private func finish(_ meta: Meta, _ id: String) -> Bool {
        do { try writeMeta(meta, id); return true } catch {
            log("Text recognition job \(id.prefix(6))… couldn't be saved: \(error.localizedDescription)")
            remove(id)
            return false
        }
    }

    private func expireFinished() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for id in names where OcrJobQueue.isValidID(id) && id != running {
            if let meta = readMeta(id), expired(meta) { order.removeAll { $0 == id }; remove(id) }
        }
    }
}
