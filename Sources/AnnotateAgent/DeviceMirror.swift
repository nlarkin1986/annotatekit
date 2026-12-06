// Gets Sends off physical devices. On a device the app writes bundles into its own container
// (Documents/.annotate), which the Mac can't see as files, so the hub process copies each new one
// over the developer connection (USB or Wi-Fi, via `DeviceBridge`) into this project's
// `.annotate/sessions/`. From there every consumer picks it up exactly like a Simulator bundle.
// Status and presence go the other way, into the container, where the app already polls for them.
// Replies come back: while the agent has a question open on a mirrored session, the user's answers
// (`replies.json`, written by the app in its container) are pulled into the Mac's session folder,
// and the session stays tracked until it is final with no question open, or `trackingLimit` passes.
// Routing: a bundle belongs here when the `Annotate.install()` file it names sits in this checkout,
// so builds from two worktrees reach the agent in each. The host app needs no setup for any of it:
// no network permission and no Info.plist keys, just a development build on a paired device.

import AnnotateCore
import Foundation

public struct RemoteDevice: Sendable, Equatable {
    public var id: String
    public var name: String
    /// False when CoreDevice reports an unavailable tunnel with no active transport (e.g. stale or
    /// powered-off pairings), so discovery skips wasted per-app queries that would stall polling.
    public var isReachable: Bool

    public init(id: String, name: String, isReachable: Bool = true) {
        self.id = id
        self.name = name
        self.isReachable = isReachable
    }
}

public struct RemoteFile: Sendable, Equatable {
    /// Relative to the folder that was listed.
    public var path: String
    public var isDirectory: Bool
    public var modified: Date?

    public init(path: String, isDirectory: Bool = false, modified: Date? = nil) {
        self.path = path
        self.isDirectory = isDirectory
        self.modified = modified
    }
}

/// The transport to devices; `DeviceCtlBridge` on macOS, a fake in tests.
public protocol DeviceBridge: Sendable {
    /// Paired physical devices.
    func devices() async throws -> [RemoteDevice]
    /// Apps installed from Xcode: their data containers are readable and writable.
    func developerApps(on device: String) async throws -> [String]
    /// Every file under `path` in the app's data container, recursively.
    func files(on device: String, app: String, path: String) async throws -> [RemoteFile]
    /// Copies a file or folder out of the container; `local` is the new item's path.
    func copy(from path: String, on device: String, app: String, to local: URL) async throws
    func copy(_ local: URL, to path: String, on device: String, app: String) async throws
}

