import AppKit
import Combine
import Darwin

// Connecting Gemini CLI and Antigravity to Search, from Settings, one step at
// a time.
//
// Gemini and Antigravity can reach Search two ways: through `gweb`, the native
// Swift CLI bundled in Contents/MacOS/gweb (linked into ~/.local/bin/gweb), or
// through Search's MCP server, mcp/search_mcp.py (in Contents/Resources), run
// with `--profile gemini` (5 typed compound tools) or `--profile full` (all 21
// tools). Settings › General shows, beside Claude Code, what is on this Mac and
// lets you link `gweb`, register the MCP server, copy ready-to-paste JSON, or
// link the `gemini-in-search` skill.
//
// Nothing here runs on its own: every step is a button, or a look that changes
// nothing. Writes are atomic, unrelated user keys and foreign entries are never
// overwritten, and a test world keeps its own files under Store.folder so it
// never touches your real ~/.gemini or ~/.local/bin.

@MainActor
final class GeminiLink: ObservableObject {
    static let shared = GeminiLink()

    typealias Step = ClaudeLink.Step

    /// Which MCP tool surface to configure or copy.
    enum Profile: String, CaseIterable, Identifiable {
        case gemini, full

        var id: String { rawValue }

        var title: String {
            switch self {
            case .gemini: return "Gemini · 5 tools"
            case .full: return "Full · 21 tools"
            }
        }
    }

    @Published var profile: Profile = .gemini {
        didSet {
            guard profile != oldValue else { return }
            if checkedProfile != profile { connection = .unknown }
            readRegistration()
        }
    }

    @Published private(set) var environment: Step = .unknown
    @Published private(set) var cli: Step = .unknown
    @Published private(set) var mcp: Step = .unknown
    @Published private(set) var skill: Step = .unknown
    @Published private(set) var connection: Step = .unknown
    /// Installing, registering or checking, so the buttons wait.
    @Published private(set) var busy = false
    /// Looking at the steps again.
    @Published private(set) var looking = false

    /// ~/.local/bin/gweb exists and is not a symlink: left alone.
    @Published private(set) var cliForeign = false
    /// ~/.local/bin/gweb is a symlink (possibly stale or broken).
    @Published private(set) var cliLinked = false

    /// Gemini CLI's ~/.gemini/settings.json has a non-Search entry under our name.
    @Published private(set) var geminiForeign = false
    @Published private(set) var geminiRegistered = false
    @Published private(set) var geminiCurrent = false

    /// Antigravity's mcp_config.json has a non-Search entry under our name.
    @Published private(set) var antigravityForeign = false
    @Published private(set) var antigravityRegistered = false
    @Published private(set) var antigravityCurrent = false

    /// Global skill destination exists and is not a symlink: left alone.
    @Published private(set) var skillForeign = false
    @Published private(set) var skillLinked = false

    private(set) var geminiPath: String?
    private(set) var agyPath: String?
    private(set) var pythonPath: String?
    private(set) var hasAntigravity = false
    private(set) var hasGeminiSettings = false
    private var localBinOnPath = true
    private var checkedProfile: Profile?

    private struct Registration {
        let label: String
        let file: URL
        let command: String
        let args: [String]
        let env: [String: String]
        let isOurs: Bool
        let foreign: Bool
        let missingScript: String?
        let otherScript: String?
        let missingCommand: Bool
        let registeredProfile: Profile

        var matchesCurrentScript: Bool {
            !foreign && missingScript == nil && otherScript == nil && !missingCommand
        }
    }

    /// What Gemini/Antigravity call Search: "search" for the browser you use,
    /// and a name of its own for a test world.
    static var name: String { ClaudeLink.name }

    /// The MCP server script, inside the app or beside the repo source.
    static var script: URL? { ClaudeLink.script }

