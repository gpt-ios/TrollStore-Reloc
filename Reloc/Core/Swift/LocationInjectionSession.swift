import Foundation

/// Common surface used by `RelocViewModel` for both injection backends.
protocol LocationInjectionSession: AnyObject {
    var id: UUID { get }
    var locationBox: LiveLocationBox { get }

    func start(configuration: SessionConfiguration, mfiSigner: RLMFiSigner?)
    func stop()

    func currentComparisonLocation() -> TargetLocation
    func isTrajectoryWaitingForLock() -> Bool
    func markCoreLocationConfirmed(_ confirmed: Bool)

    func setTrajectoryPaused(_ paused: Bool)
    func setTrajectorySpeed(_ mps: Double)
    func setTrajectoryPreset(_ preset: RouteTransportPreset)
    func setTrajectoryLoopMode(_ mode: RouteLoopMode)
    func setTrajectoryRealisticMotion(_ enabled: Bool)
    func setTrajectoryBriefStops(_ enabled: Bool)

    func setJoystickVector(magnitude: Double, headingDegrees: Double?)
    func setJoystickSpeed(_ mps: Double)
    func setJoystickCruiseLocked(_ locked: Bool)
    func updateJoystickAltitude(_ altitude: Double)

    func setMicroJitterEnabled(_ enabled: Bool)
    func setFallbackRealLocation(_ location: TargetLocation?)

    func triggerFastBurst(seconds: TimeInterval)
    func notifyLocationUpdated(resetKalman: Bool, burstSeconds: TimeInterval)
    func requestLinkReconnect(reason: String)
    func wakeForImmediateReconnect()
}
