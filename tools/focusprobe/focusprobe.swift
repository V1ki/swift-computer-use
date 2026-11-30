// Standalone macOS experiment. Build: swiftc -O focusprobe.swift -o focusprobe
// No activation API, clicks, keys, cursor warps, global posting, or OpenAI IPC.
import AppKit
import CoreGraphics
import Darwin

struct ProbeError: Error, CustomStringConvertible { let description: String }
func fail(_ s: String) -> ProbeError { ProbeError(description: s) }
func number(_ o: Any?) -> Double? { (o as? NSNumber)?.doubleValue }
func pointJSON(_ p: CGPoint) -> [String: Double] { ["x": p.x, "y": p.y] }
func rectJSON(_ r: CGRect) -> [String: Double] { ["x":r.minX,"y":r.minY,"width":r.width,"height":r.height] }
func rect(_ o: Any?) -> CGRect? {
    guard let d = o as? [String:Any], let x = number(d["x"]), let y = number(d["y"]),
          let w = number(d["width"]), let h = number(d["height"]),
          [x,y,w,h].allSatisfy({ $0.isFinite }) else { return nil }
    return CGRect(x:x,y:y,width:w,height:h)
}
func distance(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x-b.x,a.y-b.y) }
func now() -> String { ISO8601DateFormatter().string(from:Date()) }

struct Options {
    var flipY = false
    var windowLocation = true
    var subtype: Int16 = 1
    var t3Subtype: Int16?
    var snapshotOnly = false
    init() throws {
        let a = Array(CommandLine.arguments.dropFirst()); var i = 0
        while i < a.count {
            switch a[i] {
            case "--flip-y": flipY = true
            case "--no-window-location": windowLocation = false
            case "--window-location": windowLocation = true
            case "--snapshot-only": snapshotOnly = true
            case "--subtype", "--t3-subtype":
                guard i+1 < a.count, let n = Int16(a[i+1]) else { throw fail("Expected Int16 subtype") }
                if a[i] == "--subtype" { subtype = n } else { t3Subtype = n }; i += 1
            case "--help":
                print("focusprobe [--flip-y] [--no-window-location] [--subtype N] [--t3-subtype N] [--snapshot-only]\nDefault T1/T2 subtype=applicationActivated (1), private window location enabled.\nT3 is opt-in, only after stationary T2; it uses overridden subtype and opposite local Y convention.\nAny guard/observation failure stops the entire run, with JSON persisted beside this executable.")
                exit(0)
            default: throw fail("Unknown option: \(a[i])")
            }; i += 1
        }
    }
    var json: [String:Any] { ["flipY":flipY,"windowLocation":windowLocation,"subtype":Int(subtype),"t3Subtype":t3Subtype.map { Int($0) } as Any? ?? NSNull(),"snapshotOnly":snapshotOnly,"dy":240] }
}

