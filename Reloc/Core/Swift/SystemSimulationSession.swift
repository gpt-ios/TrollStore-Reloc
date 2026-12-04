import CoreFoundation
import CoreLocation
import Darwin
import Dispatch
import Foundation

/// TrollStore-only backend: injects location through CoreLocation's private
/// `CLSimulationManager`, which talks to `com.apple.locationd.simulation` over XPC.
///
/// This intentionally does NOT touch MFi/iAP2. It requires the app to be signed
/// with `com.apple.locationd.simulation` and `platform-application`, which is only
/// possible with TrollStore's CoreTrust signing bypass.
final class SystemSimulationSession: LocationInjectionSession {
    typealias EventCallback = @Sendable (ProtocolEvent) -> Void
    typealias SnapshotCallback = @Sendable (SessionSnapshot) -> Void

    let id: UUID
    let locationBox: LiveLocationBox

    private let queue = DispatchQueue(label: "com.reloc.system-simulation", qos: .userInitiated)
    private let stateLock = NSLock()
    private let trajectoryDriver: TrajectoryDriver?
    private let joystickDriver: JoystickDriver?

    private let onEvent: EventCallback
    private let onSnapshot: SnapshotCallback
    private let onTrajectoryProgress: (@Sendable (TrajectoryProgress) -> Void)?
    private let onJoystickProgress: (@Sendable (JoystickProgress) -> Void)?

    private var cancelled = false
    private var active = false
    private var simulationManager: NSObject?
    private var timer: DispatchSourceTimer?
    private var packetCount = 0
    private var lastError: String?
    private var microJitterEnabled: Bool
    private var interval: TimeInterval = 1.0
    private var mode: SessionMode = .send
    private var durationDeadline: Date?
    private var fallbackRealLocation: TargetLocation?

    init(
        id: UUID = UUID(),
        initialLocation: TargetLocation,
        microJitterEnabled: Bool = false,
        trajectoryDriver: TrajectoryDriver? = nil,
        joystickDriver: JoystickDriver? = nil,
        onEvent: @escaping EventCallback,
        onSnapshot: @escaping SnapshotCallback,
        onTrajectoryProgress: (@Sendable (TrajectoryProgress) -> Void)? = nil,
        onJoystickProgress: (@Sendable (JoystickProgress) -> Void)? = nil
    ) {
        self.id = id
        self.locationBox = LiveLocationBox(initialLocation)
        self.microJitterEnabled = microJitterEnabled
        self.trajectoryDriver = trajectoryDriver
        self.joystickDriver = joystickDriver
        self.onEvent = onEvent
        self.onSnapshot = onSnapshot
        self.onTrajectoryProgress = onTrajectoryProgress
        self.onJoystickProgress = onJoystickProgress
    }

    deinit {
        timer?.cancel()
        timer = nil
        if let manager = simulationManager {
            Self.callVoid(manager, "stopLocationSimulation")
            Self.callVoid(manager, "clearSimulatedLocations")
            Self.callVoid(manager, "flush")
        }
    }

    // MARK: - Availability

    /// True only when the private class exists and the app was signed with both
    /// the simulation entitlement and the platform entitlement.
    private static let availability: Bool = {
        guard NSClassFromString("CLSimulationManager") != nil else { return false }
        return hasEntitlement("com.apple.locationd.simulation") &&
            hasEntitlement("platform-application")
    }()

    static var isAvailable: Bool { availability }

    static var entitlementSummary: String {
        let simulation = hasEntitlement("com.apple.locationd.simulation")
        let platform = hasEntitlement("platform-application")
        return "simulation=\(simulation) platform=\(platform)"
    }

    private static func hasEntitlement(_ key: String) -> Bool {
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW) else {
            return false
        }
        defer { dlclose(handle) }
        typealias CreateFn = @convention(c) (CFAllocator?) -> CFTypeRef?
        typealias CopyFn = @convention(c) (CFTypeRef?, CFString, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> CFTypeRef?
        guard let createSymbol = dlsym(handle, "SecTaskCreateFromSelf"),
              let copySymbol = dlsym(handle, "SecTaskCopyValueForEntitlement") else {
            return false
        }
        let create = unsafeBitCast(createSymbol, to: CreateFn.self)
        let copy = unsafeBitCast(copySymbol, to: CopyFn.self)
        guard let task = create(nil) else { return false }
        var error: Unmanaged<CFError>?
        guard let value = copy(task, key as CFString, &error) else { return false }
        if CFGetTypeID(value) == CFBooleanGetTypeID() {
            return CFBooleanGetValue(unsafeDowncast(value, to: CFBoolean.self))
        }
        return true
    }

    // MARK: - LocationInjectionSession

    func start(configuration: SessionConfiguration, mfiSigner: RLMFiSigner?) {
        _ = mfiSigner
        resetCancellation()
        queue.async { [weak self] in
            self?.startOnQueue(configuration: configuration)
        }
    }

