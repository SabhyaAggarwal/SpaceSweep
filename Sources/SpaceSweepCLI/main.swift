import Foundation
import CleanCore
#if canImport(AppKit)
import AppKit
import CoreServices
#endif

// spacesweep: the SpaceSweep engine on the command line, for scripts and AI agents (Claude Code etc.).
// It uses the same categories, scanners, risk labels and protected-folder checks as the app.

let deepCategoryIDs: Set<String> = ["files.large", "files.stale", "files.duplicates", "dev.artifacts", "apps.leftovers"]

// MARK: - Output helpers

let errHandle = FileHandle.standardError
func warn(_ s: String) { errHandle.write((s + "\n").data(using: .utf8)!) }
func fail(_ s: String, code: Int32 = 2) -> Never { warn("spacesweep: " + s); exit(code) }

func printJSON<T: Encodable>(_ value: T) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    enc.dateEncodingStrategy = .iso8601
    let data = try! enc.encode(value)
    print(String(data: data, encoding: .utf8)!)
}

func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s : s + String(repeating: " ", count: n - s.count) }
func lpad(_ s: String, _ n: Int) -> String { s.count >= n ? s : String(repeating: " ", count: n - s.count) + s }

// MARK: - Arguments

struct Args {
    var positional: [String] = []
    var flags: Set<String> = []
    var options: [String: [String]] = [:]

    /// Options that take a value. Everything else starting with "--" is a boolean flag.
    static let valued: Set<String> = ["--risk", "--older-than", "--min-size", "--path", "--paths-from", "--top", "--category"]

    init(_ argv: [String]) {
        var i = 0
        while i < argv.count {
            let a = argv[i]
            if a.hasPrefix("--") {
                var name = a, value: String? = nil
                if let eq = a.firstIndex(of: "=") { name = String(a[..<eq]); value = String(a[a.index(after: eq)...]) }
                if Args.valued.contains(name) {
                    if value == nil {
                        i += 1
                        guard i < argv.count else { fail("\(name) needs a value") }
                        value = argv[i]
                    }
                    options[name, default: []].append(value!)
                } else {
                    flags.insert(name)
                }
            } else if a == "-h" {
                flags.insert("--help")
            } else {
                positional.append(a)
            }
            i += 1
        }
    }

    func has(_ f: String) -> Bool { flags.contains(f) }
    func value(_ o: String) -> String? { options[o]?.last }
    func values(_ o: String) -> [String] { options[o] ?? [] }
}

func parseSize(_ s: String) -> Int64? {
    let t = s.trimmingCharacters(in: .whitespaces).uppercased().replacingOccurrences(of: "B", with: "")
    let units: [(String, Double)] = [("T", 1e12), ("G", 1e9), ("M", 1e6), ("K", 1e3)]
    for (u, m) in units where t.hasSuffix(u) {
        guard let n = Double(t.dropLast()) else { return nil }
        return Int64(n * m)
    }
    return Int64(t)
}

func parseRisk(_ s: String) -> RiskLevel {
    guard let r = RiskLevel(rawValue: s.lowercased()) else { fail("--risk must be safe, review or careful") }
    return r
}

func riskRank(_ r: RiskLevel) -> Int {
    switch r { case .safe: return 0; case .review: return 1; case .careful: return 2 }
}

// MARK: - Engine glue

/// The app's own settings (project folders, exclusions, thresholds), so the CLI finds the same things.
func loadSettings() -> ScanSettings {
    if let d = UserDefaults(suiteName: "dev.sabhya.SpaceSweep")?.data(forKey: "SpaceSweep.settings.v1"),
       let s = try? JSONDecoder().decode(ScanSettings.self, from: d) {
        return s
    }
    return ScanSettings()
}

