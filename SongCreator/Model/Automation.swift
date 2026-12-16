import Foundation

struct AutoPoint: Codable, Equatable, Identifiable {
    var id = UUID()
    var time: Double
    var value: Double

    init(time: Double, value: Double) {
        self.time = time
        self.value = value
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        time = try c.decode(Double.self, forKey: .time)
        value = try c.decode(Double.self, forKey: .value)
    }
}

/// A setting that automation can move. Track lanes use the track settings (and `.volume` is the track's fader);
/// the Master row uses `.volume` for the master fader, `.limiterOn`, and the buses' returns and mutes. Any
/// plugin parameter on either is `.plugin(slot, address)`, with the value in the parameter's own units.
enum AutoTarget: Hashable {
    case volume, pan, mute, solo
    case eqOn, hpfOn, lowGain, midGain, midFreq, highGain
    case compOn, compThreshold, compMakeup
    /// A track's send to a bus.
    case send(UUID)
    case limiterOn
    case busReturn(UUID), busMute(UUID)
    case plugin(UUID, UInt64)

    /// Switches jump from one point's value to the next instead of sliding (value 1 is on).
    var isSwitch: Bool {
        switch self {
        case .mute, .solo, .eqOn, .hpfOn, .compOn, .limiterOn, .busMute: return true
        default: return false
        }
    }

    var key: String {
        switch self {
        case .volume: return "volume"
        case .pan: return "pan"
        case .mute: return "mute"
        case .solo: return "solo"
        case .eqOn: return "eqOn"
        case .hpfOn: return "hpfOn"
        case .lowGain: return "lowGain"
        case .midGain: return "midGain"
        case .midFreq: return "midFreq"
        case .highGain: return "highGain"
        case .compOn: return "compOn"
        case .compThreshold: return "compThreshold"
        case .compMakeup: return "compMakeup"
        case .limiterOn: return "limiterOn"
        case .send(let id): return "send:\(id.uuidString)"
        case .busReturn(let id): return "busReturn:\(id.uuidString)"
        case .busMute(let id): return "busMute:\(id.uuidString)"
        case .plugin(let id, let address): return "plugin:\(id.uuidString):\(address)"
        }
    }

    init?(key: String) {
        let parts = key.split(separator: ":").map(String.init)
        switch parts.first {
        case "send": guard parts.count == 2, let id = UUID(uuidString: parts[1]) else { return nil }; self = .send(id)
        case "busReturn": guard parts.count == 2, let id = UUID(uuidString: parts[1]) else { return nil }; self = .busReturn(id)
        case "busMute": guard parts.count == 2, let id = UUID(uuidString: parts[1]) else { return nil }; self = .busMute(id)
        case "plugin":
            guard parts.count == 3, let id = UUID(uuidString: parts[1]), let address = UInt64(parts[2]) else { return nil }
            self = .plugin(id, address)
        default:
            let simple: [AutoTarget] = [.volume, .pan, .mute, .solo, .eqOn, .hpfOn, .lowGain, .midGain, .midFreq,
                                        .highGain, .compOn, .compThreshold, .compMakeup, .limiterOn]
            guard let t = simple.first(where: { $0.key == key }) else { return nil }
            self = t
        }
    }

    /// The plugin slot this target belongs to, if it's a plugin parameter.
    var pluginSlot: UUID? { if case .plugin(let id, _) = self { return id } else { return nil } }

    /// The bus this target refers to, if any.
    var bus: UUID? {
        switch self {
        case .send(let id), .busReturn(let id), .busMute(let id): return id
        default: return nil
        }
    }
}

extension AutoTarget: Codable, CodingKeyRepresentable, Identifiable {
    var id: String { key }

    init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        guard let t = AutoTarget(key: s) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown automation \(s)"))
        }
        self = t
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(key)
    }

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    var codingKey: CodingKey { Key(stringValue: key) }
    init?<T: CodingKey>(codingKey: T) { self.init(key: codingKey.stringValue) }
}

/// What a track's (or the Master row's) automation does during playback.
enum AutoMode: String, Codable {
    /// The curves are ignored: the mixer settings play as they are.
    case off
    /// The curves play.
    case read
    /// The curves play, and any setting moved during playback is recorded from that moment until playback
    /// stops (its last value holds until then), replacing what the curve had there.
    case write
}