    func stop() {
        stateLock.lock()
        if cancelled {
            stateLock.unlock()
            return
        }
        cancelled = true
        stateLock.unlock()
        // Retain the session until the stop work actually runs; otherwise the
        // ViewModel dropping `session` could deallocate us before stop/clear.
        queue.async {
            self.stopOnQueue()
        }
    }

    func currentComparisonLocation() -> TargetLocation {
        trajectoryDriver?.currentTargetLocation()
            ?? joystickDriver?.currentTargetLocation()
            ?? locationBox.get()
    }

    func isTrajectoryWaitingForLock() -> Bool {
        trajectoryDriver?.isWaitingForLock()
            ?? joystickDriver?.isWaitingForLock()
            ?? false
    }

    func markCoreLocationConfirmed(_ confirmed: Bool) {
        if confirmed {
            _ = trajectoryDriver?.releaseStartLock()
            _ = joystickDriver?.releaseStartLock()
            queue.async { [weak self] in
                guard let self, self.isActive else { return }
                self.appendCurrent(reason: "confirmed")
            }
        } else {
            _ = trajectoryDriver?.holdForRelock()
            _ = joystickDriver?.holdForRelock()
        }
    }

    func setTrajectoryPaused(_ paused: Bool) {
        trajectoryDriver?.setPaused(paused)
    }

    func setTrajectorySpeed(_ mps: Double) {
        trajectoryDriver?.setTargetSpeed(mps)
    }

    func setTrajectoryPreset(_ preset: RouteTransportPreset) {
        trajectoryDriver?.setPreset(preset)
    }

    func setTrajectoryLoopMode(_ mode: RouteLoopMode) {
        trajectoryDriver?.setLoopMode(mode)
    }

    func setTrajectoryRealisticMotion(_ enabled: Bool) {
        trajectoryDriver?.setRealisticMotionEnabled(enabled)
        joystickDriver?.setRealisticMotionEnabled(enabled)
    }

    func setTrajectoryBriefStops(_ enabled: Bool) {
        trajectoryDriver?.setBriefStopsEnabled(enabled)
    }

    func setJoystickVector(magnitude: Double, headingDegrees: Double?) {
        _ = joystickDriver?.setInput(magnitude: magnitude, headingDegrees: headingDegrees)
    }

    func setJoystickSpeed(_ mps: Double) {
        joystickDriver?.setMaxSpeed(mps)
    }

    func setJoystickCruiseLocked(_ locked: Bool) {
        joystickDriver?.setCruiseLocked(locked)
    }

    func updateJoystickAltitude(_ altitude: Double) {
        joystickDriver?.updateAltitude(altitude)
    }

    func setMicroJitterEnabled(_ enabled: Bool) {
        stateLock.lock()
        microJitterEnabled = enabled
        stateLock.unlock()
    }

    func setFallbackRealLocation(_ location: TargetLocation?) {
        stateLock.lock()
        fallbackRealLocation = location
        stateLock.unlock()
    }

    func triggerFastBurst(seconds: TimeInterval) {
        _ = seconds
        queue.async { [weak self] in
            guard let self, self.isActive else { return }
            self.appendCurrent(reason: "burst")
        }
    }

    func notifyLocationUpdated(resetKalman: Bool, burstSeconds: TimeInterval) {
        _ = resetKalman
        _ = burstSeconds
        guard trajectoryDriver == nil, joystickDriver == nil else { return }
        queue.async { [weak self] in
            guard let self, self.isActive else { return }
            self.appendCurrent(reason: "target-update")
        }
    }

    func requestLinkReconnect(reason: String) {
        _ = reason
    }

    func wakeForImmediateReconnect() {}

    // MARK: - Queue work