func makeContext(_ settings: ScanSettings, verbose: Bool) -> ScanContext {
    var installed: (@Sendable (String) -> Bool)? = nil
    var lastUsed: (@Sendable (String) -> Date?)? = nil
    #if canImport(AppKit)
    installed = { id in
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) != nil
            || !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
    }
    lastUsed = { path in
        guard let item = MDItemCreate(nil, path as CFString) else { return nil }
        return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
    }
    #endif
    return ScanContext(settings: settings,
                       progress: { p in if verbose, !p.currentPath.isEmpty { warn("  … " + PathUtils.abbreviate(p.currentPath)) } },
                       isAppInstalled: installed,
                       lastUsedDate: lastUsed)
}

func resolveCategories(_ ids: [String], all: Bool) -> [CleanCategory] {
    if ids.isEmpty {
        return Catalog.available().filter { all || !deepCategoryIDs.contains($0.id) }
    }
    return ids.map { id in
        guard let c = Catalog.category(id) else { fail("unknown category '\(id)'. Run `spacesweep categories` for the list.") }
        return c
    }
}

func scan(_ c: CleanCategory, settings: ScanSettings, verbose: Bool) -> ScanResult? {
    if verbose { warn("scanning \(c.id)…") }
    do {
        return try ScanEngine.scan(c, context: makeContext(settings, verbose: verbose))
    } catch {
        warn("spacesweep: \(c.id): scan failed: \(error.localizedDescription)")
        return nil
    }
}

// MARK: - JSON shapes

struct CategoryOut: Encodable {
    let id, title, subtitle, group, risk, explanation: String
    let deep: Bool
    let paths: [String]
}

struct EntryOut: Encodable {
    let path: String
    let name: String
    let bytes: Int64
    let size: String
    let isDirectory: Bool
    let risk: String
    let lastUsed: Date?
    let modified: Date?
    let daysSinceLastUsed: Int?
    let note: String?
    init(_ e: FileEntry, fallbackRisk: RiskLevel) {
        path = e.path; name = e.name; bytes = e.size; size = ByteFormatter.string(e.size)
        isDirectory = e.isDirectory; risk = (e.risk ?? fallbackRisk).rawValue
        lastUsed = e.lastUsed; modified = e.modified; daysSinceLastUsed = e.daysSinceLastUsed(); note = e.note
    }
}

struct ScanOut: Encodable {
    let id, title, risk: String
    let bytes: Int64
    let size: String
    let items: Int
    let safeBytes: Int64
    let needsFullDiskAccess: Bool
    let deniedPaths: [String]
    let info: [String]
    let entries: [EntryOut]
}

struct DiskOut: Encodable {
    let totalBytes, freeBytes, usedBytes, purgeableBytes: Int64
    let total, free, used, purgeable: String
}

struct CleanOut: Encodable {
    struct Failure: Encodable { let path, message: String }
    let dryRun: Bool
    let permanently: Bool
    let planned: [EntryOut]
    let plannedBytes: Int64
    let removedBytes: Int64
    let removed: [String]
    let failed: [Failure]
}

// MARK: - Commands

func cmdCategories(_ a: Args) {
    let cats = Catalog.available()
    if a.has("--json") {
        printJSON(cats.map { CategoryOut(id: $0.id, title: $0.title, subtitle: $0.subtitle, group: $0.group.rawValue,
                                         risk: $0.risk.rawValue, explanation: $0.explanation,
                                         deep: deepCategoryIDs.contains($0.id), paths: $0.paths.filter(PathUtils.exists)) })
        return
    }
    for g in CategoryGroup.allCases {
        let inGroup = cats.filter { $0.group == g }
        if inGroup.isEmpty { continue }
        print("\n\(g.rawValue)")
        for c in inGroup {
            let deep = deepCategoryIDs.contains(c.id) ? " (deep)" : ""
            print("  \(pad(c.id, 26)) \(pad(c.risk.rawValue, 8)) \(c.title)\(deep)")
        }
    }
    print("\nRisk: safe = regenerated automatically; review = your files, look first; careful = data loss or re-download.")
    print("Deep categories walk large folders and run only when named or with `scan --all`.")
}

