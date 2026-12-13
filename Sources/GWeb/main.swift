import Darwin
import Foundation

// gweb — Ultra-fast native Swift CLI for Gemini in Search (bench.sock).
// Zero external deps, sub-5ms cold start, 1-turn ergonomic commands + NDJSON pipe.

enum GWebInfo {
    static let version = "1.0.0"

    static let helpText = """
    gweb \(version) — Ultra-fast native CLI for Gemini in Search (bench.sock)

    USAGE
      gweb [global flags] <command> [args...]

    1-TURN WORKFLOWS
      fetch <url> [opts]       Open -> wait -> extract -> auto-close
                               --read (default) | --text | --reader | --audit | --js EXPR
                               --shot PATH | --som PATH | --selector CSS | --all | --coords
                               --mobile | --private | --keep | --wait <idle|sel|text>
      multi <url...> [opts]    Concurrent multi-URL fetch (--workers 8, --urls-file PATH|-)
      run [url] -s '<step>'... Multi-step pipeline in 1 call (append ? to verb for optional)
                               --observe diff|viewport|all|text|reader|audit|shot|capture|none
                               --close | --tab ID | --private | --mobile | --file JSON|-

    STATEFUL SESSION (target tabs with --tab ID; active tab persisted in $TMPDIR)
      tabs                     List accessible tabs & access level
      open <url> [opts]        Open agent tab (--mobile --private --show --no-wait)
      close [id|all]           Close active tab, specific ID, or all agent tabs
      show [id]                Bring tab to front
      resize <w> <h>           Resize agent tab (--mobile | --desktop)
      snap [opts]              Compact interactive snapshot (--diff --all --selector CSS --coords)
      do <verb> [args...]      Single action (click|fill|type|key|hover|scroll|drag|nav|wait)
                               Supports --observe diff|viewport|none, match="...", norm=500,320
      cap <path> [opts]        Save screenshot (--som for Set-of-Marks + AX refs, --webp, --scale)
      eval <js...>             Evaluate JS in page world (top-level await supported)
      find <query...>          Find elements by text, label, placeholder, role, id, name
      text [--reader]          Extract page/article text (--reader uses Reader.swift)
      console [--errors]       Read console logs/errors (--pattern RE --limit N --clear)
      net [--failed]           Read network requests (--pattern RE --limit N --clear)

    STREAMING & SETUP
      pipe                     Persistent NDJSON stdin -> stdout over 1 keepalive socket
      doctor                   Check Search.app socket, RTT latency, access level & install
      install [--dir PATH]     Install ~/.local/bin/gweb symlink

    GLOBAL FLAGS (accepted before or after command)
      --socket PATH            Explicit bench.sock path (env: SEARCH_BENCH_SOCK / SEARCH_SOCKET)
      --world NAME             Target Search test world (env: SEARCH_WORLD / SEARCH_PROBE)
      --timeout SEC            Socket timeout in seconds
      --json                   Emit machine-readable JSON on stdout
      --max-chars N            Auto-spill non-JSON output > N chars to /tmp (default 24000, 0=off)
      --state-file PATH        Override session state JSON file
      --from TAG               Identify caller tag (default: gemini, env: GWEB_FROM)
      -h, --help               Show help
      -v, --version            Show version

    STEP DSL EXAMPLES
      gweb run https://example.com \\
        -s 'click? match="Accept all"' \\
        -s 'fill match="Search" "WebKit"' \\
        -s 'key Enter' \\
        -s 'wait text="Results"' \\
        --observe diff --close
    """
}

