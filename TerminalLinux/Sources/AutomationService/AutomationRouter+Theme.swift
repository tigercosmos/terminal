//
//  AutomationRouter+Theme.swift
//  TerminalLinux
//
//  The theme half of terminal/TerminalCLIService.swift (`handle`'s
//  preview, save and cancel; `beginPreview`, `savePreview`,
//  `restoreSavedSelection` and the preview monitor) at c8401e4.
//

#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif
import Foundation
import TerminalCore
import TerminalSurface

/// What `terminal +themes` changes in the app. The settings piece owns the
/// themes and this module cannot import it, so the app joins the two.
public struct AutomationThemeControl {
    /// Shows `name` for one appearance without saving it. False when that
    /// appearance does not offer the name.
    public var preview: @MainActor (_ name: String, _ dark: Bool) -> Bool
    /// Saves `name` as that appearance's theme and ends any preview. False,
    /// saving nothing, when the appearance does not offer it.
    public var save: @MainActor (_ name: String, _ dark: Bool) -> Bool
    /// Ends any preview: the saved themes and appearance again.
    public var restore: @MainActor () -> Void

    public init(
        preview: @escaping @MainActor (_ name: String, _ dark: Bool) -> Bool,
        save: @escaping @MainActor (_ name: String, _ dark: Bool) -> Bool,
        restore: @escaping @MainActor () -> Void
    ) {
        self.preview = preview
        self.save = save
        self.restore = restore
    }
}

/// One process as the kernel knows it: its PID and when it started. A PID is
/// handed to another process once its owner is gone, sometimes within the
/// half second between two checks; the start time is what tells the two
/// apart.
///
/// The start time can be unknown: `/proc/<pid>/stat` is not always there to
/// read for a process that is — a `/proc` mounted with `hidepid`, a peer in
/// another PID namespace whose PID `SO_PEERCRED` translated. Such a process
/// is then known by the socket's credentials alone, its PID, and is weaker
/// for it: a PID that went to another process of this user's between two
/// checks is taken for the same process, and a zombie for a running one
/// until it is reaped (`isSameProcess`, `isRunning`). Refusing it instead
/// would end every preview on such a system before it began, and refuse
/// the rightful owner's save.
public struct AutomationProcessIdentity: Equatable, Sendable {
    public let pid: Int32
    /// `starttime`, the 22nd field of `/proc/<pid>/stat`: clock ticks after
    /// boot. Nil when that file could not be read.
    public let startTime: UInt64?

    public init(pid: Int32, startTime: UInt64?) {
        self.pid = pid
        self.startTime = startTime
    }

    /// The process that has `pid` now; nil when there is none, or only a
    /// zombie — exited, its PID not yet released. For a socket's peer it is
    /// read on the worker that accepted the connection, before the request
    /// waits for the main actor: `SO_PEERCRED` names the process that
    /// connected, and the sooner its start time is read, the smaller the
    /// window for that PID to have gone to another process.
    public nonisolated static func current(pid: Int32) -> AutomationProcessIdentity? {
        guard pid > 1 else { return nil }
        return resolve(
            pid: pid, stat: try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
            exists: { kill(pid, 0) == 0 || errno == EPERM }
        )
    }

    /// `current`'s answer from what was read: the stat's identity when
    /// there is one; when there is none, the PID alone while kill(2) still
    /// finds a process with it — a stat that cannot be read is no proof
    /// that the process is gone.
    nonisolated static func resolve(pid: Int32, stat: String?, exists: () -> Bool) -> AutomationProcessIdentity? {
        guard let stat else { return exists() ? AutomationProcessIdentity(pid: pid, startTime: nil) : nil }
        return parse(stat: stat, pid: pid)
    }

    /// Whether `other` is this very process, as far as the two can tell: the
    /// same PID, and the same start time unless one of them could not read
    /// it — two unreadable identities with one PID included. That a start
    /// time read once cannot be read again says nothing of the process, so
    /// a PID alone matches either.
    public nonisolated func isSameProcess(as other: AutomationProcessIdentity) -> Bool {
        guard pid == other.pid else { return false }
        guard let startTime, let otherStart = other.startTime else { return true }
        return startTime == otherStart
    }

    /// The fields of `/proc/<pid>/stat` after the command name, which is in
    /// parentheses and may hold spaces and parentheses of its own: the
    /// state, 18 more, then the start time.
    nonisolated static func parse(stat: String, pid: Int32) -> AutomationProcessIdentity? {
        guard let close = stat.lastIndex(of: ")") else { return nil }
        let fields = stat[stat.index(after: close)...].split(separator: " ")
        guard fields.count > 19, let state = fields[0].first, state != "Z", state != "X",
              let startTime = UInt64(fields[19])
        else { return nil }
        return AutomationProcessIdentity(pid: pid, startTime: startTime)
    }

