import BackgroundTasks
import UIKit

// The system can launch the app without a visible scene. Background refresh and
// the UI must use the same desk, busy flag, outbox and receipt checks.
@MainActor
final class DeskAppDelegate: NSObject, UIApplicationDelegate {
  let desk = ProductionDesk()

  func application(_ application: UIApplication,
                   didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
    #if !REVIEW_SMOKE
    BGTaskScheduler.shared.register(forTaskWithIdentifier: DeskRefresh.identifier, using: .main) { [weak self] task in
      MainActor.assumeIsolated {
        guard let desk = self?.desk else { task.setTaskCompleted(success: false); return }
        DeskRefresh.schedule(desk)
        let work = Task { await desk.refreshInBackground() }
        task.expirationHandler = { work.cancel() }
        Task {
          let success = await work.value
          task.setTaskCompleted(success: success && !work.isCancelled)
        }
      }
    }
    DriveTransfers.shared.reconnect()
    #endif
    return true
  }

  func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                   completionHandler: @escaping () -> Void) {
    guard identifier == DriveTransfers.identifier else { completionHandler(); return }
    DriveTransfers.shared.finishEvents = completionHandler
    DriveTransfers.shared.reconnect()
  }
}

enum DeskRefresh {
  static let identifier = (Bundle.main.bundleIdentifier ?? "fesReview") + ".refresh"
  static func key(_ library: String) -> String {
    "desk.background." + DeskStore.hash(Data(library.utf8))
  }
  static func enabled(_ library: String) -> Bool {
    UserDefaults.standard.bool(forKey: key(library))
  }
  @MainActor static func schedule(_ desk: ProductionDesk) {
    #if !REVIEW_SMOKE
    let scheduler = BGTaskScheduler.shared
    guard desk.backgroundEnabled else {
      scheduler.cancel(taskRequestWithIdentifier: identifier)
      return
    }
    let next = BGAppRefreshTaskRequest(identifier: identifier)
    next.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
    do {
      try scheduler.submit(next)
      desk.refreshIssue = nil
    } catch {
      desk.refreshIssue = "Background refresh unavailable. Check Background App Refresh in Settings or use Sync."
    }
    #endif
  }
}

extension ProductionDesk {
  var connected: Bool {
    guard let id = doc?.id else { return false }
    return indexOnly || UserDefaults.standard.data(forKey: "folder." + id) != nil
      || DeskCredential.read(id) != nil
  }
  var backgroundEnabled: Bool {
    guard let id = doc?.id, DeskRefresh.enabled(id) else { return false }
    return connected
  }
  func defaultBackgroundIfConnected() {
    guard let id = doc?.id, connected, UserDefaults.standard.object(forKey: DeskRefresh.key(id)) == nil else { return }
    UserDefaults.standard.set(true, forKey: DeskRefresh.key(id))
  }
  func setBackground(_ enable: Bool) {
    guard let id = doc?.id, !enable || connected else { return }
    UserDefaults.standard.set(enable, forKey: DeskRefresh.key(id))
    refreshIssue = nil
    if !enable { DriveTransfers.shared.cancel(library: id, scheduledOnly: true) }
    DeskRefresh.schedule(self)
  }

  func refreshInBackground() async -> Bool {
    guard backgroundEnabled, !busy, !deviceDisabled, !Task.isCancelled,
      let id = doc?.id, id == UserDefaults.standard.string(forKey: "desk.library")
    else { return false }
    await DriveTransfers.$scheduled.withValue(true) { await sync(quiet: true) }
    return !Task.isCancelled && doc?.id == id && backgroundEnabled &&
      indexIssue == nil && sendIssue == nil && status != "Offline · retry sync"
  }
}
