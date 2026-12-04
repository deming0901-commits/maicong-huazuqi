import Foundation
import HarnessLightCore

var failures: [String] = []

func check(_ condition: Bool, _ label: String) {
    if condition { print("ok   \(label)") }
    else { failures.append(label); print("FAIL \(label)") }
}

func jsonEvent(_ session: String, _ event: String, _ type: String? = nil) -> Data {
    var object: [String: Any] = [
        "session_id": session, "event": event, "generation_id": "g-\(session)",
        "prompt": "do not store this", "tool_input": ["secret": true],
    ]
    if let type { object["notification_type"] = type }
    return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
}

// Protocol frames (M HUB 2.0 QHW, reverse-engineered)
let bar = LightBarState(on: true, color: SignalColor(red: 255, green: 132, blue: 0), brightness: 80, pattern: .steady)
let report = MchoseFrame.qhwFrame(command: QHW.cmdSetLightEffectParams, payload: MchoseFrame.setSideEffectPayload(state: bar), sequence: 3)
check(report.count == 19, "QHW report exact length (8 header + 10 payload + xor)")
check(report[0] == 0x4d && report[3] == 10, "QHW report id and payload length")
check(report[2] == 3 && report[1] == 1, "QHW header version/flags")
check(UInt16(report[4]) | (UInt16(report[5]) << 8) == 771, "QHW setLightEffectParams command")
check(report[18] == MchoseFrame.qhwChecksum(report, payloadLength: 10), "QHW XOR checksum")
check(Array(report[8..<18]) == [0x40, 0x03, 1, 80, 0, 9, 0, 255, 132, 0], "QHW side band color payload")
let legacy = MchoseFrame.legacyReport(state: bar)
check(legacy.count == 20 && legacy[19] == MchoseFrame.legacyChecksum(legacy), "legacy 0x13 checksum")

// Bundle must select the effect slot (512), write colour (771), ENABLE the
// mode (770), then optionally persist the profile (779). Both 512 and 770
// were missing before, which is why the bar stayed dark.
let profile = [UInt8](repeating: 0, count: 11)
let bundle = MchoseFrame.sideBarReports(state: bar, profileBytes: profile, sequence: 0)
check(bundle.count == 4, "side bar selects slot, writes color, enables mode, then profile")
check(UInt16(bundle[0][4]) | (UInt16(bundle[0][5]) << 8) == 512, "bundle[0] getLightEffectParams selects the slot")
check(bundle[0][3] == 3 && Array(bundle[0][8..<11]) == [0x40, 3, 1], "512 payload = side band slot, effect 3, flag 1")
check(UInt16(bundle[1][4]) | (UInt16(bundle[1][5]) << 8) == 771, "bundle[1] setLightEffectParams")
check(UInt16(bundle[2][4]) | (UInt16(bundle[2][5]) << 8) == 770, "bundle[2] setLightEffectMode (the required enable frame)")
check(bundle[2][3] == 3 && Array(bundle[2][8..<11]) == [0, 2, 3], "770 payload = profile 0, side band 2, constant-on mode 3")
check(UInt16(bundle[3][4]) | (UInt16(bundle[3][5]) << 8) == 779, "bundle[3] setProfileConfig command")
check(bundle[3][13] == 3 && bundle[3][17] & 0x20 != 0, "profile marks the side band enabled (0x20) with effect 3")

// Without a profile snapshot the bundle is the three-command official sequence.
let shortBundle = MchoseFrame.sideBarReports(state: bar, profileBytes: nil, sequence: 0)
check(shortBundle.count == 3, "no profile snapshot -> no 779 frame")

let expected = LightBarState(on: true, color: SignalColor(red: 0, green: 0, blue: 255), brightness: 100, pattern: .steady)
var echoed = MchoseFrame.qhwFrame(command: QHW.cmdSetLightEffectParams, payload: MchoseFrame.setSideEffectPayload(state: expected), sequence: 0)
check(MchoseFrame.echoedState(in: echoed, mode: .qhw, opcode: 771, expected: expected) == true, "readback match")
echoed[10] = 0x22
echoed[18] = MchoseFrame.qhwChecksum(echoed, payloadLength: 10)
check(MchoseFrame.echoedState(in: echoed, mode: .qhw, opcode: 771, expected: expected) == false, "readback mismatch")
check(MchoseFrame.echoedState(in: [UInt8](repeating: 0, count: 64), mode: .qhw, opcode: 771, expected: expected) == nil,
      "readback unsupported is nil")

