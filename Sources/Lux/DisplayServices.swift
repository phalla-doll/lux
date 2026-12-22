import CoreGraphics
import Foundation
import LuxCore

// Seams between `DisplayManager` and the hardware, so tests can supply fakes.

/// Hardware brightness control of one external monitor.
protocol BrightnessTransport: AnyObject, Sendable {
    /// Blocks while it reads the monitor. Do not call it on the main thread.
    func readBrightness() -> DDCPacket.VCPReading?
    /// Queues a write. A newer value replaces one that is still queued. `completion` runs on a
    /// background queue after each write that is sent.
    func setBrightnessCoalesced(_ value: Int, completion: @escaping @Sendable (_ success: Bool) -> Void)
}

/// Software dimming of external monitors.
@MainActor
protocol SoftwareDimming: AnyObject {
    func setBrightness(normalized: Double, for displayID: CGDirectDisplayID, force: Bool)
    func reapplyIfActive(for displayID: CGDirectDisplayID)
    func restore(displayID: CGDirectDisplayID)
    func restoreAll()
    func pruneDisconnected(onlineIDs: Set<CGDirectDisplayID>)
}

struct DiscoveredDisplay: Sendable {
    let id: CGDirectDisplayID
    let isBuiltin: Bool
    let productName: String?
    let persistenceKey: String
    let transport: (any BrightnessTransport)?
    let probe: HiDPIProbeResult?
}

struct DisplayDiscoverySnapshot: Sendable {
    let displays: [DiscoveredDisplay]
    let helper: HelperQuery
}

protocol DisplayDiscovering: Sendable {
    func onlineDisplayIDs() -> [CGDirectDisplayID]?
    /// Blocks on IPC and IORegistry. Do not call it on the main thread.
    /// `knownSessions` maps physical to virtual display IDs, for use if the helper does not answer.
    func discover(
        onlineIDs: [CGDirectDisplayID],
        reusing transports: [CGDirectDisplayID: any BrightnessTransport],
        knownSessions: [CGDirectDisplayID: CGDirectDisplayID]
    ) -> DisplayDiscoverySnapshot
}

struct SystemDisplayDiscovery: DisplayDiscovering {
    let helper: any VirtualHiDPIHelperServing

    func onlineDisplayIDs() -> [CGDirectDisplayID]? {
        DisplaySystem.onlineDisplayIDs()
    }

    func discover(
        onlineIDs: [CGDirectDisplayID],
        reusing transports: [CGDirectDisplayID: any BrightnessTransport],
        knownSessions: [CGDirectDisplayID: CGDirectDisplayID]
    ) -> DisplayDiscoverySnapshot {
        let interval = LuxSignpost.signposter.beginInterval("DisplayDiscoveryAndProbe")
        defer { LuxSignpost.signposter.endInterval("DisplayDiscoveryAndProbe", interval) }

        let query = helper.queryStatusBlocking()
        let virtualIDs: Set<CGDirectDisplayID>
        let mirroredIDs: Set<CGDirectDisplayID>
        switch query {
        case .running(let status):
            virtualIDs = status.ownedVirtualDisplayIDs
            mirroredIDs = status.activePhysicalDisplayIDs
        case .unresponsive:
            virtualIDs = Set(knownSessions.values)
            mirroredIDs = Set(knownSessions.keys)
        case .notRunning:
            virtualIDs = []
            mirroredIDs = []
        }

        let physicalIDs = onlineIDs.filter {
            !virtualIDs.contains($0) && !VirtualDisplayBridge.isLuxVirtualDisplay($0)
        }
        var infos: [CGDirectDisplayID: PrivateDisplayBridge.DisplayInfo] = [:]
        for id in physicalIDs {
            infos[id] = PrivateDisplayBridge.displayInfo(for: id)
        }
        let services = DDCService.discoverExternalServices(
            for: physicalIDs,
            reusing: transports.compactMapValues { $0 as? DDCService },
            displayLocations: infos.compactMapValues(\.location)
        )
        let displays = physicalIDs.map { id in
            let isBuiltin = CGDisplayIsBuiltin(id) != 0
            return DiscoveredDisplay(
                id: id,
                isBuiltin: isBuiltin,
                productName: infos[id]?.productName,
                persistenceKey: DisplaySystem.persistenceKey(for: id),
                transport: services[id],
                probe: mirroredIDs.contains(id)
                    ? nil
                    : HiDPIController.probeInspection(displayID: id, isBuiltin: isBuiltin)
            )
        }
        return DisplayDiscoverySnapshot(displays: displays, helper: query)
    }
}
