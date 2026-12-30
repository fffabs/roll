import Foundation
import RollKit

/// A sheet that was torn off, kept so nothing you wrote is lost by tossing it.
struct TornSheet: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    var text: String
    var sheets: Int
    var pen: String
    var index: Int

    var title: String {
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? "Blank sheet"
        return line.count > 38 ? line.prefix(36).trimmingCharacters(in: .whitespaces) + "…" : line
    }
    var fileName: String {
        let s = title.components(separatedBy: CharacterSet(charactersIn: "/:\\\""))
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return s.isEmpty ? "Sheet" : s
    }
}

/// Settings, the draft on the roll, and torn sheets.
@MainActor final class Store {
    private let d: UserDefaults
    private let folder: URL?
    static let keep = 30

    /// Tests pass their own defaults and folder so they never touch your notes.
    init(defaults: UserDefaults = .standard, folder: URL? = nil) {
        d = defaults; self.folder = folder
        d.register(defaults: ["side": Side.right.rawValue, "hang": Hang.over.rawValue, "pen": Pen.felt.rawValue, "sounds": true, "notch": false,
                              "height": 0.86, "remaining": PaperSpec.sheetsPerRoll, "perforation": 1, "draft": ""])
    }

    var side: Side { get { Side(rawValue: d.string(forKey: "side") ?? "") ?? .right } set { d.set(newValue.rawValue, forKey: "side") } }
    var hang: Hang { get { Hang(rawValue: d.string(forKey: "hang") ?? "") ?? .over } set { d.set(newValue.rawValue, forKey: "hang") } }
    /// Paper comes out of the notch instead of off a roll at the side.
    var notch: Bool { get { d.bool(forKey: "notch") } set { d.set(newValue, forKey: "notch") } }
    var pen: Pen { get { Pen(rawValue: d.string(forKey: "pen") ?? "") ?? .felt } set { d.set(newValue.rawValue, forKey: "pen") } }
    var sounds: Bool { get { d.bool(forKey: "sounds") } set { d.set(newValue, forKey: "sounds") } }
    /// Height of the roll as a fraction of the usable display.
    var height: Double { get { d.double(forKey: "height") } set { d.set(newValue, forKey: "height") } }
    var remaining: Int { get { max(0, min(PaperSpec.sheetsPerRoll, d.integer(forKey: "remaining"))) } set { d.set(newValue, forKey: "remaining") } }
    var perforation: Int { get { d.integer(forKey: "perforation") } set { d.set(newValue, forKey: "perforation") } }
    var draft: String { get { d.string(forKey: "draft") ?? "" } set { d.set(newValue, forKey: "draft") } }
    var welcomed: Bool { get { d.bool(forKey: "welcomed") } set { d.set(newValue, forKey: "welcomed") } }

    private var file: URL? {
        if let folder { return folder.appendingPathComponent("torn-sheets.json") }
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        let dir = base.appendingPathComponent("Roll", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("torn-sheets.json")
    }
    private(set) lazy var torn: [TornSheet] = {
        guard let file, let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([TornSheet].self, from: data)) ?? []
    }()
    private func save() { if let file, let data = try? JSONEncoder().encode(torn) { try? data.write(to: file, options: .atomic) } }

    func add(_ s: TornSheet) {
        guard !s.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        torn.removeAll { $0.text == s.text }
        torn.insert(s, at: 0); torn = Array(torn.prefix(Store.keep)); save()
    }
    /// Puts a sheet in the Trash as a text file and forgets it here. It can be put back from the Trash.
    /// If that fails the sheet stays in Torn Sheets.
    func trash(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let title = TornSheet(text: text, sheets: 1, pen: "", index: 0).fileName
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Roll-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent(title + ".txt")
            try text.write(to: file, atomically: true, encoding: .utf8)
            try recycle(file)
            torn.removeAll { $0.text == text }; save()
        } catch { NSLog("Roll could not move a sheet to the Trash: \(error.localizedDescription)") }
    }
    /// Tests replace this so nothing lands in your Trash.
    var recycle: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    func clearTorn() { torn = []; save() }
}
