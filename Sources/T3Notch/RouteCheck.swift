import AppKit

/// `T3Notch --route-check <cases.json> [--route-repeat N] [--route-detail low|high] [--route-model id]`:
/// runs routing against fake chats, with no T3 and no island, and prints each decision, its
/// probabilities and its time. It takes the key from `T3NOTCH_ROUTE_KEY` when set, else from the
/// Keychain, and never prints it.
///
/// The file:
/// ```
/// {"chats": [{"key": "a", "title": "…", "project": "…", "branch": "…", "openedMinutesAgo": 3,
///             "activeMinutesAgo": 1, "status": "Working", "lastMessage": "…"}],
///  "cases": [{"name": "…", "image": "shot.png", "comment": "…", "app": "Safari",
///             "window": "…", "host": "localhost:3000", "lastOpened": "a", "expect": "b"}]}
/// ```
/// Image paths are relative to the file. The case's last opened chat counts as opened a minute ago. Each case runs as the app runs it: one call without the
/// comment, and a second with it when the first was not sure and there is a comment.
enum RouteCheck {
    static func runIfAsked() {
        let args = CommandLine.arguments
        // `--store-route-key` saves the key it reads on stdin to the Keychain and quits, so a
        // key can be put on a Mac over ssh without showing it. `--has-route-key` says if one is saved.
        if args.contains("--store-route-key") {
            let input = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { print("route key: nothing on stdin"); exit(2) }
            let saved = RouteKey.save(key) && RouteKey.read() == key
            print(saved ? "route key: saved" : "route key: the Keychain refused it")
            exit(saved ? 0 : 1)
        }
        if args.contains("--has-route-key") {
            print(RouteKey.read() != nil ? "route key: saved" : "route key: none")
            exit(0)
        }
        guard let i = args.firstIndex(of: "--route-check"), args.indices.contains(i + 1) else { return }
        let file = URL(fileURLWithPath: args[i + 1])
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        }
        let repeats = value("--route-repeat").flatMap(Int.init) ?? 1
        Task.detached {
            let code = await run(file: file, repeats: repeats, detail: value("--route-detail"), model: value("--route-model"))
            exit(code)
        }
        RunLoop.main.run()
    }

    struct Chat: Decodable {
        var key: String, title: String
        var project: String?, branch: String?, status: String?, lastMessage: String?
        var openedMinutesAgo: Double?, activeMinutesAgo: Double?
    }

    struct Case: Decodable {
        var name: String
        var image: String?
        var comment: String?
        var app: String?, window: String?, host: String?
        var lastOpened: String
        var expect: String
    }

    struct File: Decodable { var chats: [Chat]; var cases: [Case] }

    static func run(file: URL, repeats: Int, detail: String?, model: String?) async -> Int32 {
        guard let data = try? Data(contentsOf: file), let spec = try? JSONDecoder().decode(File.self, from: data) else {
            print("route-check: cannot read \(file.path)")
            return 2
        }
        let env = ProcessInfo.processInfo.environment["T3NOTCH_ROUTE_KEY"].flatMap { $0.isEmpty ? nil : $0 }
        guard let key = env ?? RouteKey.read() else {
            print("route-check: no key (set T3NOTCH_ROUTE_KEY or save one in Settings)")
            return 2
        }
        var client = DecisionClient(key: key, detail: detail)
        if let model { client.model = model }
        let now = Date()
        let chats = spec.chats.map { c in
            RouteChat(key: c.key, title: c.title, project: c.project, branch: c.branch,
                      openedAt: c.openedMinutesAgo.map { now.addingTimeInterval(-$0 * 60) },
                      activityAt: c.activeMinutesAgo.map { now.addingTimeInterval(-$0 * 60) },
                      status: c.status, lastMessage: Routing.sendsMessages ? c.lastMessage : nil)
        }
        print("model \(client.model) at \(client.endpoint), \(chats.count) chats, threshold \(Routing.threshold)"
              + (detail.map { ", detail \($0)" } ?? ""))
        var right = 0, wrong = 0, leftAlone = 0, failed = 0
        var times: [Double] = [], costs: [Double] = [], tokens: [Int] = []
        for _ in 0..<max(repeats, 1) {
            for c in spec.cases {
                var selection = RouteSelection(appName: c.app, windowTitle: c.window, host: c.host)
                if let image = c.image {
                    let url = URL(fileURLWithPath: image, relativeTo: file.deletingLastPathComponent())
                    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                          let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                        print("\(c.name): cannot read \(url.path)"); failed += 1; continue
                    }
                    selection.jpeg = DecisionClient.jpeg(cg)
                }
                // The last opened chat was opened last: a minute ago, unless it says less.
                let chats = chats.map { chat -> RouteChat in
                    guard chat.key == c.lastOpened else { return chat }
                    var chat = chat
                    chat.openedAt = max(chat.openedAt ?? .distantPast, now.addingTimeInterval(-60))
                    return chat
                }
                let started = ContinuousClock.now
                var stages: [String] = []
                var final: RouteAnswer?
                switch await client.outcome(selection, chats: chats, lastOpened: c.lastOpened, now: now) {
                case .success(let a):
                    final = a
                    stages.append(describe(a, "early"))
                    record(a, &times, &costs, &tokens)
                case .failure(let f):
                    stages.append("early failed: \(f)")
                }
                let comment = c.comment?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !comment.isEmpty, final?.isSure != true {
                    var s = selection
                    s.comment = comment
                    switch await client.outcome(s, chats: chats, lastOpened: c.lastOpened, now: now) {
                    case .success(let a):
                        final = a
                        stages.append(describe(a, "comment"))
                        record(a, &times, &costs, &tokens)
                    case .failure(let f):
                        stages.append("comment failed: \(f)")
                    }
                }
                let total = (ContinuousClock.now - started).seconds
                let to = final?.destination(lastOpened: c.lastOpened)
                let landed = to ?? c.lastOpened
                let verdict: String
                if final == nil { failed += 1; verdict = "FAILED (stays)" }
                else if landed == c.expect { right += 1; verdict = to == nil ? "right (stayed)" : "right (moved)" }
                else if to == nil { leftAlone += 1; verdict = "LEFT ALONE (expected \(c.expect))" }
                else { wrong += 1; verdict = "WRONG (moved to \(landed), expected \(c.expect))" }
                print(String(format: "%-28@ %@  total %4.0f ms  %@", c.name as NSString, verdict, total * 1000,
                             stages.joined(separator: "; ")))
            }
        }
        let sorted = times.sorted()
        let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        print("---")
        print("right \(right), wrong \(wrong), left alone \(leftAlone), failed \(failed)")
        print(String(format: "calls %d, median %.0f ms, worst %.0f ms, best %.0f ms", sorted.count, median * 1000,
                     (sorted.last ?? 0) * 1000, (sorted.first ?? 0) * 1000))
        if !costs.isEmpty {
            print(String(format: "cost per call: mean $%.7f, max $%.7f; input tokens mean %d", costs.reduce(0, +) / Double(costs.count),
                         costs.max() ?? 0, tokens.isEmpty ? 0 : tokens.reduce(0, +) / tokens.count))
        }
        return 0
    }

    private static func record(_ a: RouteAnswer, _ times: inout [Double], _ costs: inout [Double], _ tokens: inout [Int]) {
        times.append(a.seconds)
        if let c = a.cost { costs.append(c) }
        if let t = a.inputTokens { tokens.append(t) }
    }

    private static func describe(_ a: RouteAnswer, _ stage: String) -> String {
        let top = a.ranked.prefix(3).map { String(format: "%@ %.2f", $0.key, $0.p) }.joined(separator: ", ")
        return String(format: "%@ %.0f ms [%@]", stage, a.seconds * 1000, top)
    }
}
