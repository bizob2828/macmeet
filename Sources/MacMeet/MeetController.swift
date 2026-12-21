import AppKit
import Combine
import WebKit

/// Owns the single Meet web view and exposes app-level actions for menus and the toolbar.
@MainActor
final class MeetController: NSObject, ObservableObject {
  static let shared = MeetController()

  static let homeURL = URL(string: "https://meet.google.com/")!

  // Google refuses sign-in from user agents it identifies as embedded web views,
  // so present as desktop Safari.
  private static let userAgent =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

  private static let meetingCodePattern = /^[a-z]{3}-[a-z]{4}-[a-z]{3}$/

  let webView: WKWebView

  @Published private(set) var title = "Google Meet"
  @Published private(set) var meetingCode: String?

  var isInCall: Bool { meetingCode != nil }

  var meetingLink: URL? {
    meetingCode.flatMap { URL(string: "https://meet.google.com/\($0)") }
  }

  private var observers: Set<AnyCancellable> = []
  private var lastShortcutTime: TimeInterval = 0
  private var callActivity: NSObjectProtocol?

  override init() {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .default()
    config.mediaTypesRequiringUserActionForPlayback = []
    config.preferences.isElementFullscreenEnabled = true
    config.userContentController.addUserScript(NotificationBridge.userScript)
    config.userContentController.addUserScript(ScreenShareController.userScript)
    config.userContentController.addUserScript(JoinMonitor.userScript)

    webView = WKWebView(frame: .zero, configuration: config)
    webView.customUserAgent = Self.userAgent
    webView.isInspectable = true

    super.init()

    webView.navigationDelegate = self
    webView.uiDelegate = self
    config.userContentController.add(NotificationBridge.shared, name: NotificationBridge.handlerName)
    config.userContentController.add(ScreenShareController.shared, name: ScreenShareController.handlerName)
    config.userContentController.add(JoinMonitor.shared, name: JoinMonitor.handlerName)
    ScreenShareController.shared.webView = webView

    webView.publisher(for: \.title)
      .map { title in
        guard let title, !title.isEmpty else { return "Google Meet" }
        return title
      }
      .assign(to: &$title)

    webView.publisher(for: \.url)
      .map { url in Self.meetingCode(in: url) }
      .assign(to: &$meetingCode)

    $meetingCode
      .map { $0 != nil }
      .removeDuplicates()
      .sink { [weak self] inCall in self?.keepCallRunning(inCall) }
      .store(in: &observers)

    // Meet is a single-page app, so most of its URL changes don't commit a new navigation.
    webView.publisher(for: \.url)
      .removeDuplicates()
      .sink { url in DebugLog.write("URL is \(url?.absoluteString ?? "nil")") }
      .store(in: &observers)

    webView.load(URLRequest(url: Self.homeURL))
  }

  // MARK: - Background calls