// A real M HUB capture: 0x0022 occupy broadcast, 17-byte payload, XOR from byte 2.
let captured: [UInt8] = [
  0x4D, 0x01, 0x03, 0x11, 0x22, 0x00, 0x00, 0x55,
  0x00, 0x6F, 0x6B, 0x71, 0x39, 0x73, 0x36, 0x78,
  0x75, 0x6D, 0x78, 0x36, 0x37, 0x76, 0x72, 0x30, 0x36, 0x77,
]
check(captured.count == 26, "captured occupy frame length")
check(captured[25] == MchoseFrame.qhwChecksum(captured, payloadLength: 17), "official checksum reproduced")
check(captured[25] == 0x77, "official checksum byte")
let occupy = MchoseFrame.occupyFrame(
  browserID: "okq9s6xu", expiresAt: Date(timeIntervalSince1970: 1_796_221_657), sequence: 0x55
)
check(occupy.count == 26, "occupy frame exact length")
check(UInt16(occupy[4]) | (UInt16(occupy[5]) << 8) == 34, "occupy command 0x0022")
check(Array(occupy[9..<17]) == Array("okq9s6xu".utf8), "occupy browser ID bytes")
check(Array(occupy[17..<25]).allSatisfy { $0 == 0 || ($0 >= 0x30 && $0 <= 0x7A) }, "occupy expiry base36")

// Event mapping and privacy allowlist
check(HarnessEventMapper.signal(for: "turn/start") == .execution, "turn/start -> executing")
check(HarnessEventMapper.signal(for: "tool/call") == .execution, "tool/call -> executing")
check(HarnessEventMapper.signal(for: "approval/request") == .attention, "approval -> attention")
check(HarnessEventMapper.signal(for: "user-questions/request") == .attention, "question -> attention")
check(HarnessEventMapper.signal(for: "turn/end") == .completion, "turn/end -> completion")
check(HarnessEventMapper.signal(for: "unknown/event") == nil, "unknown event ignored")
let payload = HarnessEventMapper.allowedPayload(["session_id": "abc", "event": "turn/end", "prompt": "secret"])
check(payload["session_id"] as? String == "abc" && payload["prompt"] == nil, "event payload allowlist")

// Status aggregation
let directory = FileManager.default.temporaryDirectory.appendingPathComponent("wbl-selftest-\(UUID().uuidString)")
let store = StatusStore(directory: directory)
try? store.ensureDirectory()
defer { try? FileManager.default.removeItem(at: directory) }
let now = Date().timeIntervalSince1970
store.ingest(stdinData: jsonEvent("a", "turn/end"), now: now)
store.ingest(stdinData: jsonEvent("b", "turn/start"), now: now)
let first = store.aggregate(preferences: Preferences(), now: now)
check(first.state.kind == .execution && first.summary.execution == 1 && first.summary.completion == 1,
      "execution outranks completion")
var timedPrefs = Preferences()
timedPrefs.completionUntilInteraction = false     // the timed path, not the sticky one
check(store.aggregate(preferences: timedPrefs, now: now + 6).summary.completion == 0,
      "completion expires on a timer when stickiness is off")
store.ingest(stdinData: jsonEvent("c", "approval/request"), now: now)
check(store.aggregate(preferences: Preferences(), now: now).state.kind == .attention, "attention outranks execution")

var hiddenPrefs = Preferences()
var attentionAppearance = hiddenPrefs.appearance(for: .attention)
attentionAppearance.enabled = false
hiddenPrefs.setAppearance(attentionAppearance, for: .attention)
let hidden = store.aggregate(preferences: hiddenPrefs, now: now)
check(hidden.state.kind == .execution && hidden.summary.hidden.contains(.attention), "hidden signal reveals next state")