/// The automation on a track or on the master: a curve per setting, and which lanes are on show.
struct Automation: Codable, Equatable {
    var curves: [AutoTarget: [AutoPoint]] = [:]
    var mode = AutoMode.read
    /// Follow the curves during playback (Read or Write).
    var read: Bool {
        get { mode != .off }
        set { mode = newValue ? (mode == .off ? .read : mode) : .off }
    }
    var writing: Bool { mode == .write }
    var show = false
    /// The lanes shown, top to bottom.
    var lanes: [AutoTarget] = [.volume]

    func points(_ target: AutoTarget) -> [AutoPoint] { curves[target] ?? [] }

    /// Store a curve, or drop it when it's empty.
    mutating func set(_ target: AutoTarget, _ points: [AutoPoint]) {
        curves[target] = points.isEmpty ? nil : points.sorted { $0.time < $1.time }
    }

    var isEmpty: Bool { curves.values.allSatisfy(\.isEmpty) }
    var isActive: Bool { read && !isEmpty }

    /// The automated value of `target` at time t, or nil when it isn't automated (or read is off).
    func value(_ target: AutoTarget, at t: Double, step: Bool? = nil) -> Double? {
        guard read, let pts = curves[target], !pts.isEmpty else { return nil }
        return Automation.evaluate(pts, at: t, step: step ?? target.isSwitch)
    }

    /// A curve at time t: straight lines between points, or holding each point's value until the next one
    /// when `step` (switches and stepped plugin settings). Nil if the curve is empty.
    static func evaluate(_ points: [AutoPoint], at t: Double, step: Bool = false) -> Double? {
        guard let first = points.first else { return nil }
        if t <= first.time { return first.value }
        for (a, b) in zip(points, points.dropFirst()) where t < b.time {
            if step { return a.value }
            let f = (t - a.time) / max(1e-9, b.time - a.time)
            return a.value + (b.value - a.value) * f
        }
        return points.last!.value
    }

    /// Drop curves and lanes whose setting no longer exists.
    mutating func prune(keeping valid: (AutoTarget) -> Bool) {
        curves = curves.filter { valid($0.key) }
        lanes = lanes.filter(valid)
        if lanes.isEmpty { lanes = [.volume] }
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Automation()
        // A setting this version doesn't know is skipped rather than failing the whole song.
        let raw = try c.decodeIfPresent([String: [AutoPoint]].self, forKey: .curves) ?? [:]
        curves = Dictionary(uniqueKeysWithValues: raw.compactMap { k, v in AutoTarget(key: k).map { ($0, v) } })
        if let m = try c.decodeIfPresent(AutoMode.self, forKey: .mode) {
            mode = m
        } else {
            mode = try c.decodeIfPresent(Bool.self, forKey: .read) ?? true ? .read : .off
        }
        show = try c.decodeIfPresent(Bool.self, forKey: .show) ?? d.show
        let laneKeys = try c.decodeIfPresent([String].self, forKey: .lanes) ?? []
        lanes = laneKeys.compactMap(AutoTarget.init(key:))
        if lanes.isEmpty { lanes = d.lanes }
    }

    private enum CodingKeys: String, CodingKey { case curves, mode, read, show, lanes }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(Dictionary(uniqueKeysWithValues: curves.map { ($0.key.key, $0.value) }), forKey: .curves)
        try c.encode(mode, forKey: .mode)
        try c.encode(show, forKey: .show)
        try c.encode(lanes, forKey: .lanes)
    }
}

extension Track {
    /// What the track's settings are at time t, with automation applied.
    struct Live {
        var strip: ChannelStrip
        var mute: Bool
        var solo: Bool
    }

