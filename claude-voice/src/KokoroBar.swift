// Menu bar control for the Kokoro read-aloud queue: Play/Pause (or Replay last when idle), a Recent submenu (last replies, click to replay one), Stop, Quit.
// Build: swiftc -O -o KokoroBar KokoroBar.swift   (plain binary, run by the LaunchAgent; no Dock icon via .accessory activation policy)
// State and actions come from ~/.claude-pro/hooks/tts-control.sh. Updates are event driven: a DispatchSource watches the queue
// directory (tickets and the "paused" flag live there) and the history directory (feeds the Recent cache); a slow timer runs only while something is queued, to notice a player that died.
import AppKit

let cfg = NSHomeDirectory() + "/.claude-pro"
let control = cfg + "/hooks/tts-control.sh"
let queueDir = cfg + "/tts-queue"
let historyDir = cfg + "/tts-history"

// Watches one directory; when it is deleted or renamed the source is cancelled and re-armed, retrying every 5 s while the directory is missing.
final class DirWatcher {
  let path: String, create: Bool, onChange: () -> Void
  var source: DispatchSourceFileSystemObject?
  init(path: String, create: Bool, onChange: @escaping () -> Void) {
    self.path = path; self.create = create; self.onChange = onChange
    arm()
  }
  func arm() {
    if create { try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
    let fd = open(path, O_EVTONLY)
    guard fd >= 0 else {
      DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.arm(); if self?.source != nil { self?.onChange() } }
      return
    }
    let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: .main)
    s.setEventHandler { [weak self, weak s] in
      guard let self = self else { return }
      if let s = s, !s.data.intersection([.delete, .rename]).isEmpty {
        s.cancel()
        self.source = nil
        self.arm()
      }
      self.onChange()
    }
    s.setCancelHandler { close(fd) }
    s.resume()
    source = s
  }
}

enum State: String { case idle, playing, paused }

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
  let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  let menu = NSMenu()
  let stateLine = NSMenuItem(title: "Idle", action: nil, keyEquivalent: "")
  let playPause = NSMenuItem(title: "Replay last", action: #selector(playPauseClicked), keyEquivalent: "")
  let stopItem = NSMenuItem(title: "Stop", action: #selector(stopClicked), keyEquivalent: "")
  let recentItem = NSMenuItem(title: "Recent", action: nil, keyEquivalent: "")
  let recentMenu = NSMenu(title: "Recent")
  var state = State.idle
  var queueWatch: DirWatcher?, historyWatch: DirWatcher?
  var recent: [[String]] = []
  var recentBusy = false, recentAgain = false
  var timer: Timer?
  var busy = false, again = false

  func applicationDidFinishLaunching(_ n: Notification) {
    menu.autoenablesItems = false
    menu.delegate = self
    stateLine.isEnabled = false
    playPause.target = self; stopItem.target = self
    let quit = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    recentMenu.autoenablesItems = false
    recentMenu.delegate = self
    recentItem.submenu = recentMenu
    for i in [stateLine, NSMenuItem.separator(), playPause, recentItem, stopItem, NSMenuItem.separator(), quit] { menu.addItem(i) }

    if let b = item.button {
      b.target = self; b.action = #selector(iconClicked)
      b.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }
    render()
    queueWatch = DirWatcher(path: queueDir, create: true) { [weak self] in self?.refresh() }
    historyWatch = DirWatcher(path: historyDir, create: false) { [weak self] in self?.refreshRecent() }
    refresh()
    refreshRecent()
  }

  // Option-click stops; a plain click opens the menu (assigned only for the click so the button action still fires).
  @objc func iconClicked() {
    if NSApp.currentEvent?.modifierFlags.contains(.option) == true { run("stop"); return }
    refresh()
    item.menu = menu
    item.button?.performClick(nil)
    item.menu = nil
  }

  func menuWillOpen(_ m: NSMenu) { if m === menu { refresh() } }

  // `tts-control.sh list` (id, HH:MM, label, reply start; tab separated, newest first) is slow (jq per entry), so it runs off the main thread into a cache whenever the history directory changes; the submenu is filled from that cache.
  func refreshRecent() {
    if recentBusy { recentAgain = true; return }
    recentBusy = true
    DispatchQueue.global(qos: .utility).async {
      let rows = App.exec(["list"]).split(separator: "\n").map { $0.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init) }.filter { $0.count == 4 }
      DispatchQueue.main.async {
        self.recentBusy = false
        self.recent = Array(rows.prefix(10))
        if self.recentAgain { self.recentAgain = false; self.refreshRecent() }
      }
    }
  }

  func menuNeedsUpdate(_ m: NSMenu) {
    guard m === recentMenu else { return }
    m.removeAllItems()
    let rows = recent
    if rows.isEmpty {
      let none = NSMenuItem(title: "No recent replies", action: nil, keyEquivalent: "")
      none.isEnabled = false
      m.addItem(none)
      return
    }
    for r in rows {
      let title = "\(r[1]) · \(r[2])"
      let it = NSMenuItem(title: title.count > 70 ? String(title.prefix(69)) + "…" : title, action: #selector(recentClicked(_:)), keyEquivalent: "")
      it.target = self
      it.representedObject = r[0]
      it.toolTip = r[3].count > 200 ? String(r[3].prefix(200)) + "…" : r[3]
      m.addItem(it)
    }
  }

  @objc func recentClicked(_ sender: NSMenuItem) {
    if let id = sender.representedObject as? String { run("replay", id) }
  }

  // Runs `tts-control.sh status` off the main thread; overlapping requests collapse into one rerun.
  func refresh() {
    if busy { again = true; return }
    busy = true
    DispatchQueue.global(qos: .utility).async {
      let out = App.exec(["status"])
      DispatchQueue.main.async {
        self.busy = false
        self.state = State(rawValue: out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .idle
        self.render()
        if self.again { self.again = false; self.refresh() }
      }
    }
  }

  func render() {
    let (sym, desc, line, action): (String, String, String, String) = {
      switch state {
      case .idle: return ("speaker", "Kokoro idle", "Idle", "Replay last")
      case .playing: return ("speaker.wave.2", "Kokoro speaking", "Speaking…", "Pause")
      case .paused: return ("pause.circle", "Kokoro paused", "Paused", "Resume")
      }
    }()
    let img = NSImage(systemSymbolName: sym, accessibilityDescription: desc)
    img?.isTemplate = true
    item.button?.image = img
    stateLine.title = line
    playPause.title = action
    stopItem.isEnabled = state != .idle
    // The slow poll only exists while a reply is queued (it catches a player killed without cleanup); idle costs nothing.
    if state == .idle { timer?.invalidate(); timer = nil }
    else if timer == nil { timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.refresh() } }
  }

  @objc func playPauseClicked() {
    switch state {
    case .idle: run("replay")
    case .playing: run("pause")
    case .paused: run("resume")
    }
  }
  @objc func stopClicked() { run("stop") }

  func run(_ cmd: String, _ arg: String? = nil) {
    DispatchQueue.global(qos: .userInitiated).async {
      _ = App.exec(arg.map { [cmd, $0] } ?? [cmd])
      DispatchQueue.main.async { self.refresh() }
    }
  }

  static func exec(_ args: [String]) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = [control] + args
    p.standardInput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    let pipe = Pipe(); p.standardOutput = pipe
    do { try p.run() } catch { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
  }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()
