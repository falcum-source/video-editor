import Foundation
import UIKit
import UserNotifications
#if canImport(BackgroundTasks)
import BackgroundTasks
#endif

/// Keeps the export queue going when the app leaves the screen, as long as iOS allows:
/// - always a UIKit background task (about half a minute after leaving, the gap between two exports included);
/// - on iOS 26 and later, a continued-processing task (`BGContinuedProcessingTask`) started from the user's tap: the
///   system shows its progress and keeps the app running until the queue is done or the user stops it there. With
///   GPU access granted (`allowsGPU`), the exports keep drawing in the background; without it they wait, paused,
///   and go on when the app is back (rather than being suspended and starting again).
/// Needs `BGTaskSchedulerPermittedIdentifiers` with `<bundle id>.export.*` (App/project.yml). GPU access also needs
/// the `com.apple.developer.background-tasks.continued-processing.gpu` entitlement, which is left out until the owner
/// turns the capability on for the app id (signing would fail without it): until then `allowsGPU` stays false.
/// The continued-processing part is compiled only with Xcode 26 (Swift 6.2) and can be switched off with the
/// `DISABLE_CONTINUED_PROCESSING` compilation condition should Apple's names differ from these.
@MainActor
final class ExportBackgroundTime {
    /// The exports may draw in the background now (a continued-processing task with GPU access is running).
    private(set) var allowsGPU = false {
        didSet { if allowsGPU != oldValue { onGPUChange?(allowsGPU) } }
    }
    /// A continued-processing task is running (the system shows the queue's progress).
    private(set) var isContinued = false
    /// The system ended the continued-processing task (time ran out, or the user stopped it): the running export
    /// stops and starts again later.
    var onExpired: (() -> Void)?
    var onGPUChange: ((Bool) -> Void)?

    private var shortTask: UIBackgroundTaskIdentifier = .invalid
    /// The continued-processing task (a `BGContinuedProcessingTask`), once the system started it.
    private var continued: AnyObject?
    /// Also identifies a submitted request whose launch handler hasn't run yet.
    /// Late launches and expirations belong to their own batch only.
    private var requestID: String?
    private var wantsGPU = false

    static var identifierPrefix: String { (Bundle.main.bundleIdentifier ?? "com.destinovacall.editor") + ".export" }

    /// The queue starts or goes on. `userInitiated`: from a tap in the app (iOS only allows a continued-processing
    /// task then, and only while the app is in front).
    func begin(title: String, subtitle: String, userInitiated: Bool) {
        if shortTask == .invalid {
            shortTask = UIApplication.shared.beginBackgroundTask(withName: "Export queue") { [weak self] in
                MainActor.assumeIsolated { self?.endShortTask() }
            }
        }
        guard userInitiated, requestID == nil, UIApplication.shared.applicationState == .active else { return }
        #if compiler(>=6.2) && canImport(BackgroundTasks) && !DISABLE_CONTINUED_PROCESSING
        if #available(iOS 26.0, *) { submitContinued(title: title, subtitle: subtitle) }
        #endif
    }

    /// The queue's progress, 0…1, and what runs now, for the system's progress display.
    func update(progress: Double, title: String, subtitle: String) {
        #if compiler(>=6.2) && canImport(BackgroundTasks) && !DISABLE_CONTINUED_PROCESSING
        if #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask {
            task.progress.totalUnitCount = 1000
            task.progress.completedUnitCount = Int64((min(1, max(0, progress)) * 1000).rounded())
            task.updateTitle(title, subtitle: subtitle)
        }
        #endif
    }

    /// The queue is done or paused.
    func end(success: Bool) {
        endContinued(success: success)
        endShortTask()
    }

    private func endShortTask() {
        guard shortTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(shortTask)
        shortTask = .invalid
    }

    private func endContinued(success: Bool) {
        requestID = nil
        #if compiler(>=6.2) && canImport(BackgroundTasks) && !DISABLE_CONTINUED_PROCESSING
        if #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask {
            task.setTaskCompleted(success: success)
        }
        #endif
        continued = nil
        isContinued = false
        allowsGPU = false
    }

    #if compiler(>=6.2) && canImport(BackgroundTasks) && !DISABLE_CONTINUED_PROCESSING
    @available(iOS 26.0, *)
    private func submitContinued(title: String, subtitle: String) {
        // A fresh identifier each time (the Info.plist allows `<prefix>.*`): one can't be registered twice.
        let identifier = ExportBackgroundTime.identifierPrefix + "." + UUID().uuidString
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
            MainActor.assumeIsolated {
                guard let self, let continued = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.attach(continued)
            }
        }
        guard registered else { return }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: subtitle)
        // Run now or not at all: a queued request could start long after the user tapped.
        request.strategy = .fail
        wantsGPU = BGTaskScheduler.supportedResources.contains(.gpu)
        if wantsGPU { request.requiredResources = .gpu }
        requestID = identifier
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            requestID = nil
            wantsGPU = false
        }
    }

    @available(iOS 26.0, *)
    private func attach(_ task: BGContinuedProcessingTask) {
        // The queue may have finished before the system started the task.
        let identifier = task.identifier
        guard requestID == identifier, continued == nil else {
            task.setTaskCompleted(success: true)
            return
        }
        continued = task
        isContinued = true
        task.progress.totalUnitCount = 1000
        task.expirationHandler = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.requestID == identifier else { return }
                self.endContinued(success: false)
                self.onExpired?()
            }
        }
        allowsGPU = wantsGPU
    }
    #endif
}

/// "Your export is ready" when the app isn't in front, if the user allows notifications.
enum ExportNotifications {
    /// Asks once, when the first export is queued (the user just asked for work that may finish while they're away).
    static func askIfNeeded() async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
    }

    /// Posts at once, only when allowed and the app isn't in front (the queue's own screen shows it otherwise).
    @MainActor
    static func post(title: String, body: String, id: String = UUID().uuidString) {
        guard UIApplication.shared.applicationState != .active else { return }
        let center = UNUserNotificationCenter.current()
        Task {
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
                    || settings.authorizationStatus == .ephemeral else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.threadIdentifier = "export-queue"
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }
}
