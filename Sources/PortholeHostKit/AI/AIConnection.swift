// SPDX-License-Identifier: Apache-2.0
// One AI app connected to the socket: reads MCP lines, runs tools under the policy, writes answers.

import AppKit
import Darwin
import Foundation
import PortholeCore

final class AIConnection: MCPToolProvider, @unchecked Sendable {
    let id = UUID()
    let connectedAt = Date()
    let peer: AIPeer
    private let fd: Int32
    private weak var host: AIHost?
    private var server: MCPServer!
    private let writes = DispatchQueue(label: "app.porthole.ai.write")
    private let lock = NSLock()
    private var closed = false
    private var didControl = false

    // Only touched inside tool calls, which MCPServer runs one at a time.
    private var policy = AIPolicy()
    private var shots: [CGDirectDisplayID: AIShot] = [:]
    private var lastScreenshot = Date.distantPast
    private var lastScreenshotLogged = Date.distantPast
    /// When the person last allowed something: the click on Allow isn't "the person took over".
    private var answeredAt = Date.distantPast
    private let injector = InputInjector()

    static let scrollLine: Double = 40

    init(fd: Int32, peer: AIPeer, host: AIHost) {
        self.fd = fd
        self.peer = peer
        self.host = host
        injector.marker = AIWatch.marker
        server = MCPServer(provider: self, version: host.version, instructions: AITools.instructions) { [weak self] data in
            self?.write(data)
        }
    }

    var says: String? { server.client.map { $0.version.isEmpty ? $0.name : "\($0.name) \($0.version)" } }

    var status: AIStatus {
        AIStatus(id: id, peer: peer, says: says, startedAt: connectedAt, controlling: lock.withLock { didControl },
                 paused: host?.phoneInControl() ?? false)
    }

    var tools: [MCPTool] { AITools.all }

    // MARK: I/O