  /// Keeps a call's video flowing while the window is out of sight, such as on another Space or
  /// behind other windows. WebKit normally marks an occluded page hidden, which stops
  /// requestAnimationFrame and throttles timers; Meet's outgoing video depends on both, so the
  /// video freezes while the audio keeps going. Occlusion detection comes back on after the call so
  /// an idle Meet page doesn't keep drawing in the background. The process activity keeps App Nap
  /// from throttling MacMeet itself, which feeds screen shares to the page.
  private func keepCallRunning(_ inCall: Bool) {
    DebugLog.write(inCall ? "Call started" : "Call ended")
    Self.setWindowOcclusionDetection(!inCall, for: webView)
    if inCall, callActivity == nil {
      callActivity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiated,
        reason: "In a Google Meet call"
      )
    } else if !inCall, let activity = callActivity {
      ProcessInfo.processInfo.endActivity(activity)
      callActivity = nil
    }
  }

  /// Private WKWebView API; skipped if a future WebKit drops it.
  private static func setWindowOcclusionDetection(_ enabled: Bool, for webView: WKWebView) {
    typealias Setter = @convention(c) (AnyObject, Selector, Bool) -> Void
    let selector = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
    guard webView.responds(to: selector) else { return }
    unsafeBitCast(webView.method(for: selector), to: Setter.self)(webView, selector, enabled)
  }

  // MARK: - Navigation

  func goHome() { webView.load(URLRequest(url: Self.homeURL)) }
  func newMeeting() { webView.load(URLRequest(url: URL(string: "https://meet.google.com/new")!)) }
  func reload() { webView.reload() }

  /// Navigating away from the meeting page disconnects the call and releases the camera and mic.
  func leaveMeeting() {
    if isInCall { goHome() }
  }

  /// Handles a URL handed to the app by another application: a Meet link
  /// (`https://meet.google.com/abc-defg-hij`), `macmeet://abc-defg-hij`, or `macmeet://new`.
  func open(_ url: URL) {
    DebugLog.write("Opening \(url.absoluteString)")
    if url.scheme == "macmeet" {
      if url.host() == "new" {
        newMeeting()
      } else {
        join(url.host() ?? "")
      }
      return
    }

    if Self.isMeetURL(url) {
      webView.load(URLRequest(url: url))
      return
    }

    // A link router may misroute a non-Meet link here. Hand it to the default browser unless
    // that's us, which would bounce it straight back.
    if let handler = NSWorkspace.shared.urlForApplication(toOpen: url),
       handler.standardizedFileURL != Bundle.main.bundleURL.standardizedFileURL {
      NSWorkspace.shared.open(url)
    } else {
      NSSound.beep()
    }
  }

  /// Joins a meeting from a bare code ("abc-defg-hij", "abcdefghij") or a full Meet link.
  func join(_ input: String) {
    guard let url = Self.meetingURL(from: input) else {
      NSSound.beep()
      return
    }
    webView.load(URLRequest(url: url))
  }

  func copyMeetingLink() {
    guard let meetingLink else {
      NSSound.beep()
      return
    }
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(meetingLink.absoluteString, forType: .string)
  }

  // MARK: - In-call controls

  func toggleMicrophone() { sendMeetShortcut("d", keyCode: 2) }
  func toggleCamera() { sendMeetShortcut("e", keyCode: 14) }

  /// Mutes the microphone and/or turns off the camera on Meet's pre-join screen, if the matching
  /// setting is on. Unlike the shortcuts above, this clicks only a button that's currently on, so
  /// it always lands on muted/off even if Meet already remembered that state from a prior call.
  func applyJoinPreferences(skipIfInCall: Bool = false) {
    let app = AppController.shared
    guard app.muteMicrophoneOnJoin || app.turnOffCameraOnJoin else { return }
    webView.evaluateJavaScript(Self.joinPreferencesScript(
      muteMicrophone: app.muteMicrophoneOnJoin,
      turnOffCamera: app.turnOffCameraOnJoin,
      skipIfInCall: skipIfInCall
    )) { result, error in
      if let error { DebugLog.write("Join preferences script failed: \(error.localizedDescription)") }
      if let result { DebugLog.write("Join preferences: \(result)") }
    }
  }

  private static func joinPreferencesScript(muteMicrophone: Bool, turnOffCamera: Bool, skipIfInCall: Bool) -> String {
    let clicks = [
      muteMicrophone ? "mic: click('mic', /microphone/i, /^turn off/i)," : "",
      turnOffCamera ? "camera: click('camera', /camera/i, /^turn off/i)," : "",
    ].joined()
    return """
    (() => {
      const candidates = () => [...document.querySelectorAll('[aria-label]')]
        .filter((element) => /microphone|camera/i.test(element.getAttribute('aria-label')))
        .map((element) => ({
          tag: element.tagName,
          ariaLabel: element.getAttribute('aria-label'),
          visible: element.getClientRects().length > 0,
        }));

      // Dispatches a full pointer/mouse sequence instead of .click(), since Meet's buttons may
      // only react to the events a real click produces, not element.click()'s synthetic one.
      const press = (element) => {
        for (const type of ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click']) {
          element.dispatchEvent(new MouseEvent(type, { bubbles: true, cancelable: true, view: window }));
        }
      };

      const click = (kind, labelPattern, actionPattern) => {
        if (window.__macmeetUserChose?.[kind]) return { found: false, userChose: true, ariaLabel: null };
        const element = [...document.querySelectorAll('[aria-label]')].find((element) =>
          labelPattern.test(element.getAttribute('aria-label')) &&
          actionPattern.test(element.getAttribute('aria-label')) &&
          element.getClientRects().length > 0
        );
        if (element) press(element);
        return { found: !!element, ariaLabel: element?.getAttribute('aria-label') ?? null };
      };

      // Turning the camera on mid-call starts a new media stream too. Without this guard, that
      // would re-run the preferences and mute the mic the user had just left on.
      if (\(skipIfInCall) && [...document.querySelectorAll('[aria-label]')].some((element) =>
        /^leave call/i.test(element.getAttribute('aria-label')) && element.getClientRects().length > 0
      )) {
        return JSON.stringify({ skipped: 'already in call' });
      }

      return JSON.stringify({ \(clicks) candidates: candidates() });
    })();
    """
  }

  /// Replays Meet's own ⌘-shortcut into the web view as a native key event. When the web view
  /// doesn't consume a ⌘-key event, WebKit hands it back to the main menu, which would call us
  /// again; the debounce breaks that loop.
  private func sendMeetShortcut(_ characters: String, keyCode: UInt16) {
    let now = ProcessInfo.processInfo.systemUptime
    guard isInCall, now - lastShortcutTime > 0.5, let window = webView.window else { return }
    lastShortcutTime = now

    window.makeFirstResponder(webView)
    for type in [NSEvent.EventType.keyDown, .keyUp] {
      guard let event = NSEvent.keyEvent(
        with: type,
        location: .zero,
        modifierFlags: .command,
        timestamp: now,
        windowNumber: window.windowNumber,
        context: nil,
        characters: characters,
        charactersIgnoringModifiers: characters,
        isARepeat: false,
        keyCode: keyCode
      ) else { continue }
      type == .keyDown ? webView.keyDown(with: event) : webView.keyUp(with: event)
    }
  }

  // MARK: - URL helpers

  static func isMeetURL(_ url: URL?) -> Bool {
    url?.host() == "meet.google.com"
  }

  static func isGoogleURL(_ url: URL?) -> Bool {
    guard let host = url?.host() else { return false }
    return [
      "google.com",
      "gstatic.com",
      "googleusercontent.com",
    ].contains { host == $0 || host.hasSuffix(".\($0)") }
  }

  private static func meetingCode(in url: URL?) -> String? {
    guard isMeetURL(url), let path = url?.path() else { return nil }
    let code = String(path.dropFirst())
    return code.wholeMatch(of: meetingCodePattern) != nil ? code : nil
  }

  static func meetingURL(from input: String) -> URL? {
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if let url = URL(string: trimmed), isMeetURL(url) { return url }
    if let url = URL(string: "https://\(trimmed)"), isMeetURL(url) { return url }

    var code = trimmed.lowercased().filter { $0.isLetter }
    guard code.count == 10 else { return nil }
    code.insert("-", at: code.index(code.startIndex, offsetBy: 3))
    code.insert("-", at: code.index(code.startIndex, offsetBy: 8))
    return URL(string: "https://meet.google.com/\(code)")
  }
}