    /// The repository root when running from a source checkout.
    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// The bundled `gweb` executable inside Search.app/Contents/MacOS/gweb,
    /// or the repo build when running from a development build.
    static var gwebBinary: URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let exec = Bundle.main.executableURL {
            candidates.append(exec.deletingLastPathComponent().appendingPathComponent("gweb"))
        }
        candidates += [
            repoRoot.appendingPathComponent(".build/release/gweb"),
            repoRoot.appendingPathComponent(".build/debug/gweb"),
            repoRoot.appendingPathComponent("build/Search.app/Contents/MacOS/gweb"),
            repoRoot.appendingPathComponent("gweb"),
        ]
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }?.standardizedFileURL
    }

    /// Where `gweb` is linked for Terminal and shell agents.
    static var gwebLink: URL {
        if Store.testing {
            return Store.file("local-bin").appendingPathComponent("gweb")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/bin/gweb")
    }

    /// Gemini CLI's global user settings file (isolated in test worlds).
    static var geminiSettingsFile: URL {
        if Store.testing {
            return Store.file("gemini-config").appendingPathComponent("settings.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/settings.json")
    }

    /// Antigravity's global MCP config file (isolated in test worlds).
    static var antigravityConfigFile: URL {
        if Store.testing {
            return Store.file("antigravity-config").appendingPathComponent("mcp_config.json")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let global = home.appendingPathComponent(".gemini/config/mcp_config.json")
        let ide = home.appendingPathComponent(".gemini/antigravity/mcp_config.json")
        let cliDir = home.appendingPathComponent(".gemini/antigravity-cli")
        let fm = FileManager.default
        if fm.fileExists(atPath: global.path) { return global }
        if fm.fileExists(atPath: ide.path), !fm.fileExists(atPath: cliDir.path) { return ide }
        return global
    }

    /// Secondary Antigravity config checked read-only so existing IDE setups
    /// are detected even when Antigravity CLI is also installed.
    private static var antigravitySecondaryConfigFile: URL? {
        guard !Store.testing else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let ide = home.appendingPathComponent(".gemini/antigravity/mcp_config.json")
        guard ide.standardizedFileURL != antigravityConfigFile.standardizedFileURL,
              FileManager.default.fileExists(atPath: ide.path) else { return nil }
        return ide
    }

    /// The `gemini-in-search` skill markdown file, inside the app bundle or repo.
    static var skillFile: URL? {
        let fm = FileManager.default
        if let flat = Bundle.main.url(forResource: "gemini-in-search-SKILL", withExtension: "md") {
            return flat.standardizedFileURL
        }
        if let bundled = Bundle.main.url(forResource: "SKILL", withExtension: "md", subdirectory: "gemini-in-search") {
            return bundled.standardizedFileURL
        }
        if let resources = Bundle.main.resourceURL {
            for rel in ["gemini-in-search-SKILL.md", "skills/gemini-in-search/SKILL.md", "gemini-in-search/SKILL.md"] {
                let url = resources.appendingPathComponent(rel)
                if fm.fileExists(atPath: url.path) { return url.standardizedFileURL }
            }
        }
        let source = repoRoot.appendingPathComponent("skill/gemini-in-search/SKILL.md")
        return fm.fileExists(atPath: source.path) ? source.standardizedFileURL : nil
    }

    /// True when `skillFile` lives inside a dedicated `gemini-in-search/` folder
    /// (as opposed to the flat bundled `gemini-in-search-SKILL.md` resource).
    private static var skillIsDirectory: Bool {
        skillFile?.lastPathComponent == "SKILL.md"
    }

    /// The `gemini-in-search` skill folder when directory-backed.
    static var skillDirectory: URL? {
        guard skillIsDirectory else { return nil }
        return skillFile?.deletingLastPathComponent()
    }

    /// Where installing the skill links it (isolated in test worlds).
    static var skillInstallLink: URL {
        if Store.testing {
            return Store.file("gemini-skills").appendingPathComponent("gemini-in-search")
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/config/skills/gemini-in-search")
    }

    /// Locations where Antigravity or Gemini agents discover global skills.
    private static var skillLocations: [URL] {
        if Store.testing { return [skillInstallLink] }
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent(".gemini/config/skills/gemini-in-search"),
            home.appendingPathComponent(".agents/skills/gemini-in-search"),
            home.appendingPathComponent(".gemini/skills/gemini-in-search"),
        ]
    }

    /// Path string copied by "Copy path" for the `gemini-in-search` skill.
    var skillReference: String {
        GeminiLink.skillFile?.path
            ?? GeminiLink.repoRoot.appendingPathComponent("skill/gemini-in-search/SKILL.md").path
    }

    /// What to ask Gemini once it is connected.
    static let firstAsk = "What tabs do I have open in Search?"

    /// Ready-to-merge server object for `mcpServers[name]`.
    func mcpServerEntry(for chosen: Profile? = nil) -> [String: Any] {
        let selected = chosen ?? profile
        let python = pythonPath ?? "python3"
        let script = GeminiLink.script?.path ?? "/path/to/Search/mcp/search_mcp.py"
        var env: [String: String] = ["SEARCH_MCP_FROM": "gemini"]
        if let world = Store.world { env["SEARCH_WORLD"] = world }
        return [
            "command": python,
            "args": [script, "--profile", selected.rawValue],
            "env": env,
        ]
    }

    /// Ready-to-paste JSON snippet for `~/.gemini/config/mcp_config.json` or
    /// `~/.gemini/settings.json`.
    func mcpJSON(for chosen: Profile? = nil) -> String {
        let root: [String: Any] = ["mcpServers": [GeminiLink.name: mcpServerEntry(for: chosen)]]
        guard let data = try? JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// The `gemini mcp add` command for anyone who would rather paste it into Terminal.
    func geminiCommand(for chosen: Profile? = nil) -> String {
        let selected = chosen ?? profile
        let python = pythonPath ?? "python3"
        let script = GeminiLink.script?.path ?? "/path/to/Search/mcp/search_mcp.py"
        let world = Store.world.map { " -e SEARCH_WORLD=\($0)" } ?? ""
        return "gemini mcp add -s user -e SEARCH_MCP_FROM=gemini\(world) \(GeminiLink.name) \(ClaudeLink.quoted(python)) \(ClaudeLink.quoted(script)) --profile \(selected.rawValue)"
    }

    // MARK: - looking

    /// Every step looked at again. Changes nothing.
    func refresh() {
        guard !busy, !looking else { return }
        if environment == .unknown { environment = .checking }
        if cli == .unknown { cli = .checking }
        if mcp == .unknown { mcp = .checking }
        if skill == .unknown { skill = .checking }
        looking = true
        Task {
            await look()
            looking = false
        }
    }

    private func look() async {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let fm = FileManager.default
        let agyDir = home.appendingPathComponent(".gemini/antigravity-cli").path
        let agyIdeDir = home.appendingPathComponent(".gemini/antigravity").path
        let agyConfig = home.appendingPathComponent(".gemini/config/mcp_config.json").path
        let settingsPath = GeminiLink.geminiSettingsFile.path

        let shellPath = await GeminiLink.shellSearchPath()
        let expectedBin = home.appendingPathComponent(".local/bin").resolvingSymlinksInPath().path
        localBinOnPath = shellPath.contains {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().path == expectedBin
        }

        agyPath = await GeminiLink.findBinary("agy", extra: [
            "\(home.path)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/Applications/Antigravity.app/Contents/Resources/app/bin/agy",
        ])
        geminiPath = await GeminiLink.findBinary("gemini", extra: [
            "\(home.path)/.local/bin/gemini",
            "/opt/homebrew/bin/gemini",
            "/usr/local/bin/gemini",
            "\(home.path)/.npm-global/bin/gemini",
            "\(home.path)/.bun/bin/gemini",
        ])

        hasAntigravity = agyPath != nil
            || fm.fileExists(atPath: agyDir)
            || fm.fileExists(atPath: agyIdeDir)
            || fm.fileExists(atPath: agyConfig)
        hasGeminiSettings = fm.fileExists(atPath: settingsPath)

        var foundParts: [String] = []
        if let agy = agyPath {
            foundParts.append("Antigravity at \(GeminiLink.tilde(agy))")
        } else if hasAntigravity {
            foundParts.append("Antigravity (~/.gemini/antigravity-cli)")
        }
        if let gemini = geminiPath {
            let version = await GeminiLink.run(gemini, ["--version"], timeout: 8)
            let num = version.map { GeminiLink.firstLine($0.out).split(separator: " ").last.map(String.init) ?? "" } ?? ""
            if !num.isEmpty, num.first?.isNumber == true {
                foundParts.append("Gemini CLI \(num), at \(GeminiLink.tilde(gemini))")
            } else {
                foundParts.append("Gemini CLI at \(GeminiLink.tilde(gemini))")
            }
        } else if hasGeminiSettings {
            foundParts.append("Gemini settings at \(GeminiLink.tilde(settingsPath))")
        }

        if foundParts.isEmpty {
            environment = .missing("Neither Antigravity nor Gemini CLI was found on this Mac — you can still install gweb or copy the MCP config below")
        } else {
            environment = .done(foundParts.joined(separator: " · "))
        }

        if let found = await GeminiLink.findPython() {
            pythonPath = found.path
        } else {
            pythonPath = nil
        }

        readCLI()
        readRegistration()
        readSkill()
    }

    /// Inspects `~/.local/bin/gweb` without modifying anything.
    private func readCLI() {
        cliForeign = false
        cliLinked = false
        guard let binary = GeminiLink.gwebBinary else {
            cli = .missing("gweb isn't built in this copy yet — run ./build.sh to bundle it")
            return
        }
        let link = GeminiLink.gwebLink
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: link.path) else {
            cli = .missing("Not linked at \(GeminiLink.tilde(link.path)) yet")
            return
        }
        guard (attrs[.type] as? FileAttributeType) == .typeSymbolicLink else {
            cliForeign = true
            cli = .warning("\(GeminiLink.tilde(link.path)) already exists and isn't a symlink — left alone")
            return
        }
        cliLinked = true
        guard let target = GeminiLink.symlinkTarget(at: link) else {
            cli = .warning("Unreadable symlink at \(GeminiLink.tilde(link.path)) — Update points it at this Search")
            return
        }
        if !fm.isExecutableFile(atPath: target.path) {
            cli = .warning("Broken link at \(GeminiLink.tilde(link.path)) — Update points it at this Search")
        } else if target.resolvingSymlinksInPath() != binary.resolvingSymlinksInPath() {
            cli = .warning("Points at another copy: \(GeminiLink.tilde(target.path)) — Update points it at this Search")
        } else if !Store.testing, !localBinOnPath {
            cli = .done("Linked at \(GeminiLink.tilde(link.path)) — add ~/.local/bin to your shell PATH")
        } else {
            cli = .done("Linked at \(GeminiLink.tilde(link.path))")
        }
    }

    /// Inspects Gemini CLI and Antigravity MCP config files without modifying them.
    private func readRegistration() {
        geminiForeign = false
        geminiRegistered = false
        geminiCurrent = false
        antigravityForeign = false
        antigravityRegistered = false
        antigravityCurrent = false

        guard GeminiLink.script != nil else {
            mcp = .warning("Search's MCP connector (search_mcp.py) wasn't found in this build")
            return
        }

        let gem = inspectConfig(GeminiLink.geminiSettingsFile, label: "Gemini CLI")
        var agy = inspectConfig(GeminiLink.antigravityConfigFile, label: "Antigravity")
        if agy == nil, let secondary = GeminiLink.antigravitySecondaryConfigFile {
            agy = inspectConfig(secondary, label: "Antigravity")
        }

        if let gem {
            geminiForeign = gem.foreign
            geminiRegistered = !gem.foreign
            geminiCurrent = gem.matchesCurrentScript && gem.registeredProfile == profile
        }
        if let agy {
            antigravityForeign = agy.foreign
            antigravityRegistered = !agy.foreign
            antigravityCurrent = agy.matchesCurrentScript && agy.registeredProfile == profile
        }

        if pythonPath == nil {
            mcp = .missing("Search's MCP connector runs on Python 3, which comes with Apple's command line tools")
            return
        }

        let entries = [agy, gem].compactMap { $0 }
        guard !entries.isEmpty else {
            mcp = .missing("Not added yet — connect below or copy the MCP JSON")
            return
        }

        if let foreign = entries.first(where: { $0.foreign }) {
            mcp = .warning("\(foreign.label) already has a server named “\(GeminiLink.name)” in \(GeminiLink.tilde(foreign.file.path)) that isn't Search's — left alone")
            return
        }
        if let broken = entries.first(where: { $0.missingScript != nil }) {
            mcp = .warning("Added in \(broken.label), but points at a file that's gone: \(GeminiLink.tilde(broken.missingScript ?? ""))")
            return
        }
        if let badCmd = entries.first(where: { $0.missingCommand }) {
            mcp = .warning("Added in \(badCmd.label), but what runs it is gone: \(badCmd.command)")
            return
        }
        if let stale = entries.first(where: { $0.otherScript != nil }) {
            mcp = .warning("Added in \(stale.label), but runs another copy: \(GeminiLink.tilde(stale.otherScript ?? "")) — Update makes it this Search's")
            return
        }

        let matching = entries.filter { $0.registeredProfile == profile }
        if matching.count == entries.count {
            let names = entries.map(\.label).joined(separator: " and ")
            mcp = .done("Added to \(names) (\(profile.title))")
        } else {
            let mismatch = entries.first { $0.registeredProfile != profile }!
            mcp = .warning("Added to \(mismatch.label) (\(mismatch.registeredProfile.title)) — Update switches it to \(profile.title)")
        }
    }

    /// Reads one JSON config file and evaluates its `mcpServers[name]` entry.
    private func inspectConfig(_ file: URL, label: String) -> Registration? {
        guard let data = try? Data(contentsOf: file),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = json["mcpServers"] as? [String: Any],
              let entry = servers[GeminiLink.name] as? [String: Any]
        else { return nil }

        let command = entry["command"] as? String ?? ""
        let args = entry["args"] as? [String] ?? []
        let env = entry["env"] as? [String: String] ?? [:]

        guard let theirs = args.first(where: { $0.hasSuffix("search_mcp.py") }) else {
            return Registration(
                label: label, file: file, command: command, args: args, env: env,
                isOurs: false, foreign: true, missingScript: nil, otherScript: nil,
                missingCommand: false, registeredProfile: .full
            )
        }

        let fm = FileManager.default
        let missingScript = fm.fileExists(atPath: theirs) ? nil : theirs
        let ours = GeminiLink.script.map {
            URL(fileURLWithPath: theirs).resolvingSymlinksInPath() == $0.resolvingSymlinksInPath()
        } ?? false
        let otherScript = (missingScript == nil && !ours) ? theirs : nil
        let missingCommand = !fm.isExecutableFile(atPath: command) && !command.hasPrefix("python")
        let detectedProfile = GeminiLink.profileFrom(args: args, env: env)

        return Registration(
            label: label, file: file, command: command, args: args, env: env,
            isOurs: true, foreign: false, missingScript: missingScript, otherScript: otherScript,
            missingCommand: missingCommand, registeredProfile: detectedProfile
        )
    }

    private static func profileFrom(args: [String], env: [String: String]) -> Profile {
        if let idx = args.firstIndex(of: "--profile"), idx + 1 < args.count,
           let parsed = Profile(rawValue: args[idx + 1].lowercased()) {
            return parsed
        }
        if let arg = args.first(where: { $0.hasPrefix("--profile=") }),
           let parsed = Profile(rawValue: String(arg.dropFirst("--profile=".count)).lowercased()) {
            return parsed
        }
        if let raw = env["SEARCH_MCP_PROFILE"]?.lowercased(),
           let parsed = Profile(rawValue: raw) {
            return parsed
        }
        return .full
    }

    /// Inspects whether the `gemini-in-search` skill is installed globally.
    private func readSkill() {
        skillForeign = false
        skillLinked = false
        guard let file = GeminiLink.skillFile else {
            skill = .missing("Not found in this copy — find skill/gemini-in-search/SKILL.md in the Search repo")
            return
        }
        let resolvedSource = file.resolvingSymlinksInPath()
        let fm = FileManager.default
        let installLink = GeminiLink.skillInstallLink

        // Check every standard global discovery folder first.
        for loc in GeminiLink.skillLocations {
            guard let attrs = try? fm.attributesOfItem(atPath: loc.path) else { continue }
            let isDirLink = (attrs[.type] as? FileAttributeType) == .typeSymbolicLink
            let md = loc.appendingPathComponent("SKILL.md")
            if isDirLink {
                if fm.fileExists(atPath: md.path),
                   md.resolvingSymlinksInPath() == resolvedSource {
                    if loc.standardizedFileURL == installLink.standardizedFileURL { skillLinked = true }
                    skill = .done("Linked at \(GeminiLink.tilde(loc.path))")
                    return
                }
            } else if let mdAttrs = try? fm.attributesOfItem(atPath: md.path) {
                let isFileLink = (mdAttrs[.type] as? FileAttributeType) == .typeSymbolicLink
                if isFileLink {
                    if fm.fileExists(atPath: md.path),
                       md.resolvingSymlinksInPath() == resolvedSource {
                        if loc.standardizedFileURL == installLink.standardizedFileURL { skillLinked = true }
                        skill = .done("Linked at \(GeminiLink.tilde(loc.path))")
                        return
                    }
                } else {
                    if loc.standardizedFileURL == installLink.standardizedFileURL { skillForeign = true }
                    skill = .done("Installed at \(GeminiLink.tilde(loc.path))")
                    return
                }
            }
        }

        // Not matched: check whether the install destination itself is stale or foreign.
        if let attrs = try? fm.attributesOfItem(atPath: installLink.path) {
            let type = attrs[.type] as? FileAttributeType
            if type == .typeSymbolicLink {
                skillLinked = true
                if let target = GeminiLink.symlinkTarget(at: installLink),
                   fm.fileExists(atPath: target.appendingPathComponent("SKILL.md").path) {
                    skill = .warning("Points at another copy: \(GeminiLink.tilde(target.path)) — Update points it at this Search")
                } else {
                    skill = .warning("Broken skill link at \(GeminiLink.tilde(installLink.path)) — Update points it at this Search")
                }
                return
            }
            if type == .typeDirectory {
                let md = installLink.appendingPathComponent("SKILL.md")
                if let mdAttrs = try? fm.attributesOfItem(atPath: md.path) {
                    if (mdAttrs[.type] as? FileAttributeType) == .typeSymbolicLink {
                        skillLinked = true
                        if let target = GeminiLink.symlinkTarget(at: md), fm.fileExists(atPath: target.path) {
                            skill = .warning("Points at another copy: \(GeminiLink.tilde(target.path)) — Update points it at this Search")
                        } else {
                            skill = .warning("Broken skill link at \(GeminiLink.tilde(md.path)) — Update points it at this Search")
                        }
                    } else {
                        skillForeign = true
                        skill = .warning("\(GeminiLink.tilde(md.path)) already exists and isn't a symlink — left alone")
                    }
                    return
                }
                // Empty/other directory without SKILL.md: safe to link SKILL.md inside.
                skill = .missing("Ready at \(GeminiLink.tilde(file.path)) — Install links it for global discovery")
                return
            }
            skillForeign = true
            skill = .warning("\(GeminiLink.tilde(installLink.path)) already exists and isn't a symlink — left alone")
            return
        }

        skill = .missing("Ready at \(GeminiLink.tilde(file.path)) — Install links it for global discovery")
    }

    // MARK: - doing

    /// Atomically installs or updates `~/.local/bin/gweb` to point at this
    /// Search's `gweb` executable. Never overwrites a non-symlink file.
    func installGWeb(_ done: @escaping (String) -> Void) {
        guard !busy else { return }
        readCLI()
        guard !cliForeign, let source = GeminiLink.gwebBinary else {
            done(cliForeign ? "Left existing gweb file alone" : "gweb isn't built in this copy")
            return
        }
        busy = true
        cli = .checking
        let dest = GeminiLink.gwebLink
        Task {
            let error = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    try GeminiLink.replaceSymlinkAtomically(at: dest, destination: source)
                    return nil
                } catch let fail as Failure {
                    return fail.said
                } catch {
                    return error.localizedDescription
                }
            }.value
            readCLI()
            busy = false
            if let error {
                cli = .warning(error)
                done("Couldn't link gweb")
            } else {
                done("gweb linked at \(GeminiLink.tilde(dest.path))")
            }
        }
    }

    /// Registers Search with Gemini CLI via `gemini mcp add`, or writes to the
    /// isolated test-world settings file when `Store.testing` is active.
    func addToGeminiCLI(_ done: @escaping (String) -> Void) {
        guard !busy else { return }
        readRegistration()
        guard !geminiForeign, let python = pythonPath, let script = GeminiLink.script else { return }
        let selected = profile
        let serverName = GeminiLink.name
        let entry = mcpServerEntry(for: selected)
        let wasRegistered = geminiRegistered
        busy = true
        mcp = .checking

        if Store.testing {
            let file = GeminiLink.geminiSettingsFile
            Task {
                let error = await Task.detached(priority: .userInitiated) { () -> String? in
                    do {
                        try GeminiLink.upsertMCPServer(in: file, name: serverName, entry: entry)
                        return nil
                    } catch let fail as Failure {
                        return fail.said
                    } catch {
                        return error.localizedDescription
                    }
                }.value
                readRegistration()
                busy = false
                if let error {
                    mcp = .warning(error)
                    done("Couldn't update Gemini settings")
                } else {
                    done("Search added to Gemini CLI (\(selected.rawValue))")
                    check()
                }
            }
            return
        }

        guard let gemini = geminiPath else {
            busy = false
            readRegistration()
            return
        }
        Task {
            if wasRegistered {
                _ = await GeminiLink.run(gemini, ["mcp", "remove", serverName, "-s", "user"], timeout: 20)
            }
            var args = ["mcp", "add", "-s", "user", "-e", "SEARCH_MCP_FROM=gemini"]
            if let world = Store.world { args += ["-e", "SEARCH_WORLD=\(world)"] }
            args += [serverName, python, script.path, "--profile", selected.rawValue]
            var out = await GeminiLink.run(gemini, args, timeout: 25)
            readRegistration()

            // Fallback if a Gemini CLI version intercepts `--profile` as its own option:
            // pass profile via SEARCH_MCP_PROFILE env var instead.
            if !geminiCurrent {
                var fallback = ["mcp", "add", "-s", "user", "-e", "SEARCH_MCP_FROM=gemini", "-e", "SEARCH_MCP_PROFILE=\(selected.rawValue)"]
                if let world = Store.world { fallback += ["-e", "SEARCH_WORLD=\(world)"] }
                fallback += [serverName, python, script.path]
                out = await GeminiLink.run(gemini, fallback, timeout: 25)
                readRegistration()
            }

            busy = false
            guard geminiCurrent else {
                let detail = (out?.out).map { GeminiLink.firstLine($0) }.flatMap { $0.isEmpty ? nil : ": \($0)" } ?? ""
                mcp = .warning("Gemini CLI didn't add Search\(detail)")
                done("Gemini CLI didn't add Search")
                return
            }
            done("Search added to Gemini CLI (\(selected.rawValue))")
            check()
        }
    }

    /// Safely merges Search into Antigravity's `mcp_config.json` using an
    /// atomic write, preserving all unrelated keys and refusing unparseable or
    /// foreign configs.
    func addToAntigravity(_ done: @escaping (String) -> Void) {
        guard !busy else { return }
        readRegistration()
        guard !antigravityForeign, pythonPath != nil, GeminiLink.script != nil else { return }
        let selected = profile
        let serverName = GeminiLink.name
        let entry = mcpServerEntry(for: selected)
        let target: URL = {
            if inspectConfig(GeminiLink.antigravityConfigFile, label: "Antigravity") != nil {
                return GeminiLink.antigravityConfigFile
            }
            if let secondary = GeminiLink.antigravitySecondaryConfigFile,
               inspectConfig(secondary, label: "Antigravity") != nil {
                return secondary
            }
            return GeminiLink.antigravityConfigFile
        }()
        busy = true
        mcp = .checking
        Task {
            let error = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    try GeminiLink.upsertMCPServer(in: target, name: serverName, entry: entry)
                    return nil
                } catch let fail as Failure {
                    return fail.said
                } catch {
                    return error.localizedDescription
                }
            }.value
            readRegistration()
            busy = false
            if let error {
                mcp = .warning(error)
                done("Couldn't update Antigravity config")
                return
            }
            done("Search added to Antigravity (\(GeminiLink.tilde(target.path)))")
            check()
        }
    }

    /// Atomically links `gemini-in-search` into the global skills folder.
    /// Supports both directory-backed repo skills and the flat bundled
    /// `gemini-in-search-SKILL.md` resource. Never overwrites non-symlink files.
    func installSkill(_ done: @escaping (String) -> Void) {
        guard !busy else { return }
        readSkill()
        guard !skillForeign, let sourceFile = GeminiLink.skillFile else {
            done(skillForeign ? "Left existing skill folder alone" : "Skill files not found in this copy")
            return
        }
        let sourceDir = GeminiLink.skillDirectory
        busy = true
        skill = .checking
        let dest = GeminiLink.skillInstallLink
        Task {
            let error = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    let fm = FileManager.default
                    let existingType = (try? fm.attributesOfItem(atPath: dest.path))?[.type] as? FileAttributeType
                    if let sourceDir, existingType == nil || existingType == .typeSymbolicLink {
                        try GeminiLink.replaceSymlinkAtomically(at: dest, destination: sourceDir)
                    } else {
                        if existingType == .typeSymbolicLink {
                            try fm.removeItem(at: dest)
                        } else if let existingType, existingType != .typeDirectory {
                            throw Failure(said: "\(GeminiLink.tilde(dest.path)) already exists and isn't a symlink — left alone")
                        }
                        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                        try GeminiLink.replaceSymlinkAtomically(
                            at: dest.appendingPathComponent("SKILL.md"),
                            destination: sourceFile
                        )
                    }
                    return nil
                } catch let fail as Failure {
                    return fail.said
                } catch {
                    return error.localizedDescription
                }
            }.value
            readSkill()
            busy = false
            if let error {
                skill = .warning(error)
                done("Couldn't link skill")
            } else {
                done("Skill linked at \(GeminiLink.tilde(dest.path))")
            }
        }
    }

    /// Starts Search's MCP connector with the selected profile and verifies it
    /// initializes, advertises its tools, and reaches Search live. Sends
    /// `SEARCH_MCP_FROM=settings` so "Last used by Gemini" stays Gemini's.
    func check() {
        guard !busy else { return }
        guard let python = pythonPath else {
            connection = .missing("Python 3 first")
            return
        }
        guard let script = GeminiLink.script else {
            connection = .warning("Search's MCP connector wasn't found in this build")
            return
        }
        let selected = profile
        var env: [String: String] = [
            "SEARCH_MCP_FROM": "settings",
            "SEARCH_MCP_PROFILE": selected.rawValue,
        ]
        if let world = Store.world { env["SEARCH_WORLD"] = world }
        let args = [script.path, "--profile", selected.rawValue]
        busy = true
        connection = .checking
        checkedProfile = selected
        Task {
            defer { busy = false }
            switch await GeminiLink.roundTrip(command: python, args: args, env: env, profile: selected) {
            case .success(let said):
                connection = .done(said)
            case .failure(let why):
                connection = .warning("Connector couldn't reach Search: \(why.said)")
            }
        }
    }

    /// Apple's command line tools, Python with them: Apple's own installer.
    func installPython() {
        Task { _ = await GeminiLink.run("/usr/bin/xcode-select", ["--install"], timeout: 10) }
    }

    static func copy(_ text: String) {
        ClaudeLink.copy(text)
    }

    // MARK: - safe file writes

    /// Atomically replaces or creates a symlink at `dest` pointing to `destination`.
    private nonisolated static func replaceSymlinkAtomically(at dest: URL, destination: URL) throws {
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: dest.path),
           (attrs[.type] as? FileAttributeType) != .typeSymbolicLink {
            throw Failure(said: "\(tilde(dest.path)) already exists and isn't a symlink — left alone")
        }
        let dir = dest.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let temp = dir.appendingPathComponent(".\(dest.lastPathComponent).tmp-\(UUID().uuidString)")
        try fm.createSymbolicLink(atPath: temp.path, withDestinationPath: destination.path)
        if Darwin.rename(temp.path, dest.path) != 0 {
            let code = errno
            try? fm.removeItem(at: temp)
            let reason = strerror(code).map { String(cString: $0) } ?? "errno \(code)"
            throw Failure(said: "Couldn't link \(tilde(dest.path)) (\(reason))")
        }
    }

    /// Safely merges `mcpServers[name] = entry` into a JSON config file,
    /// preserving all unrelated keys and existing permissions, and refusing to
    /// touch malformed JSON or foreign servers.
    private nonisolated static func upsertMCPServer(in file: URL, name: String, entry: [String: Any]) throws {
        let fm = FileManager.default
        var root: [String: Any] = [:]

        if fm.fileExists(atPath: file.path) {
            let raw = try Data(contentsOf: file)
            if !raw.isEmpty {
                guard let parsed = try? JSONSerialization.jsonObject(with: raw),
                      let dict = parsed as? [String: Any]
                else {
                    throw Failure(said: "Couldn't parse \(tilde(file.path)) as JSON — left untouched; use Copy MCP JSON instead")
                }
                root = dict
            }
        }

        var servers: [String: Any] = [:]
        if let existing = root["mcpServers"] {
            guard let dict = existing as? [String: Any] else {
                throw Failure(said: "\(tilde(file.path)) has a non-object mcpServers key — left untouched")
            }
            servers = dict
        }

        if let current = servers[name] {
            guard let currentDict = current as? [String: Any],
                  let args = currentDict["args"] as? [String],
                  args.contains(where: { $0.hasSuffix("search_mcp.py") })
            else {
                throw Failure(said: "\(tilde(file.path)) already has a server named “\(name)” that isn't Search's — left untouched")
            }
        }

        servers[name] = entry
        root["mcpServers"] = servers

        guard JSONSerialization.isValidJSONObject(root),
              var out = try? JSONSerialization.data(
                  withJSONObject: root,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              )
        else {
            throw Failure(said: "Couldn't encode MCP config JSON")
        }
        out.append(0x0A)
        try writeAtomically(out, to: file)
    }

    /// Writes `data` to a sibling temp file with preserved permissions (default
    /// 0600) and atomically renames it into place.
    private nonisolated static func writeAtomically(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let mode: mode_t = {
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let perm = attrs[.posixPermissions] as? NSNumber {
                return mode_t(perm.uint16Value)
            }
            return 0o600
        }()
        let temp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        guard fm.createFile(
            atPath: temp.path,
            contents: data,
            attributes: [.posixPermissions: NSNumber(value: mode)]
        ) else {
            throw Failure(said: "Couldn't write temporary file in \(tilde(dir.path))")
        }
        if Darwin.rename(temp.path, url.path) != 0 {
            let code = errno
            try? fm.removeItem(at: temp)
            let reason = strerror(code).map { String(cString: $0) } ?? "errno \(code)"
            throw Failure(said: "Couldn't replace \(tilde(url.path)) (\(reason))")
        }
    }

    // MARK: - finding & running things

    private nonisolated static func findBinary(_ name: String, extra: [String]) async -> String? {
        let fm = FileManager.default
        if let found = extra.first(where: { fm.isExecutableFile(atPath: $0) }) { return found }
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        guard let out = await run(shell, ["-lc", "command -v \(name)"], timeout: 8), out.status == 0 else { return nil }
        let path = firstLine(out.out)
        return path.hasPrefix("/") && fm.isExecutableFile(atPath: path) ? path : nil
    }

    private nonisolated static func shellSearchPath() async -> [String] {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let raw: String
        if let out = await run(shell, ["-lc", "printf %s \"$PATH\""], timeout: 6), out.status == 0, !out.out.isEmpty {
            raw = out.out
        } else {
            raw = ProcessInfo.processInfo.environment["PATH"] ?? ""
        }
        return raw.split(separator: ":").map(String.init)
    }

    /// A Python 3.7+ that runs without popping Apple's CLT installer dialog.
    private nonisolated static func findPython() async -> (path: String, version: String)? {
        var candidates: [String] = []
        if let tools = await run("/usr/bin/xcode-select", ["-p"], timeout: 5), tools.status == 0 {
            candidates.append("/usr/bin/python3")
        }
        candidates += ["/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            guard let out = await run(path, ["-c", "import sys; print('%d.%d.%d' % sys.version_info[:3])"], timeout: 10),
                  out.status == 0 else { continue }
            let version = firstLine(out.out)
            let parts = version.split(separator: ".").compactMap { Int($0) }
            if parts.count >= 2, parts[0] == 3, parts[1] >= 7 { return (path, version) }
        }
        return nil
    }

    struct Ran {
        let status: Int32
        let out: String
    }

    struct Failure: Error {
        let said: String
    }

    /// A program run off the main thread, its stdout and stderr joined,
    /// terminated if it exceeds `timeout`.
    private nonisolated static func run(
        _ path: String,
        _ args: [String],
        input: Data? = nil,
        extra: [String: String] = [:],
        timeout: Double
    ) async -> Ran? {
        await Task.detached(priority: .userInitiated) { () -> Ran? in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = args
            var env = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            env["PATH"] = [
                "\(home)/.local/bin",
                "/opt/homebrew/bin",
                "/usr/local/bin",
                env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin",
            ].joined(separator: ":")
            env.merge(extra) { _, new in new }
            process.environment = env
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            let feed = Pipe()
            process.standardInput = input == nil ? FileHandle.nullDevice : feed
            do { try process.run() } catch { return nil }
            if let input {
                feed.fileHandleForWriting.write(input)
                try? feed.fileHandleForWriting.close()
            }
            let kill = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: kill)
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            kill.cancel()
            return Ran(status: process.terminationStatus, out: String(decoding: data, as: UTF8.self))
        }.value
    }

    /// Runs `search_mcp.py` as Gemini/Antigravity does, lists its tools, and
    /// performs one read-only live tabs query against Search.
    private nonisolated static func roundTrip(
        command: String,
        args: [String],
        env: [String: String],
        profile: Profile
    ) async -> Result<String, Failure> {
        let toolCall: [String: Any] = profile == .gemini
            ? ["name": "web_inspect", "arguments": ["mode": "tabs"]]
            : ["name": "tabs_context", "arguments": [:] as [String: Any]]
        let lines: [[String: Any]] = [
            ["jsonrpc": "2.0", "id": 1, "method": "initialize",
             "params": ["protocolVersion": "2024-11-05", "capabilities": [:] as [String: Any],
                        "clientInfo": ["name": "search-settings", "version": "1"]]],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:] as [String: Any]],
            ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": toolCall],
        ]
        var input = Data()
        for line in lines {
            guard let data = try? JSONSerialization.data(withJSONObject: line) else { continue }
            input.append(data)
            input.append(0x0A)
        }
        let exec = command.hasPrefix("/") ? command : "/usr/bin/env"
        let execArgs = command.hasPrefix("/") ? args : [command] + args
        guard let out = await run(exec, execArgs, input: input, extra: env, timeout: 30) else {
            return .failure(Failure(said: "\(command) couldn't be started"))
        }
        var toolCount: Int?
        for line in out.out.split(separator: "\n") {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            if json["id"] as? Int == 2,
               let result = json["result"] as? [String: Any],
               let tools = result["tools"] as? [[String: Any]] {
                toolCount = tools.count
            }
            guard json["id"] as? Int == 3 else { continue }
            guard let result = json["result"] as? [String: Any] else {
                let message = (json["error"] as? [String: Any])?["message"] as? String ?? "no answer"
                return .failure(Failure(said: message))
            }
            let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            if result["isError"] as? Bool == true {
                return .failure(Failure(said: text.replacingOccurrences(of: "Error: ", with: "")))
            }
            let countNote = toolCount.map { "\($0) tools ready, " } ?? ""
            return .success("MCP (\(profile.rawValue)) starts cleanly — \(countNote)reaches Search")
        }
        return .failure(Failure(said: out.out.isEmpty ? "the server said nothing" : firstLine(out.out)))
    }

    // MARK: - small things

    private nonisolated static func symlinkTarget(at url: URL) -> URL? {
        guard let raw = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path) else { return nil }
        if raw.hasPrefix("/") { return URL(fileURLWithPath: raw).standardizedFileURL }
        return url.deletingLastPathComponent().appendingPathComponent(raw).standardizedFileURL
    }

    private nonisolated static func firstLine(_ text: String) -> String {
        text.split(separator: "\n").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    }

    private nonisolated static func tilde(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