    func run() {
        Thread.detachNewThread { [self] in
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let n = read(fd, &chunk, chunk.count)
                guard n > 0 else { break }
                buffer.append(contentsOf: chunk[0..<n])
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<nl]
                    buffer = Data(buffer[buffer.index(after: nl)...])
                    server.receive(Data(line))
                }
                if buffer.count > MCPServer.maxLineBytes { break }   // no newline in a megabyte: not MCP
            }
            close()
        }
    }

    private func write(_ data: Data) {
        writes.async { [self] in
            guard !lock.withLock({ closed }) else { return }
            var out = data
            out.append(0x0A)
            out.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if n <= 0 { if errno == EINTR { continue }; return }
                    offset += n
                }
            }
        }
    }

    func close() {
        guard lock.withLock({ () -> Bool in defer { closed = true }; return !closed }) else { return }
        server.close()
        releaseInput()
        shutdown(fd, SHUT_RDWR)
        writes.async { [fd] in Darwin.close(fd) }
        host?.ended(self)
    }

    func releaseInput() { injector.releaseEverything() }

    // MARK: Tools

    func call(_ name: String, arguments a: [String: JSONValue]) async -> MCPToolResult {
        guard let host else { return .error("Open0 stopped.") }
        guard host.isActive(self) else {
            return .error("Another AI app (\(host.activeName ?? "unknown")) is using Open0 on this Mac. Try again when it disconnects.")
        }
        if name == "ask_person" {
            // Needs no scope: it only asks. It works while the Mac is locked, since a device may answer.
            guard case .string(let q)? = a["question"], !q.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .error("question is required.")
            }
            let answer = await host.askPerson(self, q.trimmingCharacters(in: .whitespacesAndNewlines))
            let word = answer.map { $0 ? "yes" : "no" } ?? "no answer"
            return MCPToolResult(content: [.text(word)], structured: ["answer": .string(word)])
        }
        let scope = AITools.scope(of: name)
        if LockScreen.isLocked {
            return .error("This Mac is locked. Open0 never shows the lock screen or types on it; the person at the Mac has to unlock it.")
        }
        switch policy.check(scope, settings: host.settings, app: host.remembered(peer)) {
        case .allowed: break
        case .refused(let why): return refuse(name, why)
        case .askPerson:
            switch await host.ask(self, scope) {
            case .deny: return .error("The person at the Mac didn't allow this.")
            case .once, .always:
                policy.grant(scope)
                answeredAt = Date()
            }
        }
        guard !Task.isCancelled, host.isActive(self) else { return .error("Cancelled.") }
        do {
            switch name {
            case "list_displays": return await listDisplays(host)
            case "screenshot": return try await screenshot(host, a)
            case "clipboard_read": return clipboardRead()
            case "clipboard_write": return clipboardWrite(a)
            default: return try await control(host, name, a)
            }
        } catch let e as Refusal {
            return refuse(name, e.message)
        } catch {
            return .error("\(error)")
        }
    }

    struct Refusal: Error { var message: String }

    private func refuse(_ tool: String, _ why: String) -> MCPToolResult {
        host?.record(peer.name, "\(tool) refused: \(why)")
        return .error(why)
    }

    // MARK: See

    private func listDisplays(_ host: AIHost) async -> MCPToolResult {
        let main = CGMainDisplayID()
        let list = await MacDisplays.list()
        let displays: [JSONValue] = list.map { d in
            let b = CGDisplayBounds(d.id)
            return ["id": .number(Double(d.id)), "name": .string(d.name), "main": .bool(d.id == main),
                    "width_points": .number(b.width), "height_points": .number(b.height),
                    "width_pixels": .number(Double(d.pixelWidth)), "height_pixels": .number(Double(d.pixelHeight))]
        }
        let s = host.settings
        let allowed = AIScope.allCases.filter { scope in
            switch scope {
            case .see: return s.enabled
            case .control: return s.allowControl
            case .clipboard: return s.allowClipboard
            }
        }
        let structured: JSONValue = ["displays": .array(displays), "locked": .bool(LockScreen.isLocked),
                                     "allowed": .array(allowed.map { .string($0.rawValue) })]
        let text = list.map { "\($0.id): \($0.name)\($0.id == main ? " (main)" : "")" }.joined(separator: "\n")
            + "\nAllowed by the person at the Mac: \(allowed.map(\.rawValue).joined(separator: ", "))"
        return MCPToolResult(content: [.text(text)], structured: structured)
    }

    private func screenshot(_ host: AIHost, _ a: [String: JSONValue]) async throws -> MCPToolResult {
        guard policy.admitScreenshot() else { throw Refusal(message: "Too many screenshots: at most \(AIPolicy.screenshotsPerSecond) a second.") }
        let display = try displayID(a)
        let maxSize = a["max_size"]?.int ?? AIScreen.defaultMaxSize
        let (image, shot) = try await capture(host, display: display, maxSize: maxSize, jpeg: a["format"]?.string == "jpeg")
        if Date().timeIntervalSince(lastScreenshotLogged) > 60 {
            lastScreenshotLogged = Date()
            host.record(peer.name, "took a screenshot (logged at most once a minute)")
        }
        return MCPToolResult(content: [image, .text("Screenshot of display \(shot.display), \(shot.width)×\(shot.height) pixels.")],
                             structured: ["display": .number(Double(shot.display)), "width": .number(Double(shot.width)),
                                          "height": .number(Double(shot.height))])
    }

    private func capture(_ host: AIHost, display: CGDirectDisplayID?, maxSize: Int = AIScreen.defaultMaxSize,
                         jpeg: Bool = false) async throws -> (MCPToolResult.Content, AIShot) {
        do {
            let r = try await AIScreen.capture(display: display, maxSize: maxSize, jpeg: jpeg, blocked: Set(host.settings.blockedApps))
            shots[r.shot.display] = r.shot
            lastScreenshot = Date()
            return (.image(r.data, mimeType: r.mimeType), r.shot)
        } catch AIScreen.Failure.noDisplay {
            throw Refusal(message: "No such display. Use list_displays for the ids.")
        } catch {
            throw Refusal(message: "The screenshot failed: \(error). Open0 needs the Screen Recording permission on the Mac.")
        }
    }

    // MARK: Control

    /// Right after the person approves (Touch ID or password), the approval sheet is still in front for a moment.
    /// Within a few seconds of an answer, give it up to two seconds to go away before refusing.
    private func settled(_ check: () -> String?) async -> String? {
        var why = check()
        let deadline = Date().addingTimeInterval(2)
        while why != nil, Date().timeIntervalSince(answeredAt) < 4, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(100))
            why = check()
        }
        return why
    }

    private func control(_ host: AIHost, _ name: String, _ a: [String: JSONValue]) async throws -> MCPToolResult {
        // Without it macOS drops posted events silently, and every action would claim to be done.
        guard InputInjector.hasAccessibility(prompt: false) else {
            throw Refusal(message: "Open0 needs the Accessibility permission on this Mac to use the mouse and keyboard. The person at the Mac can allow it in System Settings › Privacy & Security › Accessibility.")
        }
        if host.phoneInControl() {
            throw Refusal(message: "A device is using this Mac through Open0. AI input waits until it disconnects.")
        }
        let human = host.watch.lastHumanInput
        if human > answeredAt, Date().timeIntervalSince(human) < AIWatch.quiet {
            throw Refusal(message: "The person at the Mac is using the mouse. Wait a few seconds, then take a new screenshot.")
        }
        if human > max(lastScreenshot, answeredAt) {
            throw Refusal(message: "The person at the Mac used the mouse since your last screenshot. Take a new screenshot first.")
        }
        guard policy.admitInput() else { throw Refusal(message: "Too fast: at most \(AIPolicy.inputPerSecond) actions a second.") }
        let blocked = Set(host.settings.blockedApps)
        let what: String
        var shotDisplay: CGDirectDisplayID?

        switch name {
        case "move":
            let (shot, p) = try target(a, "x", "y")
            injector.displayID = shot.display
            send([.pointerMove(x: shot.normalized(p).x, y: shot.normalized(p).y)])
            what = "moved the pointer to \(Self.xy(a, "x", "y"))"
            shotDisplay = shot.display

        case "click":
            let (shot, p) = try target(a, "x", "y")
            if let why = await settled({ AIGuard.refusal(at: p, blocked: blocked) }) { throw Refusal(message: why) }
            let button: MouseButton
            switch a["button"]?.string ?? "left" {
            case "left": button = .left
            case "right": button = .right
            case "middle": button = .middle
            default: throw Refusal(message: "button must be left, right or middle.")
            }
            let count = min(max(a["count"]?.int ?? 1, 1), 3)
            let mods = try (a["modifiers"]?.array ?? []).map { v -> UInt16 in
                guard let n = v.string, let m = AIKeys.modifiers[n] else { throw Refusal(message: "Unknown modifier.") }
                return m
            }
            let n = shot.normalized(p)
            injector.displayID = shot.display
            var events: [InputEvent] = mods.map { .key(hidUsage: $0, down: true) } + [.pointerMove(x: n.x, y: n.y)]
            for i in 1...count { events += [.button(button, down: true, clickCount: i), .button(button, down: false, clickCount: i)] }
            events += mods.reversed().map { .key(hidUsage: $0, down: false) }
            send(events)
            what = "\(count == 2 ? "double-" : count == 3 ? "triple-" : "")\(button == .left ? "" : "\(button) ")clicked at \(Self.xy(a, "x", "y"))\(Self.app(at: p))"
            shotDisplay = shot.display

        case "drag":
            let (shot, from) = try target(a, "from_x", "from_y")
            let (_, to) = try target(a, "to_x", "to_y")
            for p in [from, to] { if let why = await settled({ AIGuard.refusal(at: p, blocked: blocked) }) { throw Refusal(message: why) } }
            injector.displayID = shot.display
            let f = shot.normalized(from), t = shot.normalized(to)
            send([.pointerMove(x: f.x, y: f.y), .button(.left, down: true, clickCount: 1)])
            for i in 1...12 {
                try? await Task.sleep(for: .milliseconds(16))
                let k = Double(i) / 12
                send([.pointerMove(x: f.x + (t.x - f.x) * k, y: f.y + (t.y - f.y) * k)])
            }
            send([.button(.left, down: false, clickCount: 1)])
            what = "dragged from \(Self.xy(a, "from_x", "from_y")) to \(Self.xy(a, "to_x", "to_y"))\(Self.app(at: from))"
            shotDisplay = shot.display

        case "scroll":
            let (shot, p) = try target(a, "x", "y")
            if let why = await settled({ AIGuard.refusal(at: p, blocked: blocked) }) { throw Refusal(message: why) }
            let dx = min(max(a["dx"]?.double ?? 0, -100), 100), dy = min(max(a["dy"]?.double ?? 0, -100), 100)
            let n = shot.normalized(p)
            injector.displayID = shot.display
            // Positive dy shows content further down: the fingers move up, so the injector's dy is negative.
            send([.pointerMove(x: n.x, y: n.y), .scroll(dx: -dx * Self.scrollLine, dy: -dy * Self.scrollLine, phase: .began),
                  .scroll(dx: 0, dy: 0, phase: .ended)])
            what = "scrolled \(Self.num(dx)), \(Self.num(dy)) lines at \(Self.xy(a, "x", "y"))\(Self.app(at: p))"
            shotDisplay = shot.display

        case "type":
            guard let text = a["text"]?.string else { throw Refusal(message: "text is required.") }
            guard text.count <= AIPolicy.maxTypeLength else { throw Refusal(message: "At most \(AIPolicy.maxTypeLength) characters per call.") }
            if let why = await settled({ AIGuard.typingRefusal(blocked: blocked) }) { throw Refusal(message: why) }
            send([.text(text)])
            // Never what was typed: it could be anything.
            what = "typed \(text.count) characters\(Self.frontApp)"

        case "key":
            guard let keys = a["keys"]?.string else { throw Refusal(message: "keys is required.") }
            if let why = await settled({ AIGuard.typingRefusal(blocked: blocked) }) { throw Refusal(message: why) }
            let combo: AIKeys.Combo
            do { combo = try AIKeys.parse(keys, layout: AIKeys.layoutKey(KeyStrokes.current())) } catch {
                throw Refusal(message: "Unknown key in “\(keys)”. Use names such as cmd, shift, option, control, return, escape, tab, space, up, f5, or one character.")
            }
            let times = min(max(a["repeat"]?.int ?? 1, 1), 20)
            send(Array(repeating: AIKeys.events(combo), count: times).flatMap { $0 })
            // Key names are logged; they are shortcuts, not text.
            what = "pressed \(keys.lowercased().prefix(40))\(times > 1 ? " ×\(times)" : "")\(Self.frontApp)"

        default:
            throw Refusal(message: "Unknown tool.")
        }

        policy.usedControl()
        lock.withLock { didControl = true }
        host.record(peer.name, what)
        var content: [MCPToolResult.Content] = [.text("Done: \(what).")]
        if a["screenshot_after"]?.bool == true {
            try? await Task.sleep(for: .milliseconds(250))     // let the app redraw
            content.insert(try await capture(host, display: shotDisplay).0, at: 0)
        }
        return MCPToolResult(content: content)
    }

    private func send(_ events: [InputEvent]) {
        events.forEach(injector.handle)
        injector.waitUntilDone()
    }

    private func displayID(_ a: [String: JSONValue]) throws -> CGDirectDisplayID? {
        guard let v = a["display"] else { return nil }
        guard let n = v.int, n >= 0, n <= Int(UInt32.max) else { throw Refusal(message: "display must be an id from list_displays.") }
        return CGDirectDisplayID(n)
    }

    /// The screenshot the coordinates refer to, and the point they name.
    private func target(_ a: [String: JSONValue], _ xKey: String, _ yKey: String) throws -> (AIShot, CGPoint) {
        let display = try displayID(a) ?? CGMainDisplayID()
        guard let shot = shots[display] else { throw Refusal(message: "Take a screenshot of this display first: coordinates are pixels of it.") }
        guard CGDisplayBounds(display) == shot.bounds else {
            throw Refusal(message: "The display changed since your last screenshot. Take a new one.")
        }
        guard let x = a[xKey]?.double, let y = a[yKey]?.double, let p = shot.point(x: x, y: y) else {
            throw Refusal(message: "\(xKey), \(yKey) must be inside your last screenshot (\(shot.width)×\(shot.height)).")
        }
        return (shot, p)
    }

    // MARK: Clipboard

    private func clipboardRead() -> MCPToolResult {
        switch MacClipboard.read() {
        case .content(.text(let t)):
            host?.record(peer.name, "read the clipboard (\(t.count) characters)")
            return MCPToolResult(content: [.text(String(t.prefix(100_000)))])
        case .content(.png): return .error("The clipboard holds an image, which isn't returned.")
        case .files(let urls): return .error("The clipboard holds \(urls.count) file(s), which aren't returned.")
        case .content(.unavailable(let why)): return .error(why)
        }
    }

    private func clipboardWrite(_ a: [String: JSONValue]) -> MCPToolResult {
        guard let text = a["text"]?.string, text.count <= 100_000 else { return .error("text is required, at most 100,000 characters.") }
        MacClipboard.write(.text(text))
        host?.record(peer.name, "wrote the clipboard (\(text.count) characters)")
        return MCPToolResult(content: [.text("Done.")])
    }

    // MARK: Words for the log

    private static func num(_ v: Double) -> String { v.rounded() == v ? String(Int(v)) : String(format: "%.1f", v) }
    private static func xy(_ a: [String: JSONValue], _ x: String, _ y: String) -> String {
        "\(num(a[x]?.double ?? 0)),\(num(a[y]?.double ?? 0))"
    }
    private static func app(at p: CGPoint) -> String {
        AIGuard.windowOwner(at: p).flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName }.map { " in \($0)" } ?? ""
    }
    private static var frontApp: String {
        NSWorkspace.shared.frontmostApplication?.localizedName.map { " in \($0)" } ?? ""
    }
}
