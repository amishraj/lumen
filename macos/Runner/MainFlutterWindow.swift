import Cocoa
import FlutterMacOS

/// Window-level picture-in-picture for macOS.
///
/// The app renders video through libmpv into a Flutter texture, so there is no
/// AVPlayerLayer or AVSampleBufferDisplayLayer for AVPictureInPictureController
/// to adopt — system PiP is simply not reachable from here. What macOS *does*
/// allow, and what actually delivers the requirement (keep watching while using
/// other apps), is letting a window float above everything: `.floating` level
/// plus a collection behaviour that follows the user across Spaces and sits
/// over full-screen apps.
///
/// So PiP here shrinks the real window into a small, resizable, always-on-top
/// panel and restores it afterwards. The previous frame, level, style and
/// behaviour are captured on the way in so exit is exact.
class MainFlutterWindow: NSWindow {
  private var savedFrame: NSRect?
  private var savedLevel: NSWindow.Level = .normal
  private var savedBehavior: NSWindow.CollectionBehavior = []
  private var savedTitlebarTransparent = false
  private var savedTitleVisibility: NSWindow.TitleVisibility = .visible
  private var savedMovableByBackground = false
  private var isPip = false

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    let channel = FlutterMethodChannel(
      name: "org.lumen.lumen/window",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(false)
        return
      }
      switch call.method {
      case "supported":
        result(true)
      case "enterPip":
        let args = call.arguments as? [String: Any]
        let w = (args?["width"] as? NSNumber)?.doubleValue ?? 480
        let h = (args?["height"] as? NSNumber)?.doubleValue ?? 270
        result(self.enterPip(width: w, height: h))
      case "exitPip":
        result(self.exitPip())
      case "dragWindow":
        // Flutter's view consumes mouse events, so isMovableByWindowBackground
        // never fires on its own. Hand the current event back to AppKit and let
        // it run the drag loop.
        if let event = NSApp.currentEvent {
          self.performDrag(with: event)
        }
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    super.awakeFromNib()
  }

  private func enterPip(width: Double, height: Double) -> Bool {
    if isPip { return true }
    // A full-screen window cannot also be a floating panel; leave first and let
    // AppKit finish the animation before resizing.
    if styleMask.contains(.fullScreen) {
      toggleFullScreen(nil)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
        _ = self?.enterPip(width: width, height: height)
      }
      return true
    }

    savedFrame = frame
    savedLevel = level
    savedBehavior = collectionBehavior
    savedTitlebarTransparent = titlebarAppearsTransparent
    savedTitleVisibility = titleVisibility
    savedMovableByBackground = isMovableByWindowBackground
    isPip = true

    level = .floating
    // Follow the user everywhere: other Spaces, and over full-screen apps.
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    titlebarAppearsTransparent = true
    titleVisibility = .hidden
    isMovableByWindowBackground = true
    // Keep .resizable in the style mask — "the window should be resizable" —
    // and pin the aspect so dragging an edge can't distort the video.
    contentAspectRatio = NSSize(width: 16, height: 9)
    contentMinSize = NSSize(width: 240, height: 135)

    if let screen = screen ?? NSScreen.main {
      let visible = screen.visibleFrame
      let margin: CGFloat = 24
      let target = NSRect(
        x: visible.maxX - CGFloat(width) - margin,
        y: visible.minY + margin,
        width: CGFloat(width),
        height: CGFloat(height))
      setFrame(target, display: true, animate: true)
    }
    return true
  }

  private func exitPip() -> Bool {
    guard isPip else { return true }
    isPip = false

    level = savedLevel
    collectionBehavior = savedBehavior
    titlebarAppearsTransparent = savedTitlebarTransparent
    titleVisibility = savedTitleVisibility
    isMovableByWindowBackground = savedMovableByBackground
    // Releasing the aspect lock: NSSize.zero means "no constraint".
    contentResizeIncrements = NSSize(width: 1, height: 1)
    contentMinSize = NSSize(width: 0, height: 0)

    if let f = savedFrame {
      setFrame(f, display: true, animate: true)
    }
    savedFrame = nil
    // Bring it back to the front — it was floating, so it may be behind
    // whatever the user was actually working in.
    makeKeyAndOrderFront(nil)
    return true
  }
}
