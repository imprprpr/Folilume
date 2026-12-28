import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var appearanceObserver: NSKeyValueObservation?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()

    if #available(macOS 10.14, *) {
      appearanceObserver = NSApp.observe(\.effectiveAppearance, options: [.initial, .new]) { app, _ in
        let dark = app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        app.applicationIconImage = dark ? NSImage(named: "FolilumeDark") : nil
      }
    }
  }
}