public actor DeviceMirror {
    /// Where AnnotateKit writes on a device, inside the app's data container.
    public static let remoteRoot = "Documents/.annotate"
    /// Polling for an app that's open (its `app.json` changed recently).
    static let hotInterval: TimeInterval = 2
    /// Polling for this project's own app while it's closed/relaunching, so the first Send and
    /// presence sync after launch or crash recovery happen almost immediately.
    static let warmInterval: TimeInterval = 3
    /// Upper cap on exponential backoff when a warm/project app fails to list (e.g. sleeping device).
    static let warmMaxBackoff: TimeInterval = 30
    /// Polling for any other development build, in case it carries AnnotateKit too.
    static let coldInterval: TimeInterval = 60
    /// A cold build whose listing keeps failing (no AnnotateKit, or it never sent) doubles its
    /// interval per miss up to this many times: 60 s grows to 16 min. A phone carries dozens of
    /// development builds and each listing is a devicectl round trip of half a second or more.
    static let coldBackoffSteps = 4
    /// Sessions kept in the Mac's folder past the history window, like the app's own default
    /// (`AnnotateOptions.keepsSessions`): on a device the app prunes its container, not the Mac copy.
    static let keptSessions = 30
    /// Re-list paired devices (fast local CoreDevice lookup, ~40ms) so a phone waking from sleep
    /// reconnects within seconds instead of waiting 20s.
    static let discoveryInterval: TimeInterval = 4
    /// Re-list developer apps on an already-known reachable device this often.
    static let appsDiscoveryInterval: TimeInterval = 30
    /// An app whose `app.json` hasn't changed in this long counts as closed. Wide enough that a
    /// slow multi-screen bundle upload over Wi-Fi never demotes an active device out of hot mode.
    static let openWindow: TimeInterval = 30
    /// Push presence to an open app this often — nearly 9x inside `AgentPresenceFile.staleAfter`.
    static let presenceInterval: TimeInterval = 4
    /// Gentle keepalive push to a recognised project app while closed, so `agent.json` is already
    /// fresh on the device the instant the app launches or relaunches.
    static let warmPresenceInterval: TimeInterval = 12
    /// Re-read an app's `app.json` this often: a reinstall from another checkout changes it.
    static let beaconRefresh: TimeInterval = 60
    /// Stop forwarding status for a session after this long (the app stops polling at the same age).
    static let trackingLimit: TimeInterval = 3600
    /// A device that failed to list its apps is left alone this long.
    static let backoff: TimeInterval = 30

    struct Target: Hashable, Sendable {
        let device: String
        let app: String
    }

    struct TargetState {
        /// Matches a bundle id from this project's Xcode project: polled warm before it says anything.
        var isProjectApp: Bool
        var lastPolled: Date = .distantPast
        var beaconStamp: Date?
        var lastBeaconChange: Date?
        var beaconCheckedAt: Date = .distantPast
        /// From `app.json`: nil until read, false when the build is from another checkout.
        var belongsHere: Bool?
        var lastPresencePush: Date = .distantPast
        /// Last `.annotate/t3.json` bytes pushed to this device so we only copy when threads change.
        var lastT3ContextData: Data?
        /// Failed listings in a row; backs off cold polling.
        var misses = 0
    }

    struct Mirrored {
        let target: Target
        let since: Date
        var forwarded: Data?
        /// Last time the device's `replies.json` was pulled; throttled to `hotInterval`.
        var repliesPulledAt: Date = .distantPast
    }

    let outputDirectory: URL
    let projectRoot: URL
    let cutoffID: String
    let bridge: DeviceBridge
    let projectBundleIDs: [String]
    let log: @Sendable (String) -> Void

    private var lastDiscovery: Date = .distantPast
    private var lastAppsDiscovery: [String: Date] = [:]
    private var targets: [Target: TargetState] = [:]
    private var deviceNames: [String: String] = [:]
    private var backoffUntil: [String: Date] = [:]
    private var mirrored: [String: Mirrored] = [:]
    /// Session ids already decided: mirrored, another checkout's, or unreadable.
    private var seen: Set<String> = []
    private var announcedTargets: Set<Target> = []
    /// Per-device background work currently executing in live mode so a slow/sleeping phone never
    /// delays the next 1s tick on an active phone.
    private var inFlightDevices: [String: Task<Void, Never>] = [:]
    private var discoveryTask: Task<Void, Never>?

    public init(
        outputDirectory: URL,
        cutoffID: String,
        bridge: DeviceBridge,
        projectBundleIDs: [String]? = nil,
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.outputDirectory = outputDirectory
        self.projectRoot = outputDirectory.deletingLastPathComponent()
        self.cutoffID = cutoffID
        self.bridge = bridge
        self.projectBundleIDs = projectBundleIDs ?? BundleIDPattern.scan(projectRoot: outputDirectory.deletingLastPathComponent())
        self.log = log
    }

    /// One synchronous pass; used by deterministic tests and one-shot callers.
    public func tick(now: Date = Date()) async {
        let clock: @Sendable () -> Date = { now }
        if now.timeIntervalSince(lastDiscovery) >= Self.discoveryInterval {
            await discover(clock: clock)
        }
        var deviceIDs = Set(targets.keys.map(\.device))
        deviceIDs.formUnion(mirrored.values.map(\.target.device))
        await withTaskGroup(of: Void.self) { group in
            for deviceID in deviceIDs {
                group.addTask {
                    await self.processDevice(deviceID, clock: clock)
                }
            }
        }
    }

    /// Non-blocking live pass called by `AgentRuntime.mirrorLoop()` once a second.
    /// Each physical device runs in its own independent task with live wall-clock timestamps so a
    /// sleeping or slow Wi-Fi phone can never delay polling, mirroring, or presence pushes on an
    /// active phone.
    public func tickLive() async {
        let clock: @Sendable () -> Date = Date.init
        let start = clock()
        if start.timeIntervalSince(lastDiscovery) >= Self.discoveryInterval {
            if targets.isEmpty {
                await discover(clock: clock)
            } else if discoveryTask == nil {
                lastDiscovery = start
                discoveryTask = Task { [weak self] in
                    await self?.discover(clock: clock)
                    await self?.clearDiscoveryTask()
                }
            }
        }
        var deviceIDs = Set(targets.keys.map(\.device))
        deviceIDs.formUnion(mirrored.values.map(\.target.device))
        for deviceID in deviceIDs where inFlightDevices[deviceID] == nil {
            inFlightDevices[deviceID] = Task { [weak self] in
                await self?.processDevice(deviceID, clock: clock)
                await self?.clearDeviceTask(deviceID)
            }
        }
    }

    /// Cancels any live background device tasks when the hub stops.
    public func stop() {
        discoveryTask?.cancel()
        discoveryTask = nil
        for task in inFlightDevices.values {
            task.cancel()
        }
        inFlightDevices.removeAll()
    }

    private func clearDiscoveryTask() {
        discoveryTask = nil
    }

    private func clearDeviceTask(_ deviceID: String) {
        inFlightDevices[deviceID] = nil
    }

    private func processDevice(_ deviceID: String, clock: @Sendable () -> Date) async {
        // Push overdue presence FIRST for already-open apps so a subsequent large session copy
        // starts with a fresh heartbeat already on the device.
        await pushPresence(forDevice: deviceID, openOnly: true, clock: clock)

        let now = clock()
        let due = targets.keys.filter { $0.device == deviceID && isDue($0, now: now) }
        let (cold, warm) = due.reduce(into: ([Target](), [Target]())) { split, target in
            if let state = targets[target], state.lastPolled != .distantPast, isCold(state, now: now) {
                split.0.append(target)
            } else {
                split.1.append(target)
            }
        }
        for target in warm {
            await poll(target, clock: clock)
        }
        if let target = cold.min(by: { (targets[$0]?.lastPolled ?? .distantPast) < (targets[$1]?.lastPolled ?? .distantPast) }) {
            await poll(target, clock: clock)
        }
        await forwardStatuses(forDevice: deviceID, clock: clock)
        await pushPresence(forDevice: deviceID, openOnly: false, clock: clock)
    }

    // MARK: Discovery

    private func discover(clock: @Sendable () -> Date) async {
        lastDiscovery = clock()
        guard let devices = try? await bridge.devices() else { return }
        let now = clock()
        var live: Set<Target> = []
        var queryable: [RemoteDevice] = []
        for device in devices {
            deviceNames[device.id] = device.name
            guard device.isReachable else {
                // Clear apps timestamp so the moment this phone wakes up, we re-discover its apps immediately.
                lastAppsDiscovery[device.id] = nil
                continue
            }
            if let until = backoffUntil[device.id], until > now {
                live.formUnion(targets.keys.filter { $0.device == device.id })
                continue
            }
            let lastApps = lastAppsDiscovery[device.id] ?? .distantPast
            if now.timeIntervalSince(lastApps) < Self.appsDiscoveryInterval,
               targets.keys.contains(where: { $0.device == device.id }) {
                live.formUnion(targets.keys.filter { $0.device == device.id })
                continue
            }
            queryable.append(device)
        }

        let bridge = self.bridge
        let results: [(String, [String]?)] = await withTaskGroup(of: (String, [String]?).self) { group in
            for device in queryable {
                group.addTask {
                    let apps = try? await bridge.developerApps(on: device.id)
                    return (device.id, apps)
                }
            }
            var collected: [(String, [String]?)] = []
            for await item in group {
                collected.append(item)
            }
            return collected
        }

        let finished = clock()
        for (deviceID, apps) in results {
            guard let apps else {
                // Paired but out of reach (asleep, off the network): keep what we knew, try later
                backoffUntil[deviceID] = finished.addingTimeInterval(Self.backoff)
                live.formUnion(targets.keys.filter { $0.device == deviceID })
                continue
            }
            backoffUntil[deviceID] = nil
            lastAppsDiscovery[deviceID] = finished
            for app in apps {
                let target = Target(device: deviceID, app: app)
                live.insert(target)
                if targets[target] == nil {
                    targets[target] = TargetState(isProjectApp: BundleIDPattern.matches(app, anyOf: projectBundleIDs))
                }
            }
        }
        targets = targets.filter { live.contains($0.key) }
    }

    private func isDue(_ target: Target, now: Date) -> Bool {
        guard let state = targets[target] else { return false }
        if let until = backoffUntil[target.device], until > now { return false }
        return now.timeIntervalSince(state.lastPolled) >= interval(for: state, now: now)
    }

    private func interval(for state: TargetState, now: Date) -> TimeInterval {
        if state.belongsHere == false { return Self.coldInterval }
        let isWarmTarget = state.isProjectApp || state.belongsHere == true || isOpen(state, now: now)
        if state.misses > 0 {
            if isWarmTarget {
                return min(Self.warmMaxBackoff, Self.warmInterval * Double(1 << min(state.misses, 3)))
            }
            return Self.coldInterval * Double(1 << min(state.misses, Self.coldBackoffSteps))
        }
        if isOpen(state, now: now) { return Self.hotInterval }
        if state.isProjectApp || state.belongsHere == true { return Self.warmInterval }
        return Self.coldInterval
    }

    private func isCold(_ state: TargetState, now: Date) -> Bool {
        interval(for: state, now: now) >= Self.coldInterval
    }

    private func isOpen(_ state: TargetState, now: Date) -> Bool {
        state.lastBeaconChange.map { now.timeIntervalSince($0) < Self.openWindow } ?? false
    }

    // MARK: Polling

    private func poll(_ target: Target, clock: @Sendable () -> Date) async {
        targets[target]?.lastPolled = clock()
        // Fails while the app has never sent (no .annotate folder yet) or the device is asleep
        guard let files = try? await bridge.files(on: target.device, app: target.app, path: Self.remoteRoot) else {
            targets[target]?.misses += 1
            return
        }
        let now = clock()
        targets[target]?.lastPolled = now
        targets[target]?.misses = 0

        if let stamp = files.first(where: { $0.path == AgentPresenceFile.appFile })?.modified {
            if targets[target]?.beaconStamp != stamp {
                targets[target]?.beaconStamp = stamp
                targets[target]?.lastBeaconChange = now
            }
        }
        let hasBeaconFile = files.contains { $0.path == AgentPresenceFile.appFile }
        if let state = targets[target],
           hasBeaconFile,
           (state.belongsHere == nil || isOpen(state, now: now)),
           now.timeIntervalSince(state.beaconCheckedAt) >= Self.beaconRefresh {
            await readBeacon(target, clock: clock)
        }
        if targets[target]?.belongsHere == false { return }

        var mirroredAny = false
        for id in Self.completeSessionIDs(in: files) where id >= cutoffID && !seen.contains(id) {
            seen.insert(id)
            if await mirror(id, from: target, clock: clock) {
                mirroredAny = true
            }
        }
        if mirroredAny {
            // Mirroring proves the app is active right now — refresh presence immediately.
            let doneAt = clock()
            targets[target]?.lastBeaconChange = doneAt
            targets[target]?.lastPresencePush = .distantPast
        }
    }

    private func readBeacon(_ target: Target, clock: @Sendable () -> Date) async {
        targets[target]?.beaconCheckedAt = clock()
        let local = stagingDirectory().appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: local) }
        guard (try? await bridge.copy(from: "\(Self.remoteRoot)/\(AgentPresenceFile.appFile)", on: target.device, app: target.app, to: local)) != nil,
              let data = try? Data(contentsOf: local),
              let beacon = try? AnnotationSession.decoder.decode(AppBeacon.self, from: data) else { return }
        let belongs = Self.belongs(installFile: beacon.installFile, bundleID: beacon.bundleID ?? target.app, to: projectRoot, projectBundleIDs: projectBundleIDs)
        if targets[target]?.belongsHere != belongs {
            targets[target]?.belongsHere = belongs
            if belongs, announcedTargets.insert(target).inserted {
                log("annotate: connected to \(target.app) on \(deviceNames[target.device] ?? target.device)")
            }
        }
    }

    @discardableResult
    private func mirror(_ id: String, from target: Target, clock: @Sendable () -> Date) async -> Bool {
        let fileManager = FileManager.default
        let destination = SessionInbox.sessionDirectory(id, in: outputDirectory)
        guard !fileManager.fileExists(atPath: destination.path) else { return false }
        let staging = stagingDirectory().appendingPathComponent("\(id)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? fileManager.removeItem(at: staging) }
        let remote = "\(Self.remoteRoot)/\(SessionWriter.sessionsFolder)/\(id)"
        do {
            try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
            // session.json alone first: it says whether the bundle is ours before the images come over
            let probe = staging.appendingPathComponent(SessionInbox.sessionFile)
            try await bridge.copy(from: "\(remote)/\(SessionInbox.sessionFile)", on: target.device, app: target.app, to: probe)
            let session = try AnnotationSession.decoder.decode(AnnotationSession.self, from: Data(contentsOf: probe))
            guard session.id == id,
                  Self.belongs(installFile: session.app.installFile, bundleID: session.app.bundleID, to: projectRoot, projectBundleIDs: projectBundleIDs) else {
                return false
            }
            let bundle = staging.appendingPathComponent("bundle", isDirectory: true)
            try await bridge.copy(from: remote, on: target.device, app: target.app, to: bundle)
            guard fileManager.fileExists(atPath: bundle.appendingPathComponent(SessionInbox.sessionFile).path) else { return false }
            // The app may have marked it already (an old claim); status is the Mac side's to write
            try? fileManager.removeItem(at: bundle.appendingPathComponent(SessionInbox.statusFile))
            let promptURL = bundle.appendingPathComponent(SessionInbox.promptFile)
            if let prompt = try? String(contentsOf: promptURL, encoding: .utf8) {
                try Data(Self.relocatedPrompt(prompt, to: destination).utf8).write(to: promptURL, options: .atomic)
            }
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            // A rename, so watchers never see a half-copied bundle
            try fileManager.moveItem(at: bundle, to: destination)
            try? Data("\(SessionWriter.sessionsFolder)/\(id)\n".utf8)
                .write(to: outputDirectory.appendingPathComponent("latest"), options: .atomic)
            let landedAt = clock()
            mirrored[id] = Mirrored(target: target, since: landedAt)
            // Consumers scan every session folder twice a second, so the Mac copy can't grow forever
            SessionInbox.prune(keeping: Self.keptSessions, in: outputDirectory, now: landedAt)
            if targets[target]?.belongsHere == nil { targets[target]?.belongsHere = true }
            log("annotate: session \(id) arrived from \(deviceNames[target.device] ?? target.device)")
            return true
        } catch {
            log("annotate: couldn't copy session \(id) from \(deviceNames[target.device] ?? target.device): \(error)")
            return false
        }
    }

    // MARK: Back to the device

    /// Sends each mirrored session's status to the device and, while the agent has a question open,
    /// brings the user's replies back.
    private func forwardStatuses(forDevice deviceID: String, clock: @Sendable () -> Date) async {
        let deviceEntries = mirrored.filter { $0.value.target.device == deviceID }
        for (id, entry) in deviceEntries {
            let now = clock()
            if now.timeIntervalSince(entry.since) > Self.trackingLimit {
                mirrored[id] = nil
                continue
            }
            let status = SessionInbox.sessionDirectory(id, in: outputDirectory).appendingPathComponent(SessionInbox.statusFile)
            guard let data = try? Data(contentsOf: status) else { continue }
            if data != entry.forwarded {
                let remote = "\(Self.remoteRoot)/\(SessionWriter.sessionsFolder)/\(id)/\(SessionInbox.statusFile)"
                // On failure the next tick retries: `forwarded` still holds the old contents
                if (try? await bridge.copy(status, to: remote, on: entry.target.device, app: entry.target.app)) != nil {
                    mirrored[id]?.forwarded = data
                    // Keep presence fresh alongside live delivery updates.
                    if let targetState = targets[entry.target],
                       clock().timeIntervalSince(targetState.lastPresencePush) >= Self.presenceInterval / 2 {
                        targets[entry.target]?.lastPresencePush = .distantPast
                    }
                }
            }
            let decoded = try? AnnotationSession.decoder.decode(SessionStatus.self, from: data)
            let hasQuestion = decoded?.pins?.contains { $0.state == .question } ?? false
            if hasQuestion, clock().timeIntervalSince(entry.repliesPulledAt) >= Self.hotInterval {
                mirrored[id]?.repliesPulledAt = clock()
                await pullReplies(id, from: entry.target)
            }
            // An agent may ask after reporting done, so a final session stays tracked until its
            // questions are answered; only then is there nothing left to carry either way
            if let decoded, decoded.isFinal, !hasQuestion, mirrored[id]?.forwarded == data {
                mirrored[id] = nil
            }
        }
    }

    /// Copies the device's `replies.json` over the local one when it changed. The app appends to it
    /// on the device, so the device copy is always the complete one.
    private func pullReplies(_ id: String, from target: Target) async {
        let fileManager = FileManager.default
        let local = SessionInbox.sessionDirectory(id, in: outputDirectory).appendingPathComponent(SessionInbox.repliesFile)
        let staging = stagingDirectory().appendingPathComponent("\(id)-replies-\(UUID().uuidString.prefix(8)).json")
        defer { try? fileManager.removeItem(at: staging) }
        let remote = "\(Self.remoteRoot)/\(SessionWriter.sessionsFolder)/\(id)/\(SessionInbox.repliesFile)"
        // Fails until the user first replies: the app creates the file with the first answer
        guard (try? await bridge.copy(from: remote, on: target.device, app: target.app, to: staging)) != nil,
              let data = try? Data(contentsOf: staging),
              data != (try? Data(contentsOf: local)) else { return }
        do {
            // Atomic, so a consumer reading replies never sees half a file
            try data.write(to: local, options: .atomic)
            log("annotate: reply for session \(id) arrived from \(deviceNames[target.device] ?? target.device)")
        } catch {
            log("annotate: couldn't save replies for session \(id): \(error)")
        }
    }

    private func pushPresence(forDevice deviceID: String, openOnly: Bool, clock: @Sendable () -> Date) async {
        let now = clock()
        let local = outputDirectory.appendingPathComponent(AgentPresenceFile.fileName)
        guard AgentPresenceFile.read(in: outputDirectory, now: now) != nil else { return }
        let t3Local = T3Context.fileURL(in: outputDirectory)
        let t3Data = try? Data(contentsOf: t3Local)
        let candidates = targets.filter { $0.key.device == deviceID && $0.value.belongsHere == true }
        for (target, state) in candidates {
            let currentNow = clock()
            let open = isOpen(state, now: currentNow)
            if openOnly && !open { continue }
            // While closed, only push warm keepalives when the device is reachable (no listing misses).
            if !open && state.misses > 0 { continue }
            let pushCadence = open ? Self.presenceInterval : Self.warmPresenceInterval
            let needsPresence = currentNow.timeIntervalSince(state.lastPresencePush) >= pushCadence
            let needsT3 = t3Data != nil && state.lastT3ContextData != t3Data
            guard needsPresence || needsT3 else { continue }
            if needsPresence {
                // Only advance `lastPresencePush` when the copy succeeds, so transient Wi-Fi blips
                // retry on the very next 1s tick instead of waiting a full interval.
                if (try? await bridge.copy(local, to: "\(Self.remoteRoot)/\(AgentPresenceFile.fileName)", on: target.device, app: target.app)) != nil {
                    targets[target]?.lastPresencePush = clock()
                }
            }
            if let t3Data, state.lastT3ContextData != t3Data {
                if (try? await bridge.copy(t3Local, to: "\(Self.remoteRoot)/\(T3Context.fileName)", on: target.device, app: target.app)) != nil {
                    targets[target]?.lastT3ContextData = t3Data
                }
            }
        }
    }

    private func stagingDirectory() -> URL {
        let url = outputDirectory.appendingPathComponent(".incoming", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: Rules

    /// Ids of complete sessions (session.json present) in a listing of `remoteRoot`, oldest first.
    static func completeSessionIDs(in files: [RemoteFile]) -> [String] {
        files.compactMap { file -> String? in
            let parts = file.path.split(separator: "/").map(String.init)
            guard parts.count == 3, parts[0] == SessionWriter.sessionsFolder, parts[2] == SessionInbox.sessionFile,
                  SessionInbox.isValidSessionID(parts[1]) else { return nil }
            return parts[1]
        }
        .sorted()
    }

    /// Whether a build belongs to the checkout at `projectRoot`: its install file sits inside it.
    /// Builds from before `installFile` existed fall back to this project's bundle ids.
    static func belongs(installFile: String?, bundleID: String?, to projectRoot: URL, projectBundleIDs: [String]) -> Bool {
        if let installFile {
            // nil when the path isn't on this Mac: a build from somewhere else
            guard let root = ProjectRoot.locate(fromSourceFile: installFile) else { return false }
            return root.resolvingSymlinksInPath().path == projectRoot.resolvingSymlinksInPath().path
        }
        guard let bundleID else { return false }
        return BundleIDPattern.matches(bundleID, anyOf: projectBundleIDs)
    }

    /// The device wrote its own container path into the prompt; point every mention at the Mac copy.
    static func relocatedPrompt(_ prompt: String, to directory: URL) -> String {
        let marker = "Session: "
        guard let line = prompt.split(separator: "\n", omittingEmptySubsequences: false).first(where: { $0.hasPrefix(marker) }) else {
            return prompt
        }
        let remote = line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
        guard remote.count > 1 else { return prompt }
        return prompt.replacingOccurrences(of: remote, with: directory.path)
    }
}

/// `PRODUCT_BUNDLE_IDENTIFIER` values in a project, used to find its app among a device's
/// development builds before that app has said which checkout it's from.
public enum BundleIDPattern {
    private static let skipped: Set<String> = [".build", "DerivedData", "Pods", "Carthage", "node_modules", "build"]

    /// Values from every `project.pbxproj` and XcodeGen `project.yml` within a few levels of the root,
    /// plus `ios.bundleIdentifier` from Expo's static config (`app.json` / `app.config.json`): an EAS
    /// cloud build often has no local `ios/` folder, so that file is the only place its id is written.
    /// `app.config.js` / `.ts` are code and are never executed here, so apps configured only that way
    /// are recognised by their beacon's `installFile` alone.
    public static func scan(projectRoot: URL, maxDepth: Int = 4) -> [String] {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: projectRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        var found: Set<String> = []
        let rootDepth = projectRoot.standardizedFileURL.pathComponents.count
        while let url = enumerator.nextObject() as? URL {
            let depth = url.standardizedFileURL.pathComponents.count - rootDepth
            let name = url.lastPathComponent
            if skipped.contains(name) || depth > maxDepth {
                enumerator.skipDescendants()
                continue
            }
            if name.hasSuffix(".xcodeproj"), let text = try? String(contentsOf: url.appendingPathComponent("project.pbxproj"), encoding: .utf8) {
                found.formUnion(values(in: text))
            } else if name == "project.yml" || name == "project.yaml", let text = try? String(contentsOf: url, encoding: .utf8) {
                found.formUnion(values(in: text))
            } else if name == "app.json" || name == "app.config.json", let data = try? Data(contentsOf: url),
                      let bundleID = expoBundleID(in: data) {
                found.insert(bundleID)
            }
        }
        return found.sorted()
    }

    static func values(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"PRODUCT_BUNDLE_IDENTIFIER\s*[=:]\s*"?([A-Za-z0-9.\-_$(){}]+)"?"#) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    /// `ios.bundleIdentifier` of an Expo static config. Expo reads the `expo` object when there is one
    /// and the whole file otherwise, so both shapes count. Malformed or unrelated JSON yields nil.
    static func expoBundleID(in data: Data) -> String? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let config = root["expo"] as? [String: Any] ?? root
        guard let ios = config["ios"] as? [String: Any],
              let bundleID = (ios["bundleIdentifier"] as? String)?.trimmingCharacters(in: .whitespaces),
              !bundleID.isEmpty else { return nil }
        return bundleID
    }

    /// Exact match, with `$(VAR)` / `${VAR}` in a pattern matching anything.
    public static func matches(_ bundleID: String, anyOf patterns: [String]) -> Bool {
        patterns.contains { pattern in
            guard pattern.contains("$") else { return pattern == bundleID }
            let parts = pattern.components(separatedBy: CharacterSet(charactersIn: "$"))
            var regex = "^" + NSRegularExpression.escapedPattern(for: parts[0])
            for part in parts.dropFirst() {
                // "(VAR).rest" or "{VAR}.rest": the variable becomes a wildcard, the rest stays literal
                guard let close = part.firstIndex(where: { $0 == ")" || $0 == "}" }) else {
                    regex += NSRegularExpression.escapedPattern(for: "$" + part)
                    continue
                }
                regex += ".*" + NSRegularExpression.escapedPattern(for: String(part[part.index(after: close)...]))
            }
            return bundleID.range(of: regex + "$", options: .regularExpression) != nil
        }
    }
}