    /// Whether this very process still runs: its PID is held by a process
    /// that started when it did, and that is no zombie.
    ///
    /// Not `kill(pid, 0)`, macOS's check: a zombie answers it, and a
    /// command killed with its pane can wait a while to be reaped; and a
    /// PID reused by a process of this user's answers it too. Only where
    /// the stat cannot be read is kill(2) all there is to go by.
    public nonisolated var isRunning: Bool {
        Self.current(pid: pid).map(isSameProcess) ?? false
    }
}

/// The one preview `terminal +themes` may have running, and what ends it.
///
/// A preview belongs to one invocation of the command (its `id`) and to the
/// process that sent it — the socket's peer, as the kernel names it, with
/// its start time; never a PID the request claims. It ends when that
/// invocation saves or cancels — and, because a command can die without
/// doing either (killed, or its pane closed under it), whenever that
/// process is gone: it is checked twice a second while a preview lasts, as
/// macOS checks, and a preview whose process has exited, or whose PID now
/// belongs to another process, is restored on the next check. A preview
/// never writes the settings, so a preview the app itself never ends — it
/// quits or crashes first — is gone at the next launch too.
///
/// Ownership: the router owns it; `control` is the app's.
public final class AutomationThemePreviews {
    struct Owner: Equatable {
        var id: String
        var process: AutomationProcessIdentity
        /// Which preview this was, counting every one begun: set by `begin`.
        var number: UInt64 = 0
    }

    /// An invocation that began a preview: the number of the last one it
    /// began, and the process it asked from.
    struct Invocation: Equatable {
        var number: UInt64
        var process: AutomationProcessIdentity
    }

    /// Set by the app; nil answers the preview methods `not_available`.
    public var control: AutomationThemeControl?
    /// Whether the previewing process still runs, for the monitor; a test
    /// stands in for the kernel.
    var processIsRunning: (AutomationProcessIdentity) -> Bool = { $0.isRunning }
    /// The invocation whose preview is showing.
    private(set) var owner: Owner?
    /// The process whose preview is showing, if any — for a check that
    /// ends it the hard way.
    public var ownerPID: Int32? { owner?.process.pid }
    private var monitor: DispatchSourceTimer?
    /// How many previews have begun: the number the last one was given.
    /// Only ever grows.
    private(set) var previewCount: UInt64 = 0
    /// The invocations that began a preview, by ID. One whose number is
    /// below `previewCount` was replaced: a later preview began, and only
    /// another invocation's can have, since this one's would have given it
    /// that later number. Such an invocation may preview again, but its
    /// save is refused even once the preview that replaced it has ended: it
    /// would otherwise save over whatever the user did since.
    ///
    /// The comparison needs no list of replaced invocations, so none is
    /// forgotten after so many others — an earlier list kept 64, and the
    /// 65th-oldest could save again. What bounds the table is that an
    /// invocation whose process is gone is dropped at the next preview: it
    /// can save nothing any more, and its ID asked from another process is
    /// no different from an invocation that never previewed, which may
    /// save. A live process keeps at most `invocationsPerProcess`, the
    /// newest: only its own oldest are dropped past that, and only by its
    /// beginning that many more.
    private(set) var invocations: [String: Invocation] = [:]
    /// Far more than one command runs: `terminal +themes` is one
    /// invocation per process.
    static let invocationsPerProcess = 64

    /// How often a preview's process is looked for — macOS's interval.
    static let monitorInterval: TimeInterval = 0.5

    init() {}

    deinit {
        monitor?.cancel()
    }

    func begin(_ owner: Owner, check: @escaping @MainActor () -> Void) {
        previewCount += 1
        var owner = owner
        owner.number = previewCount
        invocations[owner.id] = nil
        invocations = invocations.filter { processIsRunning($0.value.process) }
        let sameProcess = invocations.filter { $0.value.process.isSameProcess(as: owner.process) }
        if sameProcess.count >= Self.invocationsPerProcess {
            for (id, _) in sameProcess.sorted(by: { $0.value.number < $1.value.number })
                .prefix(sameProcess.count - Self.invocationsPerProcess + 1) {
                invocations[id] = nil
            }
        }
        invocations[owner.id] = Invocation(number: owner.number, process: owner.process)
        self.owner = owner
        guard monitor == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.monitorInterval, repeating: Self.monitorInterval)
        timer.setEventHandler { MainActor.assumeIsolated { check() } }
        timer.resume()
        monitor = timer
    }

    func clear() {
        owner = nil
        monitor?.cancel()
        monitor = nil
    }

    /// Whether invocation `id`, asking from `process`, is the one whose
    /// preview shows: the same invocation, from the process that began it
    /// (`isSameProcess`).
    func isOwner(_ id: String, process: AutomationProcessIdentity?) -> Bool {
        guard let owner, let process else { return false }
        return owner.id == id && owner.process.isSameProcess(as: process)
    }

    /// Whether invocation `id` began a preview that a later one replaced.
    func wasReplaced(_ id: String) -> Bool {
        guard let number = invocations[id]?.number else { return false }
        return number < previewCount
    }
}

extension AutomationRouter {
    // MARK: - theme.preview, theme.save, theme.cancel