// Device selection
func device(_ vendor: UInt16, _ name: String, _ usagePage: UInt16, _ output: Int) -> HIDDeviceDescriptor {
    HIDDeviceDescriptor(id: UUID().uuidString, vendorID: vendor, productID: 0x2001, product: name,
                        bus: .usb, usagePage: usagePage, usage: 0, maxOutputReportSize: output)
}
let standard = device(0x41e4, "MCHOSE G87 V3", 1, 64)
let control = device(0x41e4, "MCHOSE G87 V3", 0xff01, 64)
if case .failure(.unsupportedInterface) = HIDController.select([standard]) { check(true, "standard interface rejected") }
else { check(false, "standard interface rejected") }
if case .success(let selected) = HIDController.select([standard, control]) { check(selected.id == control.id, "vendor interface selected") }
else { check(false, "vendor interface selected") }
if case .failure(.notFound) = HIDController.select([device(0x1234, "Other", 0xff01, 64)]) { check(true, "other vendor ignored") }
else { check(false, "other vendor ignored") }
let g87V3ById = HIDDeviceDescriptor(
    id: "v3", vendorID: 0x3837, productID: 0x2029, product: "MCHOSE HID",
    bus: .usb, usagePage: 0xff00, usage: 1, maxOutputReportSize: 64
)
if case .success(let selected) = HIDController.select([g87V3ById]) { check(selected.id == "v3", "G87 V3 recognized by VID/PID") }
else { check(false, "G87 V3 recognized by VID/PID") }

// Both the cable and the 2.4G receiver can be present; the cable wins.
let wiredControl = HIDDeviceDescriptor(
    id: "wired", vendorID: 0x3837, productID: 0x2029, product: "MCHOSE G87 V3 (8K)",
    bus: .usb, usagePage: 0xff80, usage: 1, maxOutputReportSize: 64
)
let receiverControl = HIDDeviceDescriptor(
    id: "receiver", vendorID: 0x3837, productID: 0x1015, product: "MCHOSE G87 V3 2.4G",
    bus: .usb, usagePage: 0xff80, usage: 1, maxOutputReportSize: 64
)
if case .success(let selected) = HIDController.select([receiverControl, wiredControl]) {
    check(selected.productID == 0x2029, "wired keyboard preferred when both links are present")
} else { check(false, "wired keyboard preferred when both links are present") }
if case .success(let selected) = HIDController.select([receiverControl]) {
    check(selected.productID == 0x1015, "2.4G receiver still selected alone")
} else { check(false, "2.4G receiver still selected alone") }

// Bridge wire format: heartbeat, command and response round-trip, stale
// detection, and the summary the menu shows.
let bridgeDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("wbl-bridge-\(UUID().uuidString)")
let bridge = BridgeClient(directory: bridgeDirectory)
try? FileManager.default.createDirectory(at: bridgeDirectory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: bridgeDirectory) }
check(bridge.health(now: 1000) == .missing, "no heartbeat -> missing")
let heartbeat = BridgeHeartbeat(
    version: "1.0.0", updated: 1000, pid: 42, profile: "desktop",
    current: BridgeModel(provider: "deepseek-account", model: "deepseek-flash", name: "DeepSeek Flash"),
    models: [BridgeModel(provider: "deepseek-account", model: "deepseek-flash", name: "DeepSeek Flash")]
)
let heartbeatData = try! JSONEncoder().encode(heartbeat)
try? heartbeatData.write(to: bridge.heartbeatURL)
check(bridge.health(now: 1005) == .online(heartbeat), "fresh heartbeat -> online")
if case .stale(let age) = bridge.health(now: 1100, staleAfter: 20) { check(Int(age) == 100, "old heartbeat -> stale") }
else { check(false, "old heartbeat -> stale") }
let command = BridgeCommand(id: "abc", cmd: "step", delta: 3, field: "reasoning", at: 1)
let commandData = try! JSONEncoder().encode(command)
let decodedCommand = try! JSONDecoder().decode(BridgeCommand.self, from: commandData)
check(decodedCommand == command, "command round-trip")
let response = BridgeResponse(
    id: "abc", ok: true, provider: "deepseek-account", model: "deepseek-flash",
    name: "DeepSeek Flash", index: 1, count: 3, at: 2
)
let responseData = try! JSONEncoder().encode(response)
check(try! JSONDecoder().decode(BridgeResponse.self, from: responseData) == response, "response round-trip")
check(response.summary == "2/3 · DeepSeek Flash", "response summary")
check(Preferences().wheelAction == .reasoning, "default wheel action is reasoning")
check(BridgeModel(provider: "p", model: "m", name: "N", effort: "high", effortName: "High").displayName == "N · High",
      "model display name includes effort")
let effortResponse = BridgeResponse(
    id: "e", ok: true, provider: "deepseek-account", model: "deepseek-flash",
    name: "DeepSeek-V4.1-Flash", field: "reasoning", effort: "high", effortName: "High",
    index: 2, count: 4, at: 0
)
check(effortResponse.summary == "High · 3/4", "effort summary")
check(BridgeResponse(id: "x", ok: false, error: "no models", at: 0).summary == "no models", "failure summary")
check(SupportPaths.statusDirectory.lastPathComponent == "status", "status directory")