private func extractGlobalFlags(_ argv: [String]) throws -> (GlobalOptions, [String], Bool, Bool) {
    var opts = GlobalOptions()
    var rest: [String] = []
    var wantHelp = false
    var wantVersion = false

    var i = 0
    while i < argv.count {
        let tok = argv[i]
        if tok == "--" {
            rest.append(contentsOf: argv[(i + 1)...])
            break
        }
        switch tok {
        case "-h", "--help":
            wantHelp = true
        case "-v", "--version":
            wantVersion = true
        case "--json":
            // Note: in `gweb run --json <file|->`, if next token exists and isn't a flag,
            // treat as JSON steps file ONLY when command is `run`.
            if rest.first == "run", i + 1 < argv.count, !argv[i + 1].hasPrefix("-") || argv[i + 1] == "-" {
                rest.append("--json-steps")
                rest.append(argv[i + 1])
                i += 1
            } else {
                opts.asJSON = true
            }
        case "--socket":
            i += 1; guard i < argv.count else { throw GWebError.usage("--socket requires a path") }
            opts.socketPath = argv[i]
        case "--world":
            i += 1; guard i < argv.count else { throw GWebError.usage("--world requires a name") }
            opts.world = argv[i]
        case "--timeout":
            i += 1; guard i < argv.count else { throw GWebError.usage("--timeout requires seconds") }
            let t = try StepDSL.parseFiniteDouble(argv[i], label: "--timeout")
            guard t > 0 else { throw GWebError.usage("--timeout must be > 0") }
            opts.timeout = t
        case "--max-chars":
            i += 1; guard i < argv.count else { throw GWebError.usage("--max-chars requires an integer") }
            opts.maxChars = try StepDSL.parseInt(argv[i], label: "--max-chars", min: 0)
        case "--state-file":
            i += 1; guard i < argv.count else { throw GWebError.usage("--state-file requires a path") }
            opts.stateFile = argv[i]
        case "--from":
            i += 1; guard i < argv.count else { throw GWebError.usage("--from requires a tag") }
            opts.fromTag = argv[i]
        default:
            if tok.hasPrefix("--socket=") { opts.socketPath = String(tok.dropFirst("--socket=".count)) }
            else if tok.hasPrefix("--world=") { opts.world = String(tok.dropFirst("--world=".count)) }
            else if tok.hasPrefix("--timeout=") {
                let t = try StepDSL.parseFiniteDouble(String(tok.dropFirst("--timeout=".count)), label: "--timeout")
                guard t > 0 else { throw GWebError.usage("--timeout must be > 0") }
                opts.timeout = t
            } else if tok.hasPrefix("--max-chars=") {
                opts.maxChars = try StepDSL.parseInt(String(tok.dropFirst("--max-chars=".count)), label: "--max-chars", min: 0)
            } else if tok.hasPrefix("--state-file=") {
                opts.stateFile = String(tok.dropFirst("--state-file=".count))
            } else if tok.hasPrefix("--from=") {
                opts.fromTag = String(tok.dropFirst("--from=".count))
            } else if tok.hasPrefix("--json=") && rest.first == "run" {
                rest.append("--json-steps")
                rest.append(String(tok.dropFirst("--json=".count)))
            } else {
                rest.append(tok)
            }
        }
        i += 1
    }
    return (opts, rest, wantHelp, wantVersion)
}

private func runCLI() -> Int32 {
    // Ignore SIGPIPE process-wide so writing to closed pipes never terminates abruptly.
    signal(SIGPIPE, SIG_IGN)

    let rawArgs = Array(CommandLine.arguments.dropFirst())
    if rawArgs.isEmpty {
        print(GWebInfo.helpText)
        return 2
    }

    do {
        let (globals, rest, wantHelp, wantVersion) = try extractGlobalFlags(rawArgs)
        if wantVersion {
            print("gweb \(GWebInfo.version)")
            return 0
        }
        if wantHelp || rest.isEmpty {
            print(GWebInfo.helpText)
            return wantHelp ? 0 : 2
        }

        let command = rest[0].lowercased()
        let subArgs = Array(rest.dropFirst())
        let runner = CommandRunner(globals: globals)
        let result = try runner.run(command: command, args: subArgs)
        if command != "pipe" {
            OutputWriter.emit(data: result.data, text: result.text, asJSON: globals.asJSON, maxChars: globals.maxChars)
        }
        return result.exitCode
    } catch let err as GWebError {
        OutputWriter.printError(err.message)
        return err.exitCode
    } catch {
        OutputWriter.printError(error.localizedDescription)
        return 1
    }
}

exit(runCLI())