    func live(at t: Double) -> Live {
        var s = strip
        var mute = self.mute, solo = self.solo
        guard auto.isActive else { return Live(strip: s, mute: mute, solo: solo) }
        let a = auto
        func on(_ target: AutoTarget, _ current: Bool) -> Bool { a.value(target, at: t).map { $0 >= 0.5 } ?? current }
        s.volumeDB = a.value(.volume, at: t) ?? s.volumeDB
        s.pan = a.value(.pan, at: t) ?? s.pan
        s.eqOn = on(.eqOn, s.eqOn)
        s.hpfOn = on(.hpfOn, s.hpfOn)
        s.lowGain = a.value(.lowGain, at: t) ?? s.lowGain
        s.midGain = a.value(.midGain, at: t) ?? s.midGain
        s.midFreq = a.value(.midFreq, at: t) ?? s.midFreq
        s.highGain = a.value(.highGain, at: t) ?? s.highGain
        s.compOn = on(.compOn, s.compOn)
        s.compThreshold = a.value(.compThreshold, at: t) ?? s.compThreshold
        s.compMakeup = a.value(.compMakeup, at: t) ?? s.compMakeup
        for case .send(let bus) in a.curves.keys {
            if let v = a.value(.send(bus), at: t) { s.sends[bus] = max(0, min(1, v)) }
        }
        mute = on(.mute, mute)
        solo = on(.solo, solo)
        return Live(strip: s, mute: mute, solo: solo)
    }

    /// The plugins whose parameters this track's lanes can move.
    var automatablePlugins: [PluginSlot] { (instrument.map { [$0] } ?? []) + inserts }
}

extension Song {
    /// The master and the buses at time t, with the Master row's automation applied.
    struct LiveMaster {
        var volumeDB: Double
        var limiterOn: Bool
        var busReturnDB: [UUID: Double]
        var busMute: [UUID: Bool]
    }

    func liveMaster(at t: Double) -> LiveMaster {
        let a = master.auto
        var m = LiveMaster(volumeDB: a.value(.volume, at: t) ?? master.volumeDB,
                           limiterOn: a.value(.limiterOn, at: t).map { $0 >= 0.5 } ?? master.limiterOn,
                           busReturnDB: [:], busMute: [:])
        for bus in buses {
            m.busReturnDB[bus.id] = a.value(.busReturn(bus.id), at: t) ?? bus.returnDB
            m.busMute[bus.id] = a.value(.busMute(bus.id), at: t).map { $0 >= 0.5 } ?? bus.mute
        }
        return m
    }

    /// Whether playback has to follow automation: something to play, or something being written.
    var hasAutomation: Bool {
        master.auto.isActive || master.auto.writing || tracks.contains { $0.auto.isActive || $0.auto.writing }
    }

    /// Whether anything is in Write mode.
    var isWritingAutomation: Bool { master.auto.writing || tracks.contains { $0.auto.writing } }

    func automation(_ owner: UUID) -> Automation {
        owner == Song.masterID ? master.auto : tracks.first { $0.id == owner }?.auto ?? Automation()
    }

    /// The built-in settings a lane can move, in menu order (plugin parameters come on top of these).
    func automationTargets(_ owner: UUID) -> [AutoTarget] {
        if owner == Song.masterID {
            return [.volume, .limiterOn] + buses.flatMap { [AutoTarget.busReturn($0.id), .busMute($0.id)] }
        }
        return [.volume, .pan, .mute, .solo, .eqOn, .hpfOn, .lowGain, .midGain, .midFreq, .highGain,
                .compOn, .compThreshold, .compMakeup] + buses.map { .send($0.id) }
    }

    /// A built-in setting's value without automation (what the mixer holds), or nil for a plugin parameter or
    /// a setting that doesn't exist.
    func staticValue(_ owner: UUID, _ target: AutoTarget) -> Double? {
        func b(_ v: Bool) -> Double { v ? 1 : 0 }
        if owner == Song.masterID {
            switch target {
            case .volume: return master.volumeDB
            case .limiterOn: return b(master.limiterOn)
            case .busReturn(let id): return buses.first { $0.id == id }?.returnDB
            case .busMute(let id): return buses.first { $0.id == id }.map { b($0.mute) }
            default: return nil
            }
        }
        guard let t = tracks.first(where: { $0.id == owner }) else { return nil }
        let s = t.strip
        switch target {
        case .volume: return s.volumeDB
        case .pan: return s.pan
        case .mute: return b(t.mute)
        case .solo: return b(t.solo)
        case .eqOn: return b(s.eqOn)
        case .hpfOn: return b(s.hpfOn)
        case .lowGain: return s.lowGain
        case .midGain: return s.midGain
        case .midFreq: return s.midFreq
        case .highGain: return s.highGain
        case .compOn: return b(s.compOn)
        case .compThreshold: return s.compThreshold
        case .compMakeup: return s.compMakeup
        case .send(let id): return s.sends[id] ?? 0
        default: return nil
        }
    }