// Window title -> session routing. The Web UI title is
// "<session title> — DeepSeek Harness", and the new-session page has no title.
let routed = BridgeHeartbeat(
    version: "1", updated: 1, sessions: [
        BridgeSession(id: "blank", title: nil, blank: true, createdAt: 2),
        BridgeSession(id: "work", title: "WorkBuddy 改用 DeepSeek Harness", blank: false, createdAt: 1),
    ]
)
check(routed.sessionId(forWindowTitle: "DeepSeek Harness") == "blank", "title without session -> blank session")
check(routed.sessionId(forWindowTitle: "新会话 — DeepSeek Harness") == "blank", "new-session title -> blank session")
check(routed.sessionId(forWindowTitle: "WorkBuddy 改用 DeepSeek Harness — DeepSeek Harness") == "work",
      "exact title -> matching session")
check(routed.sessionId(forWindowTitle: "Something else — DeepSeek Harness") == nil,
      "unknown title -> let the plugin decide")
check(routed.sessionId(forWindowTitle: nil) == "blank", "no title -> blank session")

// Side key parsing: the captured frame from the real keyboard, zero-padded to
// the interface's 64-byte report length.
var sideFrame = [UInt8](repeating: 0, count: 64)
sideFrame[0] = 0x4D   // report ID
sideFrame[1] = 0x01   // version
sideFrame[2] = 0x01   // flags = 1 (EVENT_MANUAL_REPORT)
sideFrame[3] = 0x18   // payload length
sideFrame[4] = 0x00   // command 1792 = 0x0700, little endian
sideFrame[5] = 0x07
sideFrame[9] = 0x40   // bitmap 0x4000 = wheelKeyMode changed
sideFrame[26] = 0x00  // new wheel mode: volume
check(VendorEvent.sideKeyWheelMode(in: sideFrame) == 0x00, "side key parsed")
sideFrame[26] = 0x02
check(VendorEvent.sideKeyWheelMode(in: sideFrame) == 0x02, "side key carries wheel mode")
sideFrame[5] = 0x08   // a different command must not look like the side key
check(VendorEvent.sideKeyWheelMode(in: sideFrame) == nil, "unrelated vendor frame ignored")
sideFrame[5] = 0x07
sideFrame[9] = 0x00   // bitmap without 0x4000 is a different field change
check(VendorEvent.sideKeyWheelMode(in: sideFrame) == nil, "other bitmap bits ignored")

// Wired firmware 0.19: 0x0702, payload [key=1, state]. Press = 1, release = 0.
var wiredSideKey = [UInt8](repeating: 0, count: 64)
wiredSideKey[0] = 0x4D
wiredSideKey[1] = 0x01
wiredSideKey[2] = 0x01
wiredSideKey[3] = 0x02
wiredSideKey[4] = 0x02
wiredSideKey[5] = 0x07
wiredSideKey[8] = 0x01
wiredSideKey[9] = 0x01
check(VendorEvent.sideKeyButtonPressed(in: wiredSideKey), "wired side key press parsed")
wiredSideKey[9] = 0x00
check(!VendorEvent.sideKeyButtonPressed(in: wiredSideKey), "wired side key release ignored")

// Balance alert: the bar must stay strongly red rather than dimming into the
// rose-gold mid-tones a breathing LED produces at low brightness.
let alertRange = BalanceAlertLook.brightnessRange()
check(BalanceAlertLook.appearance.color.hex == "#FF0000", "balance alert uses pure red")
check(alertRange.min >= 24 && alertRange.min <= 32, "balance alert dips to ~1/4 brightness for a visible pulse (got \(alertRange.min))")
check(alertRange.max >= 99, "balance alert reaches full brightness (got \(alertRange.max))")
// The alert deliberately keeps a high floor so the LED stays red rather than
// rose-gold; a ~20 point swing is the pulse that remains.
check(alertRange.max - alertRange.min >= 65, "balance alert swing is deep enough to notice (range \(alertRange.min)-%\(alertRange.max))")