// MARK: - WKNavigationDelegate

extension MeetController: WKNavigationDelegate {
  func webView(
    _ webView: WKWebView,
    decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
  ) {
    // Only user-clicked links leave the app. Redirects (e.g. a company SSO provider during
    // sign-in) must stay in the web view or the login flow breaks.
    let url = navigationAction.request.url
    if navigationAction.targetFrame?.isMainFrame ?? true {
      DebugLog.write("Navigating (\(navigationAction.navigationType.name)) to \(url?.absoluteString ?? "nil")")
    }
    if navigationAction.navigationType == .linkActivated,
       navigationAction.targetFrame?.isMainFrame ?? true,
       !Self.isGoogleURL(url),
       let url {
      NSWorkspace.shared.open(url)
      decisionHandler(.cancel)
      return
    }
    if navigationAction.targetFrame?.isMainFrame ?? true {
      JoinMonitor.shared.navigationStarted(to: url)
    }
    decisionHandler(.allow)
  }

  func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
    DebugLog.write("Redirected to \(webView.url?.absoluteString ?? "nil")")
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    DebugLog.write("Navigation failed before committing: \(error.localizedDescription)")
    Self.reportFailure(error)
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    DebugLog.write("Navigation failed: \(error.localizedDescription)")
    Self.reportFailure(error)
  }

  /// A load cancelled because another one replaced it isn't a failure of the new one.
  private static func reportFailure(_ error: Error) {
    let error = error as NSError
    guard !(error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled) else { return }
    JoinMonitor.shared.navigationFailed(error)
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    DebugLog.write("Web content process terminated")
    JoinMonitor.shared.navigationFailed(
      NSError(domain: "MacMeet", code: 0, userInfo: [NSLocalizedDescriptionKey: "the page crashed"])
    )
  }

  func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
    DebugLog.write("Committed \(webView.url?.absoluteString ?? "nil")")
    ScreenShareController.shared.pageDidNavigate()
  }
}