func cmdDisk(_ a: Args) {
    guard let u = DiskUsage.current() else { fail("could not read disk usage", code: 1) }
    if a.has("--json") {
        printJSON(DiskOut(totalBytes: u.total, freeBytes: u.free, usedBytes: u.used, purgeableBytes: u.purgeable,
                          total: ByteFormatter.string(u.total), free: ByteFormatter.string(u.free),
                          used: ByteFormatter.string(u.used), purgeable: ByteFormatter.string(u.purgeable)))
    } else {
        print("Free \(ByteFormatter.string(u.free)) of \(ByteFormatter.string(u.total)) (\(ByteFormatter.string(u.used)) used)")
        if u.purgeable > 0 { print("+ \(ByteFormatter.string(u.purgeable)) purgeable by macOS") }
    }
}

func cmdScan(_ a: Args) {
    let settings = loadSettings()
    let cats = resolveCategories(a.positional, all: a.has("--all"))
    let top = a.value("--top").flatMap(Int.init) ?? (a.has("--json") ? 50 : 5)
    var outs: [ScanOut] = []
    var grand: Int64 = 0, grandSafe: Int64 = 0
    for c in cats {
        guard let r = scan(c, settings: settings, verbose: a.has("--verbose")) else { continue }
        let sorted = r.entries.sorted { $0.size > $1.size }
        let safe = r.entries.filter { ($0.risk ?? c.risk) == .safe }.reduce(Int64(0)) { $0 + $1.size }
        grand += r.totalSize; grandSafe += safe
        outs.append(ScanOut(id: c.id, title: c.title, risk: c.risk.rawValue, bytes: r.totalSize,
                            size: ByteFormatter.string(r.totalSize), items: r.entries.count, safeBytes: safe,
                            needsFullDiskAccess: r.needsFullDiskAccess, deniedPaths: r.permissionDeniedPaths,
                            info: r.infoLines, entries: sorted.prefix(top).map { EntryOut($0, fallbackRisk: c.risk) }))
        if !a.has("--json") {
            if r.entries.isEmpty && !a.has("--verbose") { continue }
            print("\n\(pad(c.id, 26)) \(lpad(ByteFormatter.string(r.totalSize), 10))  \(r.entries.count) items  [\(c.risk.rawValue)]  \(c.title)")
            if r.needsFullDiskAccess { print("  ! some folders unreadable — grant Full Disk Access to your terminal") }
            for e in sorted.prefix(top) {
                let age = e.daysSinceLastUsed().map { "\($0)d" } ?? "—"
                print("    \(lpad(ByteFormatter.string(e.size), 10))  \(lpad(age, 6))  \((e.risk ?? c.risk).rawValue.prefix(1))  \(PathUtils.abbreviate(e.path))")
            }
            if sorted.count > top { print("    … \(sorted.count - top) more (use --top N or --json)") }
        }
    }
    if a.has("--json") {
        printJSON(outs.sorted { $0.bytes > $1.bytes })
    } else {
        print("\nFound \(ByteFormatter.string(grand)), of which \(ByteFormatter.string(grandSafe)) is marked safe.")
        print("Columns: size, days since last opened, risk (s/r/c), path.")
    }
}

