/// Sampling for source monitoring is deliberately coarse. Reset verification
/// temporarily requests a fresh, more accurate sample, even in Low Power Mode.
struct LocationMonitoringPolicy {
    enum Mode: Equatable { case idle, applied, resetVerification }
    enum Accuracy: Equatable { case hundredMeters, kilometer, threeKilometers }
    struct Sampling: Equatable {
        let accuracy: Accuracy
        /// nil requests every available sample during the bounded reset check.
        let minimumMovement: Double?
    }

    var mode: Mode = .idle {
        didSet { if mode != oldValue { hasSeenSimulatedSample = false } }
    }
    var isBackground = false
    var isLowPowerMode = false

    var sampling: Sampling? {
        switch mode {
        case .idle:
            return nil
        case .resetVerification:
            return Sampling(accuracy: .hundredMeters, minimumMovement: nil)
        case .applied:
            if isBackground || isLowPowerMode {
                return Sampling(accuracy: .threeKilometers, minimumMovement: 1_000)
            }
            return Sampling(accuracy: .kilometer, minimumMovement: 100)
        }
    }

    /// True once a software-simulated sample arrived in the current applied session.
    private(set) var hasSeenSimulatedSample = false

    /// Starts a fresh applied session, even if one was already active.
    mutating func beginAppliedSession() {
        mode = .applied
        hasSeenSimulatedSample = false
    }

    /// Feeds one fresh sample's `isSimulatedBySoftware` (nil when unknown).
    /// Returns true when a non-simulated sample follows a simulated one in an
    /// applied session, meaning iOS stopped simulating. A real fix delivered
    /// before the first simulated sample is ignored; unknown never ends it.
    mutating func sampleShowsSimulationEnded(isSimulatedBySoftware: Bool?) -> Bool {
        guard mode == .applied, let isSimulatedBySoftware else { return false }
        if isSimulatedBySoftware {
            hasSeenSimulatedSample = true
            return false
        }
        return hasSeenSimulatedSample
    }
}
