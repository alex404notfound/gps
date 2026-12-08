import BackgroundTasks
import UserNotifications

enum RenewalScheduler {
    static let identifier = "app.gps.reconstruction.signing-refresh"
    @MainActor private static var scheduleGeneration = 0

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            // The registration callback runs on the main queue. Submit the
            // fallback synchronously before the task can expire or work starts.
            MainActor.assumeIsolated {
                schedule(replacingPending: true)
            }
            let lifetime = RenewalBackgroundLifetime(task)
            lifetime.setExpirationHandler()
            let work = Task { @MainActor in
                guard !Task.isCancelled else {
                    lifetime.complete(success: false)
                    return
                }
                let success = await RenewalModel.shared.runAutomatically(throttle: false)
                lifetime.complete(success: success && !Task.isCancelled)
            }
            lifetime.attach(work)
        }
    }

    @MainActor static func schedule(replacingPending: Bool = false) {
        guard UserDefaults.standard.bool(forKey: "signingRefresh.enabled") else { return }
        scheduleGeneration += 1
        let generation = scheduleGeneration
        let proposedDate = RenewalSchedule.nextBackgroundRefresh(
            now: .now, expiration: RenewalModel.shared.expiration)
        if replacingPending {
            submit(at: proposedDate)
            return
        }
        // A daily Shortcut is the user-controlled trigger; iOS chooses BGTask delivery.
        BGTaskScheduler.shared.getPendingTaskRequests { pending in
            let current = pending.first(where: { $0.identifier == identifier })
            let shouldSubmit = current.map {
                $0.earliestBeginDate.map { proposedDate < $0 } ?? false
            } ?? true
            Task { @MainActor in
                guard generation == scheduleGeneration, shouldSubmit,
                      UserDefaults.standard.bool(forKey: "signingRefresh.enabled") else { return }
                submit(at: proposedDate)
            }
        }
    }

    @MainActor private static func submit(at date: Date) {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = date
        try? BGTaskScheduler.shared.submit(request)
    }

    @MainActor static func cancel() {
        scheduleGeneration += 1
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier])
    }

    static func requestNotifications() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }

    static func notifyFailure() async {
        let content = UNMutableNotificationContent()
        content.title = "GPS needs a signing refresh"
        content.body = "Open GPS → App Access before its profile expires. Check your Apple sign-in and LocalDevVPN."
        content.sound = .default
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }
}

/// BGTask is an Objective-C callback handle. Protect cancellation and its single
/// completion while renewal work itself stays isolated to the main actor.
private final class RenewalBackgroundLifetime: @unchecked Sendable {
    private let task: BGTask
    private let lock = NSLock()
    private var work: Task<Void, Never>?
    private var expired = false
    private var finished = false

    init(_ task: BGTask) { self.task = task }

    func setExpirationHandler() {
        task.expirationHandler = { [weak self] in self?.expire() }
    }

    func attach(_ work: Task<Void, Never>) {
        lock.lock()
        if !finished { self.work = work }
        let shouldCancel = expired
        lock.unlock()
        if shouldCancel { work.cancel() }
    }

    private func expire() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        expired = true
        finished = true
        let work = work
        self.work = nil
        lock.unlock()
        work?.cancel()
        task.setTaskCompleted(success: false)
    }

    func complete(success: Bool) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        work = nil
        lock.unlock()
        task.setTaskCompleted(success: success)
    }
}