// MARK: - Cold-start regression guards
//
// These pin the shape of the side-key cold start so a later edit cannot quietly
// restore any of the failure modes that were already fixed once:
//   * a single NSWorkspace request with no polling (request silently dropped)
//   * a short launch deadline that abandons a slow Electron start
//   * trusting a pid that appears and dies in ~0.1s ("ghost" relaunch)
//   * trusting an "already running" pid without checking it is alive
//   * ignoring the leftover single-instance lock of the instance that just quit
// The checks read the source, so the build fails loudly if any of it is undone.
let coreSources = URL(fileURLWithPath: "Sources/HarnessLightCore")
if let appSource = try? String(contentsOf: coreSources.appendingPathComponent("HarnessApp.swift"), encoding: .utf8) {
    check(appSource.contains("private static let pollInterval: TimeInterval = 0.2"),
          "cold start polls the process table every 0.2s")
    check(appSource.contains("private static let stableWindow: TimeInterval = 1.2"),
          "a launched process must stay alive before it counts")
    check(appSource.contains("private static let launchDeadline: TimeInterval = 20"),
          "cold start waits 20s, not the old 8s that abandoned slow starts")
    check(appSource.contains("case workspace, openBundle, openPath, direct"),
          "four independent launch channels exist")
    check(appSource.contains("pid -1"),
          "a pid -1 completion switches channel instead of waiting")
    check(appSource.contains("cleanStaleLock"),
          "a ghost launch clears the leftover single-instance lock")
    check(appSource.contains("processes()"),
          "the launch waits on the process table, not on NSRunningApplication alone")
} else {
    check(false, "HarnessApp.swift is readable for cold-start guards")
}
if let singletonSource = try? String(contentsOf: coreSources.appendingPathComponent("DSHSingleton.swift"), encoding: .utf8) {
    check(singletonSource.contains("-> Bool"),
          "cleanStaleLock reports what it did")
    check(singletonSource.contains("destinationOfSymbolicLink"),
          "a dangling SingletonLock symlink is handled, not assumed absent")
} else {
    check(false, "DSHSingleton.swift is readable for cold-start guards")
}

// Side-key toggle: frontmost DSH must minimise, not just re-activate.
if let appSource = try? String(contentsOf: coreSources.appendingPathComponent("HarnessApp.swift"), encoding: .utf8) {
    check(appSource.contains("public static func toggle("), "side key has a toggle path")
    check(appSource.contains("kAXMinimizedAttribute"), "the toggle minimises through AX")
    check(appSource.contains("侧键：DeepSeek Harness 在前台 -> 最小化"), "the toggle logs the minimise decision")
}

// Launch at login: the switch must be backed by the real login-item status,
// not just a stored preference, and both languages must have the strings.
if let loginSource = try? String(contentsOf: coreSources.appendingPathComponent("LoginLaunch.swift"), encoding: .utf8) {
    check(loginSource.contains("SMAppService.mainApp.status"), "login item reads the real system status")
    check(loginSource.contains("case requiresApproval"), "login item reports the approval state")
    check(loginSource.contains("func reconcile"), "login item reconciles preference with the system")
}
let zh = L.table["zh-Hans"] ?? [:]
let en = L.table["en"] ?? [:]
for key in ["settings.launchAtLogin", "settings.launchAtLoginHint", "settings.launchAtLoginApproval"] {
    check(zh[key]?.isEmpty == false, "zh string present: \(key)")
    check(en[key]?.isEmpty == false, "en string present: \(key)")
}
check(Preferences().launchAtLogin, "a fresh install launches at login by default")

// Official mode: handing the keyboard back must cover all three surfaces.
if let lightingSource = try? String(contentsOf: coreSources.appendingPathComponent("LightingController.swift"), encoding: .utf8) {
    check(lightingSource.contains("func setOfficialMode"), "official mode has an explicit handover")
    check(lightingSource.contains("official mode ON: releasing the keyboard"), "the handover is logged")
    check(lightingSource.contains("return LightingOutcome(written: false, readbackMatched: nil, message: \"official mode\")"),
          "apply() writes nothing while official mode is on")
    check(lightingSource.contains("if !officialMode { startOccupyHeartbeat() }"),
          "official mode stops claiming the device")
}
if let monitorSource = try? String(contentsOf: URL(fileURLWithPath: "Sources/HarnessLight/main.swift"), encoding: .utf8) {
    check(monitorSource.contains("official mode") , "keyboard events check official mode")
}
check(Preferences().officialMode == false, "official mode is off by default")
let zhOfficial = (L.table["zh-Hans"] ?? [:])["settings.officialMode"] ?? ""
let enOfficial = (L.table["en"] ?? [:])["settings.officialMode"] ?? ""
check(!zhOfficial.isEmpty && !enOfficial.isEmpty, "official mode strings exist in both languages")