// MARK: - WKUIDelegate

extension MeetController: WKUIDelegate {
  func webView(
    _ webView: WKWebView,
    requestMediaCapturePermissionFor origin: WKSecurityOrigin,
    initiatedByFrame frame: WKFrameInfo,
    type: WKMediaCaptureType,
    decisionHandler: @escaping @MainActor (WKPermissionDecision) -> Void
  ) {
    // macOS still gates the camera and mic behind its own system permission prompt.
    decisionHandler(origin.host == "meet.google.com" ? .grant : .prompt)
  }

  /// Handles `window.open` and `target="_blank"`: Meet links stay here, blank pages the opener
  /// fills in itself (such as a popped-out presentation) get their own window, and everything else
  /// goes to the default browser.
  func webView(
    _ webView: WKWebView,
    createWebViewWith configuration: WKWebViewConfiguration,
    for navigationAction: WKNavigationAction,
    windowFeatures: WKWindowFeatures
  ) -> WKWebView? {
    let url = navigationAction.request.url
    DebugLog.write("Page opened a window for \(url?.absoluteString ?? "nil")")
    if url == nil || url?.absoluteString == "" || url?.scheme == "about" {
      return PopupWindow.show(configuration: configuration, features: windowFeatures)
    }
    if let url {
      if Self.isMeetURL(url) {
        webView.load(navigationAction.request)
      } else {
        NSWorkspace.shared.open(url)
      }
    }
    return nil
  }

  func webView(
    _ webView: WKWebView,
    runJavaScriptAlertPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor @Sendable () -> Void
  ) {
    let alert = NSAlert()
    alert.messageText = message
    alert.runModal()
    completionHandler()
  }

  func webView(
    _ webView: WKWebView,
    runJavaScriptConfirmPanelWithMessage message: String,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor (Bool) -> Void
  ) {
    let alert = NSAlert()
    alert.messageText = message
    alert.addButton(withTitle: "OK")
    alert.addButton(withTitle: "Cancel")
    completionHandler(alert.runModal() == .alertFirstButtonReturn)
  }

  func webView(
    _ webView: WKWebView,
    runOpenPanelWith parameters: WKOpenPanelParameters,
    initiatedByFrame frame: WKFrameInfo,
    completionHandler: @escaping @MainActor ([URL]?) -> Void
  ) {
    let panel = NSOpenPanel()
    panel.allowsMultipleSelection = parameters.allowsMultipleSelection
    panel.canChooseDirectories = parameters.allowsDirectories
    completionHandler(panel.runModal() == .OK ? panel.urls : nil)
  }
}

private extension WKNavigationType {
  var name: String {
    switch self {
    case .linkActivated: "link"
    case .formSubmitted: "form"
    case .backForward: "back/forward"
    case .reload: "reload"
    case .formResubmitted: "form resubmit"
    case .other: "other"
    @unknown default: "unknown"
    }
  }
}