    /// `theme.preview`: `id` names the invocation, `appearance` is `dark` or
    /// `light`, `theme` a name that appearance offers — the macOS
    /// notification's fields, as parameters. The preview is `peer`'s, the
    /// process on the socket's other end; a `pid` parameter, which macOS's
    /// notification carries and the command no longer sends, is not read.
    /// A preview from another invocation is replaced, as on macOS.
    func previewTheme(_ request: KeroAutomationRequest, peer: AutomationProcessIdentity?) -> KeroAutomationResponse {
        guard let control = themePreviews.control else { return themesNotAvailable(request) }
        guard let id = Self.previewID(request), let choice = Self.themeChoice(request) else {
            return failure(
                request, "invalid_params", "theme.preview needs an id, an appearance of dark or light, and a theme."
            )
        }
        // A preview the monitor would end on its first check is not begun:
        // a peer gone before its request was routed, or none known at all.
        guard let peer, themePreviews.processIsRunning(peer) else {
            return failure(request, "process_not_found", "The process asking for the preview is not running.")
        }
        guard control.preview(choice.name, choice.dark) else { return unknownTheme(request, choice) }
        themePreviews.begin(AutomationThemePreviews.Owner(id: id, process: peer)) { [weak self] in
            self?.checkThemePreviewOwner()
        }
        return success(request, Self.themeResult(choice))
    }

    /// `theme.save`: saves the theme and ends the invocation's preview.
    /// While a preview shows, only its invocation, asking from the process
    /// that began it, saves. An invocation whose preview another replaced
    /// saves nothing — macOS ignores it; here it is told — and goes on
    /// being refused after that other preview has ended too.
    func saveTheme(_ request: KeroAutomationRequest, peer: AutomationProcessIdentity?) -> KeroAutomationResponse {
        guard let control = themePreviews.control else { return themesNotAvailable(request) }
        guard let id = Self.previewID(request), let choice = Self.themeChoice(request) else {
            return failure(
                request, "invalid_params", "theme.save needs an id, an appearance of dark or light, and a theme."
            )
        }
        let replaced = themePreviews.owner != nil
            ? !themePreviews.isOwner(id, process: peer) : themePreviews.wasReplaced(id)
        if replaced {
            return failure(request, "preview_replaced", "Another terminal +themes is previewing a theme.")
        }
        guard control.save(choice.name, choice.dark) else { return unknownTheme(request, choice) }
        themePreviews.clear()
        return success(request, Self.themeResult(choice))
    }

    /// `theme.cancel`: restores the saved themes if the invocation's preview
    /// is still the one showing, asked by the process that began it;
    /// `restored` says whether it was.
    func cancelThemePreview(_ request: KeroAutomationRequest, peer: AutomationProcessIdentity?) -> KeroAutomationResponse {
        guard let control = themePreviews.control else { return themesNotAvailable(request) }
        guard let id = Self.previewID(request) else {
            return failure(request, "invalid_params", "theme.cancel needs the id its preview was sent with.")
        }
        let restored = themePreviews.isOwner(id, process: peer)
        if restored {
            themePreviews.clear()
            control.restore()
        }
        return success(request, .object(["restored": .bool(restored)]))
    }

    /// The monitor's tick: restores the saved themes once the previewing
    /// process is gone. Nothing once the service has stopped — the app is
    /// quitting, and the preview was never saved.
    func checkThemePreviewOwner() {
        guard let owner = themePreviews.owner else { return }
        guard !isStopped else {
            themePreviews.clear()
            return
        }
        guard !themePreviews.processIsRunning(owner.process) else { return }
        themePreviews.clear()
        themePreviews.control?.restore()
    }

    // MARK: - Parameters

    private static func previewID(_ request: KeroAutomationRequest) -> String? {
        guard let id = request.params["id"]?.stringValue, !id.isEmpty, id.utf8.count <= 128 else { return nil }
        return id
    }

    private static func themeChoice(_ request: KeroAutomationRequest) -> (name: String, dark: Bool)? {
        let dark: Bool
        switch request.params["appearance"]?.stringValue {
        case "dark": dark = true
        case "light": dark = false
        default: return nil
        }
        // No control characters: the name comes back in an error message,
        // which the command prints to the terminal.
        guard let name = request.params["theme"]?.stringValue, !name.isEmpty, name.utf8.count <= 256,
              ShellText.isSafeToType(name)
        else { return nil }
        return (name, dark)
    }

    private static func themeResult(_ choice: (name: String, dark: Bool)) -> KeroJSONValue {
        .object(["theme": .string(choice.name), "appearance": .string(choice.dark ? "dark" : "light")])
    }

    private func unknownTheme(
        _ request: KeroAutomationRequest, _ choice: (name: String, dark: Bool)
    ) -> KeroAutomationResponse {
        failure(
            request, "unknown_theme", "Terminal offers no \(choice.dark ? "dark" : "light") theme named \(choice.name)."
        )
    }

    private func themesNotAvailable(_ request: KeroAutomationRequest) -> KeroAutomationResponse {
        failure(request, "not_available", "This Terminal build cannot preview themes.")
    }
}