// The light-bar preview is just the 12 LEDs: the keycap row was removed and the
// wireframe enlarged, so it reads as the bar itself rather than a keyboard.
if let viewsSource = try? String(contentsOf: URL(fileURLWithPath: "Sources/HarnessLight/Views.swift"), encoding: .utf8) {
    check(!viewsSource.contains("\"↑\", \"←\", \"↓\", \"→\""), "the keycap row is gone from the bar preview")
    check(viewsSource.contains("private let ledCount = 12"), "the bar still models 12 LEDs")
}

// Menu-bar dot vocabulary: grey steady / blue slow breathe / amber tight
// breathe / green steady, with a highlight that breathes in every state.
if let iconSource = try? String(contentsOf: URL(fileURLWithPath: "Sources/HarnessLight/StatusIcon.swift"), encoding: .utf8) {
    check(iconSource.contains("red: 142, green: 142, blue: 147)"), "idle dot is grey")
    check(iconSource.contains("red: 0, green: 140, blue: 255)"), "executing dot is blue")
    check(iconSource.contains("red: 255, green: 179, blue: 0)"), "waiting dot is amber")
    check(iconSource.contains("red: 52, green: 199, blue: 89)"), "done dot is green")
    check(iconSource.contains("period: 2.4") && iconSource.contains("period: 1.0"),
          "slow breathe while executing, tight breathe while waiting")
    check(iconSource.contains("NSColor.white.withAlphaComponent(0.22 * sheen)"),
          "the highlight breathes")
}

// Sticky completion: with `completionUntilInteraction`, a finished record must
// outlive displaySeconds and only disappear when an interaction clears it.
do {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("selftest-status-\(UUID().uuidString)", isDirectory: true)
    let store = StatusStore(directory: dir)
    var prefs = Preferences()
    let now = Date().timeIntervalSince1970
    _ = store.write(session: "s1", owner: "s1", state: .completion, at: now)

    prefs.completionUntilInteraction = true
    let sticky = store.aggregate(preferences: prefs, now: now + 600)
    check(sticky.state.kind == .completion, "sticky completion survives the display window")

    prefs.completionUntilInteraction = false
    let timed = store.aggregate(preferences: prefs, now: now + 600)
    check(timed.state.kind == nil, "without stickiness the completion still times out")

    prefs.completionUntilInteraction = true
    let removed = store.clearCompletion()
    let after = store.aggregate(preferences: prefs, now: now + 600)
    check(removed == 1, "the interaction clears exactly the finished record")
    check(after.state.kind == nil, "clearing the completion returns the bar to idle")
    try? FileManager.default.removeItem(at: dir)
}

// Side-key gesture: one press acts once, two presses inside the window act as
// a double click, and near-simultaneous echoes count as one press.
// The callbacks run on the main queue, so the test pumps the run loop rather
// than sleeping -- otherwise nothing could ever fire.
func runGesture(_ gapsMilliseconds: [UInt64]) -> (singles: Int, doubles: Int) {
    let gesture = SideKeyGesture()
    var singles = 0
    var doubles = 0
    let fire = {
        gesture.press(single: { singles += 1 }, double: { doubles += 1 })
    }
    fire()
    for gap in gapsMilliseconds.dropFirst() {
        RunLoop.current.run(until: Date().addingTimeInterval(Double(gap) / 1000))
        fire()
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.9))
    return (singles, doubles)
}

let onePress = runGesture([0])
check(onePress.singles == 1 && onePress.doubles == 0, "one press is a single click")

let twoPresses = runGesture([0, 200])
check(twoPresses.doubles == 1 && twoPresses.singles == 0,
      "two presses inside the window are a double click")

let coalescedPair = runGesture([0, 40])
check(coalescedPair.singles == 1 && coalescedPair.doubles == 0,
      "an immediate duplicate is coalesced, not a double click")

let slowSecond = runGesture([0, 600])
check(slowSecond.doubles == 0 && slowSecond.singles >= 1,
      "a slow second press is not a double click")

if failures.isEmpty {
    print("ALL CHECKS PASSED")
} else {
    print("FAILED: \(failures.count) -> \(failures.joined(separator: ", "))")
    exit(1)
}
