import Foundation

/// Selects how Reloc injects the simulated location.
public enum InjectionBackend: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Original path: a local virtual MFi accessory + iAP2/MFi-v3/NMEA.
    /// Requires a valid MFi-v3 certificate/private key inside the app bundle.
    case mfiAccessory

    /// TrollStore path: CoreLocation's private `CLSimulationManager` plus the
    /// `com.apple.locationd.simulation` / `platform-application` entitlements.
    case systemSimulation

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .mfiAccessory:
            return L10n.tr("settings.backend.mfi")
        case .systemSimulation:
            return L10n.tr("settings.backend.simulation")
        }
    }

    public var detail: String {
        switch self {
        case .mfiAccessory:
            return L10n.tr("settings.backend.mfi.detail")
        case .systemSimulation:
            return L10n.tr("settings.backend.simulation.detail")
        }
    }
}