func cmdClean(_ a: Args) {
    guard !a.positional.isEmpty else {
        fail("name the categories to clean, e.g. `spacesweep clean xcode.deriveddata`. Run `spacesweep categories` for ids.")
    }
    let settings = loadSettings()
    let maxRisk = a.value("--risk").map(parseRisk) ?? .safe
    let olderThan = a.value("--older-than").map { s -> Int in
        guard let n = Int(s.lowercased().replacingOccurrences(of: "d", with: "")) else { fail("--older-than takes days, e.g. 90") }
        return n
    }
    let minSize = a.value("--min-size").map { s -> Int64 in
        guard let n = parseSize(s) else { fail("--min-size takes a size like 500M or 2G") }
        return n
    }
    var onlyPaths = Set(a.values("--path").map { (PathUtils.expand($0) as NSString).standardizingPath })
    for file in a.values("--paths-from") {
        guard let text = try? String(contentsOfFile: PathUtils.expand(file), encoding: .utf8) else { fail("can't read \(file)") }
        for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            onlyPaths.insert((PathUtils.expand(line.trimmingCharacters(in: .whitespaces)) as NSString).standardizingPath)
        }
    }
    let yes = a.has("--yes")
    let permanent = a.has("--permanent")

    var planned: [(FileEntry, RiskLevel)] = []
    var seen = Set<String>()
    for c in resolveCategories(a.positional, all: true) {
        guard let r = scan(c, settings: settings, verbose: a.has("--verbose")) else { continue }
        for e in r.entries {
            let risk = e.risk ?? c.risk
            // Duplicate "originals" are the copies to keep; never select them automatically.
            if c.kind == .duplicates && risk == .careful && onlyPaths.isEmpty { continue }
            if !onlyPaths.isEmpty {
                guard onlyPaths.contains((e.path as NSString).standardizingPath) else { continue }
            } else if riskRank(risk) > riskRank(maxRisk) { continue }
            if let d = olderThan, (e.daysSinceLastUsed() ?? 0) < d { continue }
            if let m = minSize, e.size < m { continue }
            if seen.insert(e.path).inserted { planned.append((e, risk)) }
        }
    }
    if !onlyPaths.isEmpty {
        let found = Set(planned.map { ($0.0.path as NSString).standardizingPath })
        for p in onlyPaths.subtracting(found).sorted() {
            warn("spacesweep: skipping \(p): not in the scan results of the named categories")
        }
    }
    planned.sort { $0.0.size > $1.0.size }
    let plannedBytes = planned.reduce(Int64(0)) { $0 + $1.0.size }

    var report = CleanReport()
    if yes && !planned.isEmpty {
        report = Cleaner.remove(planned.map(\.0), permanently: permanent)
    }

    if a.has("--json") {
        printJSON(CleanOut(dryRun: !yes, permanently: permanent,
                           planned: planned.map { EntryOut($0.0, fallbackRisk: $0.1) }, plannedBytes: plannedBytes,
                           removedBytes: report.bytesFreed, removed: report.removed.map(\.path),
                           failed: report.failed.map { .init(path: $0.path, message: $0.message) }))
    } else if planned.isEmpty {
        print("Nothing matched: no scan results in those categories pass the filters. Nothing was deleted.")
    } else {
        for (e, risk) in planned.prefix(yes ? 20 : 200) {
            print("  \(lpad(ByteFormatter.string(e.size), 10))  \(risk.rawValue.prefix(1))  \(PathUtils.abbreviate(e.path))")
        }
        if planned.count > (yes ? 20 : 200) { print("  … \(planned.count - (yes ? 20 : 200)) more") }
        if !yes {
            print("\nDry run: \(planned.count) items, \(ByteFormatter.string(plannedBytes)). Nothing was deleted.")
            print("Add --yes to move them to the Trash\(permanent ? " (--permanent: delete for good)" : "").")
        } else {
            let verb = permanent ? "Deleted" : "Moved to Trash"
            print("\n\(verb): \(report.removed.count) items, \(ByteFormatter.string(report.bytesFreed)).")
            for f in report.failed { print("  failed: \(PathUtils.abbreviate(f.path)): \(f.message)") }
            if !permanent && report.bytesFreed > 0 { print("Space comes back when the Trash is emptied (`spacesweep empty-trash --yes`).") }
        }
    }
    if !report.failed.isEmpty { exit(1) }
}