    /// Set a built-in setting's value without automation.
    mutating func setStatic(_ owner: UUID, _ target: AutoTarget, _ v: Double) {
        let on = v >= 0.5
        if owner == Song.masterID {
            switch target {
            case .volume: master.volumeDB = v
            case .limiterOn: master.limiterOn = on
            case .busReturn(let id): if let i = busIndex(id) { buses[i].returnDB = v }
            case .busMute(let id): if let i = busIndex(id) { buses[i].mute = on }
            default: break
            }
            return
        }
        guard let i = trackIndex(owner) else { return }
        switch target {
        case .volume: tracks[i].strip.volumeDB = v
        case .pan: tracks[i].strip.pan = v
        case .mute: tracks[i].mute = on
        case .solo: tracks[i].solo = on
        case .eqOn: tracks[i].strip.eqOn = on
        case .hpfOn: tracks[i].strip.hpfOn = on
        case .lowGain: tracks[i].strip.lowGain = v
        case .midGain: tracks[i].strip.midGain = v
        case .midFreq: tracks[i].strip.midFreq = v
        case .highGain: tracks[i].strip.highGain = v
        case .compOn: tracks[i].strip.compOn = on
        case .compThreshold: tracks[i].strip.compThreshold = v
        case .compMakeup: tracks[i].strip.compMakeup = v
        case .send(let id): tracks[i].strip.sends[id] = v > 0 ? v : nil
        default: break
        }
    }

    /// What a built-in setting is at time t, automation included.
    func liveValue(_ owner: UUID, _ target: AutoTarget, at t: Double) -> Double? {
        automation(owner).value(target, at: t) ?? staticValue(owner, target)
    }

    /// The track or Master row whose lanes automate a plugin slot (bus plugins belong to the Master row).
    func automationOwner(ofSlot slot: UUID) -> UUID? {
        if let t = tracks.first(where: { $0.automatablePlugins.contains { $0.id == slot } }) { return t.id }
        if (master.inserts + buses.flatMap(\.inserts)).contains(where: { $0.id == slot }) { return Song.masterID }
        return nil
    }

    /// Every automated plugin parameter that should follow its curve: (slot, address, points).
    var pluginCurves: [(slot: UUID, address: UInt64, points: [AutoPoint])] {
        var out: [(UUID, UInt64, [AutoPoint])] = []
        for a in tracks.map(\.auto) + [master.auto] where a.read {
            for (target, pts) in a.curves where !pts.isEmpty {
                if case .plugin(let slot, let address) = target { out.append((slot, address, pts)) }
            }
        }
        return out
    }

    /// Change the automation of a track, or of the Master row for Song.masterID.
    mutating func updateAutomation(_ owner: UUID, _ change: (inout Automation) -> Void) {
        if owner == Song.masterID {
            change(&master.auto)
        } else if let i = trackIndex(owner) {
            change(&tracks[i].auto)
        }
    }

    /// Forget automation for buses and plugins that have been removed.
    mutating func pruneAutomation() {
        let busIDs = Set(buses.map(\.id))
        let masterSlots = Set((master.inserts + buses.flatMap(\.inserts)).map(\.id))
        master.auto.prune { t in
            if let b = t.bus { return busIDs.contains(b) }
            if let slot = t.pluginSlot { return masterSlots.contains(slot) }
            return [.volume, .limiterOn].contains(t)
        }
        for i in tracks.indices {
            let slots = Set(tracks[i].automatablePlugins.map(\.id))
            tracks[i].auto.prune { t in
                if let b = t.bus { return busIDs.contains(b) && { if case .send = t { return true } else { return false } }() }
                if let slot = t.pluginSlot { return slots.contains(slot) }
                return t != .limiterOn
            }
        }
    }
}

