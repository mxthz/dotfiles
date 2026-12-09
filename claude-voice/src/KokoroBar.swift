// Menu bar control for the Kokoro read-aloud queue (the source label of the reply being spoken shows next to the icon): Play/Pause (or Replay last when idle), Read selection, a Recent submenu (last replies, click to replay one), Stop, Quit.
// Build: swiftc -O -o KokoroBar.new KokoroBar.swift && codesign -f -s - -i com.mxthz.KokoroBar KokoroBar.new, then mv over KokoroBar (what install.sh does; plain binary run by the LaunchAgent; no Dock icon via .accessory activation policy)
// State and actions come from ~/.claude-pro/hooks/tts-control.sh. Updates are event driven: a DispatchSource watches the queue
// directory (tickets and the "paused" and "mic-held" flags live there) and the history directory (feeds the Recent cache); a slow timer runs only while something is queued, to notice a player that died.
import AppKit
import ApplicationServices

let cfg = NSHomeDirectory() + "/.claude-pro"
let control = cfg + "/hooks/tts-control.sh"
let queueDir = cfg + "/tts-queue"
let historyDir = cfg + "/tts-history"
let speakText = cfg + "/hooks/speak-text.sh"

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

enum State: String { case idle, playing, paused, held }

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
  let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  let menu = NSMenu()
  let stateLine = NSMenuItem(title: "Idle", action: nil, keyEquivalent: "")
  let playPause = NSMenuItem(title: "Replay last", action: #selector(playPauseClicked), keyEquivalent: "")
  let stopItem = NSMenuItem(title: "Stop", action: #selector(stopClicked), keyEquivalent: "")
  let readItem = NSMenuItem(title: "Read selection", action: #selector(readSelectionClicked), keyEquivalent: "")
  let recentItem = NSMenuItem(title: "Recent", action: nil, keyEquivalent: "")
  let recentMenu = NSMenu(title: "Recent")
  var state = State.idle
  var label = ""
  var noteUntil = Date.distantPast
  var queueWatch: DirWatcher?, historyWatch: DirWatcher?
  var recent: [[String]] = []
  var recentBusy = false, recentAgain = false
  var timer: Timer?
  var busy = false, again = false
  // Frontmost app other than this one: opening the status item menu does not activate it, but the activation observer keeps a fallback in case it ever does.
  var lastFront: NSRunningApplication?
  var menuFront: NSRunningApplication?
  var readBusy = false
  // The system prompt is shown once per launch; later attempts only check.
  var axPrompted = false

  func applicationDidFinishLaunching(_ n: Notification) {
    menu.autoenablesItems = false
    menu.delegate = self
    stateLine.isEnabled = false
    playPause.target = self; stopItem.target = self; readItem.target = self
    let quit = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    recentMenu.autoenablesItems = false
    recentMenu.delegate = self
    recentItem.submenu = recentMenu
    for i in [stateLine, NSMenuItem.separator(), playPause, readItem, recentItem, stopItem, NSMenuItem.separator(), quit] { menu.addItem(i) }

    if let b = item.button {
      b.target = self; b.action = #selector(iconClicked)
      b.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }
    readItem.isEnabled = true
    lastFront = App.otherFront()
    NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
      if let a = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, a.processIdentifier != getpid() { self?.lastFront = a }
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

  func menuWillOpen(_ m: NSMenu) {
    guard m === menu else { return }
    menuFront = App.otherFront() ?? lastFront
    refresh()
  }

  static func otherFront() -> NSRunningApplication? {
    guard let a = NSWorkspace.shared.frontmostApplication, a.processIdentifier != getpid() else { return nil }
    return a
  }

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
        // `status` prints the state, then (when the head reply has one) a TAB and its source label.
        let parts = out.trimmingCharacters(in: .newlines).split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        self.state = State(rawValue: parts.first.map { $0.trimmingCharacters(in: .whitespaces) } ?? "") ?? .idle
        self.label = self.state == .idle || parts.count < 2 ? "" : String(parts[1])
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
      case .held: return ("mic.circle", "Kokoro waiting for the microphone", "Waiting for mic", "Resume now")
      }
    }()
    let img = NSImage(systemSymbolName: sym, accessibilityDescription: desc)
    img?.isTemplate = true
    item.button?.image = img
    if Date() >= noteUntil { stateLine.title = label.isEmpty ? line : line.replacingOccurrences(of: "…", with: "") + ": " + label }
    // The source label sits next to the icon while a reply is queued (playing, paused or held); idle is the bare icon.
    if let b = item.button {
      if label.isEmpty {
        b.title = ""
        b.imagePosition = .imageOnly
        item.length = NSStatusItem.squareLength
      } else {
        b.title = label.count > 16 ? String(label.prefix(15)) + "…" : label
        b.font = NSFont.systemFont(ofSize: 11)
        b.imagePosition = .imageLeft
        item.length = NSStatusItem.variableLength
      }
    }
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
    case .paused, .held: run("resume")
    }
  }
  @objc func stopClicked() { run("stop") }

  // Read selection: the selected text of the app that was frontmost when the menu opened goes to speak-text.sh, like the "Speak with Kokoro" service.
  // Accessibility first (focused element's selected text); terminals and other apps that expose nothing get a synthesized Cmd+C with the pasteboard saved and restored.
  @objc func readSelectionClicked() {
    let target = menuFront ?? lastFront
    if !AXIsProcessTrusted() {
      if !axPrompted {
        axPrompted = true
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
      }
      NSSound.beep()
      note("Allow Accessibility, then retry")
      return
    }
    guard let target = target, !readBusy else { NSSound.beep(); return }
    readBusy = true
    DispatchQueue.global(qos: .userInitiated).async {
      var text = App.axSelection(pid: target.processIdentifier)
      if text.isEmpty { text = App.copySelection(target) }
      if !text.isEmpty {
        App.speak(text)
      }
      DispatchQueue.main.async {
        self.readBusy = false
        if text.isEmpty { NSSound.beep(); self.note("No selection") }
        self.refresh()
      }
    }
  }

  // Shows a short message on the state line, then restores it.
  func note(_ s: String) {
    stateLine.title = s
    noteUntil = Date().addingTimeInterval(3)
    DispatchQueue.main.asyncAfter(deadline: .now() + 3.05) { [weak self] in self?.render() }
  }

  static func axSelection(pid: pid_t) -> String {
    func selected(_ el: AXUIElement) -> String {
      var v: CFTypeRef?
      guard AXUIElementCopyAttributeValue(el, kAXSelectedTextAttribute as CFString, &v) == .success, let s = v as? String else { return "" }
      return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func focused(_ root: AXUIElement) -> AXUIElement? {
      AXUIElementSetMessagingTimeout(root, 1)
      var v: CFTypeRef?
      guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &v) == .success, let e = v, CFGetTypeID(e) == AXUIElementGetTypeID() else { return nil }
      return (e as! AXUIElement)
    }
    for root in [AXUIElementCreateSystemWide(), AXUIElementCreateApplication(pid)] {
      if let el = focused(root) { let t = selected(el); if !t.isEmpty { return t } }
    }
    return ""
  }

  // Fallback: Cmd+C to the frontmost app, wait up to 500 ms for the pasteboard to change, read it, put the saved contents back.
  // A copy that lands later (up to ~1 s more) is not spoken, but its clipboard change is still undone.
  // Concealed items (password managers) are never touched: none before the copy, and a copy that lands as concealed is not spoken (the saved clipboard is still restored).
  static func copySelection(_ target: NSRunningApplication) -> String {
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else { return "" }
    let pb = NSPasteboard.general
    let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    if (pb.pasteboardItems ?? []).contains(where: { $0.types.contains(concealed) }) { return "" }
    let saved: [[(NSPasteboard.PasteboardType, Data)]] = (pb.pasteboardItems ?? []).map { item in
      item.types.compactMap { t in item.data(forType: t).map { (t, $0) } }
    }
    let count = pb.changeCount
    let src = CGEventSource(stateID: .hidSystemState)
    for down in [true, false] {
      let e = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: down)
      e?.flags = .maskCommand
      e?.post(tap: .cghidEventTap)
    }
    func restore() {
      pb.clearContents()
      let items = saved.map { entries -> NSPasteboardItem in
        let it = NSPasteboardItem()
        for (t, d) in entries { it.setData(d, forType: t) }
        return it
      }
      if !items.isEmpty { pb.writeObjects(items) }
    }
    var text = ""
    for _ in 0..<25 {
      usleep(20_000)
      if pb.changeCount != count {
        usleep(30_000)
        let hidden = (pb.pasteboardItems ?? []).contains(where: { $0.types.contains(concealed) })
        if !hidden { text = pb.string(forType: .string) ?? "" }
        restore()
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }
    for _ in 0..<50 {
      usleep(20_000)
      if pb.changeCount != count { usleep(30_000); restore(); break }
    }
    return ""
  }

  static func speak(_ text: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = [speakText]
    var env = ProcessInfo.processInfo.environment
    env["SPEAK_TEXT_NO_TOGGLE"] = "1"
    p.environment = env
    let inPipe = Pipe()
    p.standardInput = inPipe
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return }
    let handle = inPipe.fileHandleForWriting
    try? handle.write(contentsOf: Data(text.utf8))
    try? handle.close()
    p.waitUntilExit()
  }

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

signal(SIGPIPE, SIG_IGN)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()