func cmdEmptyTrash(_ a: Args) {
    let settings = loadSettings()
    guard let c = Catalog.category("sys.trash"), let r = scan(c, settings: settings, verbose: false) else {
        fail("could not read the Trash", code: 1)
    }
    guard a.has("--yes") else {
        print("The Trash holds \(r.entries.count) items, \(ByteFormatter.string(r.totalSize)).")
        print("Dry run. Add --yes to delete them permanently (this can't be undone).")
        return
    }
    let report = Cleaner.emptyTrash()
    print("Emptied the Trash: \(ByteFormatter.string(report.bytesFreed)) freed.")
    for f in report.failed { print("  failed: \(PathUtils.abbreviate(f.path)): \(f.message)") }
    if !report.failed.isEmpty { exit(1) }
}

let help = """
spacesweep: find and clean what's using your Mac's disk (the SpaceSweep app's engine).

Usage:
  spacesweep disk [--json]                     free / used space
  spacesweep categories [--json]               every category id, risk and what it is
  spacesweep scan [ID...] [--all] [--top N] [--json] [--verbose]
                                               scan categories (default: all quick ones;
                                               --all adds the slow deep scans)
  spacesweep clean ID... [filters] [--yes] [--permanent] [--json]
                                               remove scan results; DRY RUN unless --yes
      --risk safe|review|careful               highest risk to include (default: safe)
      --older-than DAYS                        only items not opened for DAYS
      --min-size SIZE                          only items at least SIZE (e.g. 500M, 2G)
      --path P (repeatable), --paths-from FILE only these exact paths from the scan
      --yes                                    actually do it (moves to the Trash)
      --permanent                              delete for good instead of the Trash
  spacesweep empty-trash [--yes]               empty the Trash (permanent; dry run unless --yes)
  spacesweep agent-guide                       how an AI agent should use this tool

Uses the SpaceSweep app's settings (project folders, exclusions). Protected folders such as
~/Documents or ~/Library are never deleted. Grant Full Disk Access to your terminal to scan
everything (System Settings > Privacy & Security > Full Disk Access).
"""

let agentGuide = """
# Using spacesweep as an agent

You are helping a person free disk space on their Mac. Follow this loop:

1. `spacesweep disk` — note free space before you start.
2. `spacesweep scan --json` — quick categories. Add `--all` (slow, minutes) when the person wants
   a thorough pass including large files, stale files, duplicates, project build folders and app
   leftovers. Each entry has path, bytes, risk, daysSinceLastUsed and a note.
3. Summarise for the person: biggest categories, what is safe, what needs a decision. Show sizes.
4. Clean in tiers, always dry-running first (no --yes) and showing the plan:
   - risk "safe" (caches, build products, logs): you may clean after a single OK for the batch:
     `spacesweep clean ID... --yes`
   - risk "review" (downloads, media, old files, leftovers): list the items and let the person
     choose; clean only the chosen ones with `--path` (or `--paths-from file`) plus
     `--risk review --yes`.
   - risk "careful" (backups, simulators, VMs, Docker, duplicate originals): never clean without
     the person naming the specific items. Use `--path ... --risk careful --yes`.
5. Items go to the Trash. Space returns only after `spacesweep empty-trash --yes`, which is
   permanent: ask first. Never use --permanent unless the person asks for it.
6. `spacesweep disk` again and report how much was freed.

Rules: never invent paths (clean only paths from scan output); if a scan says
needsFullDiskAccess, tell the person how to grant Full Disk Access to their terminal app;
exit code 1 from clean means some items failed (see "failed" in --json output).
"""

// MARK: - Main

var argv = Array(CommandLine.arguments.dropFirst())
let command = argv.isEmpty ? "help" : argv.removeFirst()
let args = Args(argv)
if args.has("--help") && command != "help" { print(help); exit(0) }

switch command {
case "disk": cmdDisk(args)
case "categories", "list": cmdCategories(args)
case "scan": cmdScan(args)
case "clean": cmdClean(args)
case "empty-trash": cmdEmptyTrash(args)
case "agent-guide": print(agentGuide)
case "help", "--help", "-h": print(help)
case "version", "--version": print("spacesweep 1.0.0")
default: fail("unknown command '\(command)'. Run `spacesweep help`.")
}
