import AppKit
import ApplicationServices
import Foundation

/// Reports whether System Settings is the active app and shows its Displays page, the
/// only page that shows and edits the display arrangement.
@MainActor
final class SystemSettingsDisplaysPane {
  static let bundleIdentifier = "com.apple.systempreferences"
  static let displaysPane = "com.apple.settings.displayAndBrightness"

  typealias PaneReader = @MainActor (pid_t, @escaping @MainActor (String?) -> Void) -> Void
  typealias PaneObserver = @MainActor (pid_t, @escaping @MainActor () -> Void) -> AnyObject?

  private let readPane: PaneReader
  private let observePane: PaneObserver
  private let changed: @MainActor (Bool) -> Void
  private var processID: pid_t?
  private var observation: AnyObject?
  private var generation = 0

  init(
    readPane: @escaping PaneReader = SystemSettingsDisplaysPane.readSelectedPane,
    observePane: @escaping PaneObserver = SystemSettingsDisplaysPane.observe,
    changed: @escaping @MainActor (Bool) -> Void
  ) {
    self.readPane = readPane
    self.observePane = observePane
    self.changed = changed
  }

  func activated(bundleIdentifier: String?, processID: pid_t?) {
    generation += 1
    guard bundleIdentifier == Self.bundleIdentifier, let processID else {
      self.processID = nil
      observation = nil
      changed(false)
      return
    }
    if self.processID != processID {
      self.processID = processID
      observation = observePane(processID) { [weak self] in self?.paneMayHaveChanged() }
    }
    paneMayHaveChanged()
  }

  func paneMayHaveChanged() {
    guard let processID else { return }
    generation += 1
    let generation = generation
    readPane(processID) { [weak self] pane in
      guard let self, self.generation == generation, self.processID == processID else { return }
      self.changed(pane == Self.displaysPane)
    }
  }

  private nonisolated static let readQueue = DispatchQueue(
    label: "defi.system-settings-pane", qos: .userInitiated
  )

  /// A cold read of the sidebar takes tens of milliseconds, so it stays off the main thread.
  nonisolated static func readSelectedPane(
    _ processID: pid_t, _ completion: @escaping @MainActor (String?) -> Void
  ) {
    readQueue.async {
      let pane = selectedPane(processID)
      DispatchQueue.main.async { MainActor.assumeIsolated { completion(pane) } }
    }
  }

  /// The sidebar row's button carries a locale-independent identifier; window titles are empty.
  nonisolated static func selectedPane(_ processID: pid_t) -> String? {
    let application = AXUIElementCreateApplication(processID)
    AXUIElementSetMessagingTimeout(application, 0.5)
    for window in elements(application, kAXWindowsAttribute) {
      guard
        let sidebar = first(in: window, depth: 5, where: {
          identifier($0) == "com.apple.settings.sidebar.collectionView"
        })
      else { continue }
      for row in elements(sidebar, kAXSelectedRowsAttribute) {
        if let button = first(in: row, depth: 3, where: {
          identifier($0)?.hasPrefix("com.") == true
        }) {
          return identifier(button)
        }
      }
    }
    return nil
  }

  private nonisolated static func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
      return []
    }
    return value as? [AXUIElement] ?? []
  }

  private nonisolated static func identifier(_ element: AXUIElement) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &value)
      == .success
    else { return nil }
    return value as? String
  }

  private nonisolated static func first(
    in element: AXUIElement, depth: Int, where matches: (AXUIElement) -> Bool
  ) -> AXUIElement? {
    if matches(element) { return element }
    guard depth > 0 else { return nil }
    for child in elements(element, kAXChildrenAttribute) {
      if let found = first(in: child, depth: depth - 1, where: matches) { return found }
    }
    return nil
  }

  private static func observe(
    _ processID: pid_t, _ handler: @escaping @MainActor () -> Void
  ) -> AnyObject? {
    PaneObservation(processID: processID, handler: handler)
  }
}

private final class PaneObservation: @unchecked Sendable {
  private var observer: AXObserver?
  private let handler: @MainActor () -> Void

  @MainActor
  init?(processID: pid_t, handler: @escaping @MainActor () -> Void) {
    self.handler = handler
    var observer: AXObserver?
    guard
      AXObserverCreate(
        processID,
        { _, _, _, context in
          guard let context else { return }
          let observation = Unmanaged<PaneObservation>.fromOpaque(context).takeUnretainedValue()
          MainActor.assumeIsolated { observation.handler() }
        },
        &observer
      ) == .success, let observer
    else { return nil }
    self.observer = observer
    let application = AXUIElementCreateApplication(processID)
    let context = Unmanaged.passUnretained(self).toOpaque()
    for notification in [
      kAXSelectedRowsChangedNotification, kAXTitleChangedNotification,
      kAXFocusedWindowChangedNotification, kAXWindowCreatedNotification,
    ] {
      AXObserverAddNotification(observer, application, notification as CFString, context)
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
  }

  // Not `isolated`: macOS 15's runtime aborts when an isolated deinit runs with a task-local bound.
  deinit {
    if let observer {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }
  }
}