struct Snapshot {
    let raw: [String:Any]
    let pid: pid_t
    let windowID: CGWindowID
    let bounds: CGRect
    let frontPID: pid_t
    let frontApp: String
    let cursor: CGPoint
    let list: CGRect?
    let rows: [String:CGRect]
    let focused: Any
    let active: Any
    let onScreen: Any
    let focusedNodes: [[String:Any]]
    init(_ raw: [String:Any]) throws {
        self.raw = raw
        guard let s = raw["state"] as? [String:Any], let info = s["info"] as? [String:Any],
              let p = number(info["pid"]), p > 0, p <= Double(Int32.max),
              let w = info["window"] as? [String:Any], let wid = number(w["id"]), wid > 0, wid <= Double(UInt32.max),
              let b = rect(w["bounds"]), let fp = number(info["frontmostPID"]), fp > 0,
              let fa = info["frontmostApp"] as? String,
              let c = info["cursor"] as? [String:Any], let x = number(c["x"]), let y = number(c["y"]),
              let ax = s["accessibility"] as? [String:Any], let nodes = ax["nodes"] as? [[String:Any]]
        else { throw fail("Incomplete cua snapshot schema") }
        pid = pid_t(p); windowID = CGWindowID(wid); bounds = b; frontPID = pid_t(fp); frontApp = fa
        cursor = CGPoint(x:x,y:y); focused = w["isFocused"] ?? NSNull(); active = info["isActive"] ?? NSNull(); onScreen = w["isOnScreen"] ?? NSNull()
        var lists: [CGRect] = []; var items: [String:CGRect] = [:]; var fn: [[String:Any]] = []
        func walk(_ ns: [[String:Any]], insideList: Bool = false) throws {
            for n in ns {
                let id = n["identifier"] as? String ?? ""
                let inside = insideList || id == "session_list"
                if id == "session_list", let f = rect(n["frame"]) { lists.append(f) }
                if inside && id.hasPrefix("session_item_"), let f = rect(n["frame"]) {
                    if items[id] != nil { throw fail("Ambiguous duplicate row identifier \(id)") }; items[id] = f
                }
                if (n["states"] as? [String] ?? []).contains("focused") || (n["isFocused"] as? Bool == true) {
                    fn.append(["identifier":id,"role":n["role"] ?? NSNull(),"index":n["index"] ?? NSNull()])
                }
                try walk(n["children"] as? [[String:Any]] ?? [], insideList:inside)
            }
        }
        try walk(nodes)
        guard lists.count <= 1 else { throw fail("Multiple session_list nodes") }
        list = lists.first; rows = items; focusedNodes = fn
    }
    var json: [String:Any] {
        ["pid":Int(pid),"windowID":Int(windowID),"windowBounds":rectJSON(bounds),"frontmostPID":Int(frontPID),"frontmostApp":frontApp,"cursor":pointJSON(cursor),"sessionList":list.map(rectJSON) as Any? ?? NSNull(),"sessionItems":rows.mapValues(rectJSON),"isFocused":focused,"isActive":active,"isOnScreen":onScreen,"focusedNodes":focusedNodes]
    }
    var visibleRows: [String:CGRect] {
        guard let list else { return [:] }
        return rows.filter { $0.value.width > 0 && $0.value.height > 0 && $0.value.intersects(list) }
    }
}

typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void
final class Probe {
    let options: Options
    let output: URL
    var log: [String:Any]
    var captures: [[String:Any]] = []
    var trials: [[String:Any]] = []
    var posts: [[String:Any]] = []
    var baseline: Snapshot?
    var fastSamples = 0
    var maxCursorDistance = 0.0
    var privateSetter: SetWindowLocation?
    var frameworkHandle: UnsafeMutableRawPointer?
    init(_ options: Options) {
        self.options = options
        let formatter = DateFormatter(); formatter.dateFormat = "yyyyMMdd-HHmmss"
        let dir = URL(fileURLWithPath:CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent()
        var candidate = dir.appendingPathComponent("results-\(formatter.string(from:Date())).json")
        if FileManager.default.fileExists(atPath:candidate.path) { candidate = dir.appendingPathComponent("results-\(formatter.string(from:Date()))-\(getpid()).json") }
        output = candidate
        log = ["startedAt":now(),"options":options.json,"status":"running","limitations":["Frontmost/cursor/bounds guards are sampled (~10ms during waits and cua execution); no claim of mathematically continuous observation.","CGEventPostToPid has no delivery acknowledgement; an API call is not proof of target reception.","Sequential trials are stateful: synthetic activation may persist; no deactivation or restoration events are sent."]]
    }
    func save() throws {
        log["captures"] = captures; log["trials"] = trials; log["postedEvents"] = posts
        log["fastGuardSampleCount"] = fastSamples; log["maximumSampledCursorDistance"] = maxCursorDistance
        let data = try JSONSerialization.data(withJSONObject:log,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes])
        try data.write(to:output,options:.atomic)
    }
    // Passive guard only: no NSApplication shared instance, activation, mouse movement, or AX writes.
    func fastGuard() throws {
        guard let b = baseline else { return }
        guard let front = NSWorkspace.shared.frontmostApplication, let ev = CGEvent(source:nil) else { throw fail("Cannot observe current frontmost/cursor") }
        let cursor = ev.location; let d = distance(cursor,b.cursor)
        fastSamples += 1; maxCursorDistance = max(maxCursorDistance,d)
        var errors: [String] = []
        if front.processIdentifier == b.pid || front.processIdentifier != b.frontPID { errors.append("frontmost PID \(front.processIdentifier) != baseline \(b.frontPID), or equals WeChat") }
        if d >= 2 { errors.append("cursor displacement \(d) >= 2 pixels") }
        let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow,b.windowID) as? [[String:Any]] ?? []
        if let w = windows.first(where:{ number($0[kCGWindowNumber as String]) == Double(b.windowID) }),
           let bounds = w[kCGWindowBounds as String] as? [String:Any],
           let r = CGRect(dictionaryRepresentation:bounds as CFDictionary) {
            if r != b.bounds { errors.append("window bounds changed") }
            if number(w[kCGWindowOwnerPID as String]) != Double(b.pid) { errors.append("window owner changed") }
        } else { errors.append("target window unavailable") }
        if !errors.isEmpty {
            log["guardFailureObservation"] = ["at":now(),"frontmostPID":Int(front.processIdentifier),"cursor":pointJSON(cursor),"cursorDistance":d,"errors":errors]
            throw fail("Guard failed: \(errors.joined(separator:"; "))")
        }
    }
    func wait(_ seconds: Double) throws {
        let until = ProcessInfo.processInfo.systemUptime + seconds
        repeat { try fastGuard(); Thread.sleep(forTimeInterval:0.01) } while ProcessInfo.processInfo.systemUptime < until
        try fastGuard()
    }
    func snapshot(_ label: String) throws -> Snapshot {
        try fastGuard()
        let cli = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/SwiftCUA.app/Contents/MacOS/cua")
        guard FileManager.default.isExecutableFile(atPath:cli.path) else { throw fail("cua unavailable: \(cli.path)") }
        // Temporary regular files avoid pipe backpressure with large AX JSON.
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("focusprobe-\(UUID().uuidString)")
        let out = base.appendingPathExtension("stdout"), err = base.appendingPathExtension("stderr")
        FileManager.default.createFile(atPath:out.path,contents:nil); FileManager.default.createFile(atPath:err.path,contents:nil)
        let oh = try FileHandle(forWritingTo:out), eh = try FileHandle(forWritingTo:err)
        // Only delete the exact UUID paths just created; never a directory/computed parent.
        defer { try? oh.close(); try? eh.close(); try? FileManager.default.removeItem(at:out); try? FileManager.default.removeItem(at:err) }
        let p = Process(); p.executableURL = cli; p.arguments = ["state","--app","com.tencent.xinWeChat","--no-screenshot","--json"]
        p.standardOutput = oh; p.standardError = eh
        let started = ProcessInfo.processInfo.systemUptime
        try p.run()
        do {
            while p.isRunning {
                try fastGuard()
                if ProcessInfo.processInfo.systemUptime-started > 30 { throw fail("cua snapshot timed out") }
                Thread.sleep(forTimeInterval:0.01)
            }
        } catch { if p.isRunning { p.terminate(); p.waitUntilExit() }; throw error }
        p.waitUntilExit(); try oh.synchronize(); try eh.synchronize()
        let data = try Data(contentsOf:out), stderr = String(data:try Data(contentsOf:err),encoding:.utf8) ?? ""
        var record: [String:Any] = ["label":label,"at":now(),"durationSeconds":ProcessInfo.processInfo.systemUptime-started,"exitStatus":Int(p.terminationStatus),"stderr":stderr,"rawStdout":String(data:data,encoding:.utf8) ?? ""]
        guard p.terminationStatus == 0 else { captures.append(record); throw fail("cua exited \(p.terminationStatus): \(stderr)") }
        let raw = try JSONSerialization.jsonObject(with:data) as? [String:Any] ?? [:]
        record["raw"] = raw
        do {
            let s = try Snapshot(raw); record["parsed"] = s.json
            captures.append(record); try save(); return s
        } catch { captures.append(record); throw error }
    }
    func validate(_ s: Snapshot, requireList: Bool = true) throws {
        guard s.frontPID != s.pid else { throw fail("WeChat is frontmost; no further events allowed") }
        if let b = baseline {
            guard s.frontPID == b.frontPID, s.pid == b.pid, s.windowID == b.windowID, s.bounds == b.bounds,
                  distance(s.cursor,b.cursor) < 2 else { throw fail("Snapshot guard failed: frontmost/target/cursor/bounds differ from baseline") }
        }
        if requireList {
            guard let l = s.list, l.width > 0, l.height > 0, s.bounds.contains(CGPoint(x:l.midX,y:l.midY)), !s.visibleRows.isEmpty else {
                throw fail("Observation precondition failed: session_list and visible session_item_* frames unavailable or invalid; no events allowed")
            }
        }
        try fastGuard()
    }
    func delta(_ a: Snapshot, _ b: Snapshot) -> [String:Any] {
        let before = a.visibleRows, after = b.visibleRows
        let common = Set(before.keys).intersection(after.keys).sorted()
        let ys = common.map { after[$0]!.minY-before[$0]!.minY }
        let sorted = ys.sorted(); let median: Any = sorted.isEmpty ? NSNull() : (sorted[(sorted.count-1)/2]+sorted[sorted.count/2])/2
        return ["commonVisibleRows":common.map { ["identifier":$0,"beforeY":before[$0]!.minY,"afterY":after[$0]!.minY,"deltaY":after[$0]!.minY-before[$0]!.minY] as [String:Any] },"commonCount":common.count,"medianDeltaY":median,"entered":Set(after.keys).subtracting(before.keys).sorted(),"left":Set(before.keys).subtracting(after.keys).sorted(),"observedMovement":ys.contains(where:{abs($0)>0.5}) || Set(before.keys) != Set(after.keys),"cursorDisplacement":distance(a.cursor,b.cursor),"frontmostBefore":Int(a.frontPID),"frontmostAfter":Int(b.frontPID),"frontmostAppBefore":a.frontApp,"frontmostAppAfter":b.frontApp,"cursorBefore":pointJSON(a.cursor),"cursorAfter":pointJSON(b.cursor),"isFocusedBefore":a.focused,"isFocusedAfter":b.focused]
    }
    func activate(_ s: Snapshot, subtype: Int16, trial: String) throws {
        // NSEvent.EventSubtype.applicationActivated is 1. Raw override is explicit in JSON.
        let kind: Int16 = subtype == 1 ? NSEvent.EventSubtype.applicationActivated.rawValue : subtype
        guard let n = NSEvent.otherEvent(with:.appKitDefined,location:.zero,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:Int(s.windowID),context:nil,subtype:kind,data1:0,data2:0), let cg = n.cgEvent else { throw fail("Cannot construct AppKit activation CGEvent") }
        try fastGuard()
        cg.postToPid(s.pid)
        posts.append(["trial":trial,"at":now(),"kind":"appKitDefined","subtype":Int(subtype),"pid":Int(s.pid),"windowID":Int(s.windowID),"cgType":Int(cg.type.rawValue)])
        try save(); try fastGuard()
    }
    func scroll(_ s: Snapshot, flip: Bool, trial: String) throws {
        guard let l = s.list, let e = CGEvent(scrollWheelEvent2Source:nil,units:.pixel,wheelCount:2,wheel1:-240,wheel2:0,wheel3:0) else { throw fail("Cannot construct scroll") }
        let global = CGPoint(x:l.midX,y:l.midY)
        var local = CGPoint(x:global.x-s.bounds.minX,y:global.y-s.bounds.minY)
        if flip { local.y = s.bounds.height-local.y }
        e.location = global
        e.setIntegerValueField(CGEventField(rawValue:91)!,value:Int64(s.windowID))
        e.setIntegerValueField(CGEventField(rawValue:92)!,value:Int64(s.windowID))
        if options.windowLocation { guard let setter = privateSetter else { throw fail("CGEventSetWindowLocation unavailable") }; setter(e,local) }
        try fastGuard(); e.postToPid(s.pid)
        posts.append(["trial":trial,"at":now(),"kind":"scroll","dy":240,"pid":Int(s.pid),"windowID":Int(s.windowID),"global":pointJSON(global),"local":pointJSON(local),"flipY":flip,"privateWindowLocation":options.windowLocation])
        try save(); try fastGuard()
    }
    @discardableResult func trial(_ name: String, subtype: Int16?, scrolling: Bool, flip: Bool) throws -> Bool {
        trials.append(["name":name,"status":"started","flipY":flip]); let index = trials.count-1
        do {
            let before = try snapshot("\(name).before"); try validate(before)
            if let subtype {
                try activate(before,subtype:subtype,trial:name)
                try wait(0.15)
                // Full snapshot after activation and before scroll, not merely a cached preflight.
                let mid = try snapshot("\(name).afterActivation"); try validate(mid)
                if scrolling { try scroll(mid,flip:flip,trial:name) }
            }
            try wait(0.35)
            let after = try snapshot("\(name).after"); try validate(after)
            let d = delta(before,after)
            trials[index]["status"] = "completed"; trials[index]["guardsPassed"] = true; trials[index]["delta"] = d
            print("\(name): common=\(d["commonCount"]!) medianΔY=\(d["medianDeltaY"]!) entered=\(d["entered"]!) left=\(d["left"]!) front=\(before.frontApp)(\(before.frontPID))->\(after.frontApp)(\(after.frontPID)) cursor=\(before.cursor)->\(after.cursor) Δ=\(d["cursorDisplacement"]!) isFocused=\(before.focused)->\(after.focused) guards=PASS")
            try save()
            let moved = d["observedMovement"] as? Bool ?? false
            if name == "T0" && moved { throw fail("T0 list was not stable; no event trials allowed") }
            return moved
        } catch { trials[index]["status"] = "stopped"; trials[index]["error"] = String(describing:error); try? save(); throw error }
    }
    func run() throws {
        let initial = try snapshot("initial")
        // Frontmost check takes precedence even when list AX data is absent.
        try validate(initial,requireList:false); baseline = initial; log["baseline"] = initial.json
        try validate(initial)
        if options.snapshotOnly { log["status"] = "snapshot_only"; try save(); return }
        if options.windowLocation {
            frameworkHandle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",RTLD_LAZY)
            guard let h = frameworkHandle, let sym = dlsym(h,"CGEventSetWindowLocation") else { throw fail("Cannot resolve CGEventSetWindowLocation; stop before any events") }
            privateSetter = unsafeBitCast(sym,to:SetWindowLocation.self)
        }
        _ = try trial("T0",subtype:nil,scrolling:false,flip:options.flipY)
        _ = try trial("T1",subtype:options.subtype,scrolling:false,flip:options.flipY)
        let moved = try trial("T2",subtype:options.subtype,scrolling:true,flip:options.flipY)
        if let subtype = options.t3Subtype, !moved {
            _ = try trial("T3",subtype:subtype,scrolling:true,flip:!options.flipY)
        } else { trials.append(["name":"T3","status":"skipped","reason":moved ? "T2 observed movement" : "No --t3-subtype requested"]) }
        log["status"] = "completed"; log["finishedAt"] = now(); try save()
    }
}

do {
    let probe = Probe(try Options())
    do { try probe.run(); print("JSON: \(probe.output.path)") }
    catch {
        probe.log["status"] = "stopped"; probe.log["error"] = String(describing:error); probe.log["finishedAt"] = now()
        for name in ["T0","T1","T2","T3"] where !probe.trials.contains(where:{$0["name"] as? String == name}) {
            probe.trials.append(["name":name,"status":"not_run","reason":"Run stopped before this trial; no measurement"])
        }
        try probe.save()
        fputs("STOP: \(error)\nPosted events: \(probe.posts.count)\nJSON: \(probe.output.path)\n",stderr)
        exit(2)
    }
} catch { fputs("ERROR: \(error)\n",stderr); exit(1) }