    private var isActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return active && !cancelled
    }

    private var isCancelled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelled
    }

    private func resetCancellation() {
        stateLock.lock()
        cancelled = false
        stateLock.unlock()
    }

    private func startOnQueue(configuration: SessionConfiguration) {
        guard !isCancelled else { return }
        stateLock.lock()
        active = true
        packetCount = 0
        lastError = nil
        mode = configuration.mode
        durationDeadline = configuration.durationSeconds > 0
            ? Date().addingTimeInterval(configuration.durationSeconds)
            : nil
        let hasDriver = trajectoryDriver != nil || joystickDriver != nil
        interval = hasDriver ? 1.0 : max(1.0, min(configuration.intervalSeconds, 2.0))
        stateLock.unlock()

        emitSnapshot()
        emitEvent("system_simulation_starting")

        guard let manager = Self.makeManager() else {
            failOnQueue("CLSimulationManager 初始化失败")
            return
        }
        simulationManager = manager

        guard manager.responds(to: NSSelectorFromString("startLocationSimulation")) else {
            failOnQueue("startLocationSimulation 不可用")
            return
        }
        _ = manager.perform(NSSelectorFromString("startLocationSimulation"))
        emitEvent("system_simulation_start_called")

        guard waitForConnection(manager) else {
            failOnQueue("未能建立 com.apple.locationd.simulation XPC 连接（entitlement 不足或被系统拒绝）")
            return
        }
        emitEvent("system_simulation_connected")

        appendCurrent(reason: "initial")
        scheduleTimer()
    }

    private func stopOnQueue() {
        stateLock.lock()
        active = false
        stateLock.unlock()
        cancelTimer()
        if let manager = simulationManager {
            Self.callVoid(manager, "stopLocationSimulation")
            Self.callVoid(manager, "clearSimulatedLocations")
            Self.callVoid(manager, "flush")
        }
        simulationManager = nil
        emitEvent("system_simulation_stopped")
        emitSnapshot()
    }

    private func failOnQueue(_ message: String) {
        lastError = message
        if let manager = simulationManager {
            Self.callVoid(manager, "stopLocationSimulation")
            Self.callVoid(manager, "clearSimulatedLocations")
            Self.callVoid(manager, "flush")
        }
        simulationManager = nil
        stateLock.lock()
        active = false
        stateLock.unlock()
        cancelTimer()
        emitEvent("system_simulation_error", details: ["detail": message], isError: true)
        emitSnapshot()
    }

    private func scheduleTimer() {
        cancelTimer()
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(100))
        source.setEventHandler { [weak self] in
            self?.tick()
        }
        timer = source
        source.resume()
    }

    private func cancelTimer() {
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        guard isActive else { return }
        if let deadline = durationDeadline, Date() >= deadline {
            stopOnQueue()
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        var target = locationBox.get()
        let jitter = isMicroJitterEnabled

        if let trajectoryDriver {
            let step = trajectoryDriver.advance(toMonotonicTime: now, stationaryJitter: jitter)
            target = step.location
            locationBox.set(target)
            onTrajectoryProgress?(step.progress)
        } else if let joystickDriver {
            let step = joystickDriver.advance(toMonotonicTime: now, stationaryJitter: jitter)
            target = step.location
            locationBox.set(target)
            onJoystickProgress?(step.progress)
        } else if jitter {
            target = CoordinateTransform.applyMicroJitter(to: target)
        }

        append(target, reason: "tick")
    }

    private var isMicroJitterEnabled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return microJitterEnabled
    }

    private func appendCurrent(reason: String) {
        append(locationBox.get(), reason: reason)
    }

    private func append(_ target: TargetLocation, reason: String) {
        guard let manager = simulationManager else { return }
        let selector = NSSelectorFromString("appendSimulatedLocation:")
        guard manager.responds(to: selector) else {
            failOnQueue("appendSimulatedLocation: 不可用")
            return
        }

        let altitude = target.altitude.isFinite ? min(50_000.0, max(-500.0, target.altitude)) : 10.0
        let course = target.courseDegrees.isFinite
            ? ((target.courseDegrees.truncatingRemainder(dividingBy: 360.0)) + 360.0)
                .truncatingRemainder(dividingBy: 360.0)
            : 0.0
        let speed = target.speedKnots.isFinite ? max(0.0, target.speedKnots * 0.514444) : 0.0
        let location = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: target.latitude, longitude: target.longitude),
            altitude: altitude,
            horizontalAccuracy: 5.0,
            verticalAccuracy: 5.0,
            course: course,
            speed: speed,
            timestamp: Date()
        )
        _ = manager.perform(selector, with: location)
        Self.callVoid(manager, "flush")

        packetCount += 1
        emitSnapshot()
        if packetCount == 1 || packetCount % 30 == 0 {
            emitEvent("system_simulation_append", details: [
                "reason": reason,
                "count": packetCount,
                "lat": String(format: "%.6f", target.latitude),
                "lon": String(format: "%.6f", target.longitude),
            ])
        }
    }

    private func waitForConnection(_ manager: NSObject) -> Bool {
        let selector = NSSelectorFromString("connection")
        guard manager.responds(to: selector) else { return false }
        for _ in 0..<10 {
            if let value = manager.perform(selector), value.takeUnretainedValue() is NSObject {
                return true
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }

    private func emitSnapshot() {
        stateLock.lock()
        let running = active
        let count = packetCount
        let error = lastError
        let sessionMode = mode
        stateLock.unlock()

        var snapshot = SessionSnapshot()
        snapshot.isRunning = running
        snapshot.mode = sessionMode
        snapshot.linkReady = running
        snapshot.identified = running
        snapshot.authenticated = running
        snapshot.packetsAcknowledged = count
        snapshot.lastError = error
        onSnapshot(snapshot)
    }

    private func emitEvent(_ name: String, details: [String: Any] = [:], isError: Bool = false) {
        var payload = details
        payload["event"] = name
        let detailText: String
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            detailText = text
        } else {
            detailText = "{\"event\":\"\(name)\"}"
        }
        onEvent(ProtocolEvent(name: name, detail: detailText, isError: isError))
    }

    private static func makeManager() -> NSObject? {
        guard let cls = NSClassFromString("CLSimulationManager") as? NSObject.Type else {
            return nil
        }
        return cls.init()
    }

    private static func callVoid(_ manager: NSObject, _ selectorName: String) {
        let selector = NSSelectorFromString(selectorName)
        if manager.responds(to: selector) {
            _ = manager.perform(selector)
        }
    }
}