/// Records setting moves into curves while playing in Write mode. A setting is written from the moment it's
/// moved until its pass ends (playback stops, jumps or loops), holding its last value in between; after that
/// the curve it had before carries on, and its mixer setting goes back to where it was.
struct AutomationWriter {
    struct Key: Hashable {
        var owner: UUID
        var target: AutoTarget
    }

    struct Pass {
        var start: Double
        /// The time of the last point written.
        var last: Double
        var value: Double
        /// The curve before this pass.
        var original: [AutoPoint]
        /// The mixer setting before this pass (nil for plugin parameters, which keep where they were left).
        var originalStatic: Double?
        var step: Bool
    }

    private(set) var passes: [Key: Pass] = [:]
    var isEmpty: Bool { passes.isEmpty }

    /// A drag's points are kept at least this far apart, so a fader move doesn't leave hundreds of them.
    static let spacing = 0.03
    /// The written part starts and ends with a jump this short from (and back to) the curve around it.
    static let edge = 0.005

    /// Write `value` for a setting at song time `t`. `before` is the setting's mixer value just before the move.
    mutating func record(_ owner: UUID, _ target: AutoTarget, _ value: Double, at t: Double, before: Double?,
                         step: Bool? = nil, in song: inout Song) {
        let key = Key(owner: owner, target: target)
        if let pass = passes[key], t < pass.last - 0.001 {
            // Playback went back (a loop): that pass is over and this move starts a new one.
            finish(at: pass.last, in: &song) { $0 == key }
        }
        var pts = song.automation(owner).points(target)
        if var pass = passes[key] {
            pts.removeAll { $0.time > t }
            // Move the newest point while it's still close to the one before it; otherwise add one.
            let n = pts.count
            if !pass.step, n >= 2, pts[n - 1].time >= pass.start, pts[n - 2].time >= pass.start,
               t - pts[n - 2].time < AutomationWriter.spacing {
                pts[n - 1] = AutoPoint(time: t, value: value)
            } else if n >= 1, abs(pts[n - 1].time - t) < 0.0005 {
                pts[n - 1].value = value
            } else {
                // After a still moment the value held until now, then moved: keep the hold flat.
                if !pass.step, let last = pts.last, t - last.time > AutomationWriter.spacing, last.value != value {
                    pts.append(AutoPoint(time: t - AutomationWriter.edge, value: pass.value))
                }
                pts.append(AutoPoint(time: t, value: value))
            }
            pass.last = t
            pass.value = value
            passes[key] = pass
        } else {
            let isStep = step ?? target.isSwitch
            let anchor = t - AutomationWriter.edge
            let prior = Automation.evaluate(pts, at: anchor, step: isStep) ?? before ?? value
            var kept = pts.filter { $0.time < anchor }
            if anchor > 0 { kept.append(AutoPoint(time: anchor, value: prior)) }
            kept.append(AutoPoint(time: t, value: value))
            pts = kept
            passes[key] = Pass(start: anchor, last: t, value: value, original: song.automation(owner).points(target),
                               originalStatic: before, step: isStep)
        }
        song.updateAutomation(owner) { $0.set(target, pts) }
    }

    /// End the passes (all, or those matching `which`) at song time `t`: the last value holds until `t`, then
    /// the curve from before carries on.
    mutating func finish(at t: Double, in song: inout Song, where which: (Key) -> Bool = { _ in true }) {
        for (key, pass) in passes where which(key) {
            passes[key] = nil
            var pts = song.automation(key.owner).points(key.target)
            let end = max(t, pass.last)
            pts.removeAll { $0.time > end }
            if end > pass.last + 0.0005 { pts.append(AutoPoint(time: end, value: pass.value)) }
            let resume = end + AutomationWriter.edge
            let after = Automation.evaluate(pass.original, at: resume, step: pass.step) ?? pass.originalStatic ?? pass.value
            if after != pass.value { pts.append(AutoPoint(time: resume, value: after)) }
            pts += pass.original.filter { $0.time > resume }
            song.updateAutomation(key.owner) { $0.set(key.target, pts) }
            if let s = pass.originalStatic { song.setStatic(key.owner, key.target, s) }
        }
    }
}
