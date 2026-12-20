import Foundation
import Combine
import CueATEM

/// Auto switching. Two ways to help the volunteer:
///
/// - **Suggest**: Churchfront Video lines up a shot on Next and gives the volunteer a few
///   seconds to take it. Not taken in time, it swaps in another. Taken, it lines up the next.
///   Meanwhile it gives the other cameras fresh shots, one at a time, so there's always one
///   ready that isn't the camera on Live. The volunteer sits back and takes the ones they like.
/// - **Auto**: the same, and it takes each shot itself (a fade) after a shot length picked
///   at random between the shortest and longest set.
///
/// Shots come from the people the Mac finds in each camera's picture (the same finder as
/// Track): a camera that sees someone is given a framing of them, close, waist or full,
/// a different size from what's on Live, and keeps following them. Saved shots and presets
/// are used to look elsewhere, and one found empty is skipped for a while. It never lines
/// up or takes a camera that can't see anyone right now, so it works with one person on
/// stage and never cuts to an empty shot.
///
/// The camera on Live is never sent anywhere new (one it's framing someone with keeps
/// following them). A camera the volunteer is tracking, or one tracking on its own, is
/// offered as it is. When the volunteer puts something on Next themselves, or moves the
/// camera on Next by hand, it's left there until the next take.
enum DirectorMode: String, CaseIterable, Identifiable {
    case off, suggest, auto
    var id: String { rawValue }
    var label: String { switch self { case .off: "Off"; case .suggest: "Suggest"; case .auto: "Auto" } }
}

struct DirectorSettings: Equatable {
    /// Suggest: how long a shot waits on Next before another is swapped in.
    var hold = 8.0
    /// Auto: each shot stays on Live between these, picked at random.
    var shortest = 7.0
    var longest = 15.0
    /// How long a camera takes to reach a shot and settle.
    var settle = 3.5
    /// Framing a person takes the tracker a little longer (pan, tilt and zoom to the size).
    var frameSettle = 4.5
    /// At least this long between starting two camera moves.
    var moveGap = 1.5
    /// A camera moved by hand is left alone this long.
    var handsOff = 15.0
    /// A saved shot or preset found empty is skipped this long.
    var emptyFor = 90.0
}

/// A camera as the director sees it on one tick.
struct DirectorCamera {
    let id: UUID
    let name: String
    let input: Int
    /// Where it can be sent: its saved shots, then its named presets.
    let items: [DeckItem]
    /// Following someone because the volunteer said so, or by its own tracking: left alone.
    let tracking: Bool
    /// When a person last moved it by hand.
    let movedByHand: Date?
    /// How many people the finder sees in its picture, and when that picture was. Nil when
    /// it can't tell (no picture).
    var people: Int? = nil
    var seenAt: Date? = nil
    /// The director can frame people with it (it has a picture and doesn't track on its own).
    var canFrame = false
}

/// A shot the director gives a camera: a saved one, or a framing of the people it sees.
enum DirectorShot: Equatable {
    case item(DeckItem)
    case frame(ShotSize)
    var key: String { switch self { case .item(let i): i.key; case .frame(let s): "frame:\(s.rawValue)" } }
    var name: String { switch self { case .item(let i): i.name; case .frame(let s): s.short } }
}

enum DirectorAction: Equatable {
    case preview(Int)
    case move(UUID, DeckItem)
    /// Frame the person nearest the middle at this size, and keep following them.
    case frame(UUID, ShotSize)
    /// Stop following (before sending the camera to a saved shot).
    case release(UUID)
    case take
}

/// The director's decisions, kept apart from the switcher and cameras so they can be tested.
struct DirectorBrain {
    var mode = DirectorMode.off
    var settings = DirectorSettings()
    var random: () -> Double = { Double.random(in: 0..<1) }

    /// What each camera holds now: the shot it was given (nil: as it is), when it's settled,
    /// and whether it has since been on Live (then it needs a fresh shot).
    struct Held { var shot: DirectorShot?; var readyAt: Date; var used = false
        var key: String? { shot?.key }; var item: DeckItem? { if case .item(let i)? = shot { return i }; return nil } }
    private(set) var held: [UUID: Held] = [:]
    /// The shot lined up on Next, and when it gets swapped (Suggest).
    private(set) var suggestion: (camera: UUID, deadline: Date)?
    /// Something the volunteer put on Next, or the Next camera they moved: left until the next take.
    private(set) var volunteerHold = false
    private(set) var liveSince = Date()
    private(set) var shotLength = 10.0
    private var lastProgram: Int?
    private var lastPreview: Int?
    private var programChangedAt = Date.distantPast
    private var ourPreview: (input: Int, at: Date)?
    private var nextMoveAt = Date.distantPast
    /// Shots recently on Live, newest last, so the same ones don't come round again at once.
    private var recent: [String] = []
    private var lastLiveCamera: UUID?
    /// Saved shots found empty (camera id + shot key), until when they're skipped.
    private var empty: [String: Date] = [:]
    /// Cameras the director is framing someone with (it started their tracking).
    private(set) var framing: Set<UUID> = []

    mutating func reset() {
        held = [:]; suggestion = nil; volunteerHold = false; lastProgram = nil; lastPreview = nil
        ourPreview = nil; nextMoveAt = .distantPast; recent = []; lastLiveCamera = nil; empty = [:]; framing = []
    }

    /// A shot's zoom, for variety between saved shots.
    private func zoom(_ shot: DirectorShot?) -> Int? { if case .item(.shot(let s))? = shot { return s.zoom }; return nil }
    private func size(_ shot: DirectorShot?) -> ShotSize? { if case .frame(let s)? = shot { return s }; return nil }

    /// Whether a camera can see someone in a picture taken after it settled.
    private func occupied(_ c: DirectorCamera, since: Date?) -> Bool {
        guard let n = c.people, n > 0, let seen = c.seenAt else { return false }
        return since.map { seen >= $0 } ?? true
    }

    mutating func tick(now: Date, cameras: [DirectorCamera], program: Int?, preview: Int?, inTransition: Bool) -> [DirectorAction] {
        guard mode != .off, let program else { return [] }
        var out: [DirectorAction] = []
        let live = cameras.first { $0.input == program }
        // The volunteer's own tracking (or the camera's) takes over from ours.
        framing = framing.filter { id in cameras.contains { $0.id == id && !$0.tracking } }

        // A take: start timing the new shot, and the shot that went Live is used up.
        if program != lastProgram {
            if lastProgram != nil { programChangedAt = now }
            lastProgram = program
            liveSince = now
            shotLength = settings.shortest + (settings.longest - settings.shortest) * random()
            volunteerHold = false
            suggestion = nil
            if let l = live {
                if var h = held[l.id] { h.used = true; held[l.id] = h; if let k = h.key { remember(k) } }
                lastLiveCamera = l.id
            }
        }
        // Next changed by someone else (not us, and not the switcher swapping after a take).
        if preview != lastPreview {
            if let o = ourPreview, now.timeIntervalSince(o.at) < 1, preview != o.input {
                // The switcher hasn't shown our change yet: not the volunteer.
            } else {
                let afterTake = now.timeIntervalSince(programChangedAt) < 1.5
                if lastPreview != nil, !afterTake { volunteerHold = true; suggestion = nil }
                lastPreview = preview
            }
        }
        guard !inTransition else { return [] }
        let next = cameras.first { $0.input == preview }
        // The volunteer moved the camera on Next by hand: it's theirs now.
        if let n = next, let m = n.movedByHand, let s = suggestion, s.camera == n.id,
           m > s.deadline.addingTimeInterval(-settings.hold - settings.frameSettle) {
            volunteerHold = true; suggestion = nil
            framing.remove(n.id)
        }

        func handsOff(_ c: DirectorCamera) -> Bool { c.movedByHand.map { now.timeIntervalSince($0) < settings.handsOff } ?? false }
        func ready(_ c: DirectorCamera) -> Bool {
            if c.tracking { return occupied(c, since: nil) }
            // Not given a shot yet: as it is, if it sees someone.
            guard let h = held[c.id] else { return occupied(c, since: nil) && c.id != lastLiveCamera }
            guard h.readyAt <= now, !h.used else { return false }
            return occupied(c, since: h.readyAt)
        }

        // A saved shot that turned out empty is skipped for a while, and the camera gets another.
        for c in cameras where !c.tracking {
            guard let h = held[c.id], !h.used, h.readyAt <= now, let seen = c.seenAt, seen >= h.readyAt,
                  (c.people ?? 0) == 0 else { continue }
            if let k = h.key, h.item != nil { empty["\(c.id)|\(k)"] = now.addingTimeInterval(settings.emptyFor) }
            if c.id != live?.id { held[c.id]?.used = true }
        }

        // Give one idle camera a fresh shot: not Live, not on Next, not the volunteer's, not
        // just moved by hand.
        if now >= nextMoveAt {
            for c in cameras where c.id != live?.id && c.id != next?.id && !c.tracking && !handsOff(c) {
                let h = held[c.id]
                guard h == nil || h!.used else { continue }
                guard let shot = pick(for: c, live: live, now: now) else {
                    // Nowhere to send it: offer it as it is, if it sees anyone.
                    held[c.id] = Held(shot: nil, readyAt: now)
                    continue
                }
                switch shot {
                case .frame(let size):
                    out.append(.frame(c.id, size))
                    framing.insert(c.id)
                    held[c.id] = Held(shot: shot, readyAt: now.addingTimeInterval(settings.frameSettle))
                case .item(let item):
                    if framing.contains(c.id) { out.append(.release(c.id)); framing.remove(c.id) }
                    out.append(.move(c.id, item))
                    held[c.id] = Held(shot: shot, readyAt: now.addingTimeInterval(settings.settle))
                }
                nextMoveAt = now.addingTimeInterval(settings.moveGap)
                break
            }
        }

        // Line up a shot on Next: only a camera that sees someone now.
        func candidates(excluding: Set<UUID>) -> [DirectorCamera] {
            let r = cameras.filter { !excluding.contains($0.id) && $0.id != live?.id && ready($0) }
            // Not straight back to the camera that was just Live, if there's another.
            let fresh = r.filter { $0.id != lastLiveCamera }
            return fresh.isEmpty ? r : fresh
        }
        func lineUp(_ c: DirectorCamera) {
            out.append(.preview(c.input))
            ourPreview = (c.input, now)
            lastPreview = c.input
            suggestion = (c.id, now.addingTimeInterval(settings.hold))
        }
        if !volunteerHold {
            let current = suggestion.flatMap { s in next?.id == s.camera ? s : nil }
            // The person walked out of the suggested shot: don't wait, swap it.
            let emptied = current != nil && next.map { !occupied($0, since: nil) } == true
            if current == nil {
                if let c = candidates(excluding: []).min(by: { a, b in rank(a) < rank(b) }) { lineUp(c) }
            } else if let s = current, let n = next, (mode == .suggest && now >= s.deadline) || emptied {
                // Not taken in time: swap in another, and give the one passed over a fresh shot.
                if let c = candidates(excluding: [n.id]).min(by: { a, b in rank(a) < rank(b) }) {
                    if var h = held[n.id] { h.used = true; held[n.id] = h }
                    lineUp(c)
                } else if !n.tracking, let shot = pick(for: n, live: live, now: now) {
                    // Nothing else is ready: re-frame the one on Next (it isn't on air).
                    switch shot {
                    case .frame(let size): out.append(.frame(n.id, size)); framing.insert(n.id)
                    case .item(let item):
                        if framing.contains(n.id) { out.append(.release(n.id)); framing.remove(n.id) }
                        out.append(.move(n.id, item))
                    }
                    let settle = size(shot) != nil ? settings.frameSettle : settings.settle
                    held[n.id] = Held(shot: shot, readyAt: now.addingTimeInterval(settle))
                    suggestion = (n.id, now.addingTimeInterval(settle + settings.hold))
                }
            }
        }

        // Auto: take Next once the shot on Live has had its time and Next is ready with
        // someone in it (or is the volunteer's pick).
        if mode == .auto, now.timeIntervalSince(liveSince) >= shotLength, let p = preview, p != program {
            let settled = volunteerHold || (next.map { ready($0) } ?? false)
            if settled { out.append(.take) }
        }
        return out
    }

    private mutating func remember(_ key: String) {
        recent.append(key)
        if recent.count > 4 { recent.removeFirst(recent.count - 4) }
    }

    /// Which ready camera to line up: the one held longest, a little shuffled.
    private func rank(_ c: DirectorCamera) -> Double {
        let at = held[c.id]?.readyAt.timeIntervalSinceReferenceDate ?? 0
        return at + random() * 2
    }

    /// A fresh shot for a camera. One that sees someone now mostly frames them, at a size
    /// other than Live's (and other than its own last one). Otherwise a saved shot not found
    /// empty lately, not what it holds, not recently Live, and preferably a different width
    /// from Live's.
    private func pick(for c: DirectorCamera, live: DirectorCamera?, now: Date) -> DirectorShot? {
        let holding = held[c.id]?.shot
        let liveShot = live.flatMap { held[$0.id]?.shot }
        let seesSomeone = (c.people ?? 0) > 0 && c.seenAt.map { now.timeIntervalSince($0) < 3 } == true
        let savedOK = c.items.filter { (empty["\(c.id)|\($0.key)"] ?? .distantPast) < now }
        if c.canFrame, seesSomeone, savedOK.isEmpty || random() < 0.75 {
            var sizes = ShotSize.allCases.filter { $0 != size(liveShot) && $0 != size(holding) }
            if sizes.isEmpty { sizes = ShotSize.allCases.filter { $0 != size(liveShot) } }
            return sizes.isEmpty ? nil : .frame(sizes[min(sizes.count - 1, Int(random() * Double(sizes.count)))])
        }
        var options = savedOK.filter { $0.key != holding?.key && !recent.contains($0.key) }
        if options.isEmpty { options = savedOK.filter { $0.key != holding?.key } }
        if options.isEmpty, c.canFrame, seesSomeone {
            let sizes = ShotSize.allCases.filter { $0 != size(liveShot) }
            return sizes.first.map { .frame($0) }
        }
        guard !options.isEmpty else { return nil }
        let liveZoom = zoom(liveShot)
        func score(_ i: DeckItem) -> Double {
            var s = random()
            if let lz = liveZoom, let z = zoom(.item(i)), abs(Double(z - lz)) > 0.3 * Double(max(1, max(z, lz))) { s += 0.6 }
            return s
        }
        return options.max { score($0) < score($1) }.map { .item($0) }
    }
}

/// Counts the people in each camera's picture, about once a second each, with the same
/// finder as Track (Apple's Vision), off the main thread.
final class PeopleWatch {
    private(set) var counts: [UUID: (people: Int, at: Date)] = [:]
    private var busy = false
    private var turn = 0
    private var held: [UUID: CameraPicture] = [:]
    private let queue = DispatchQueue(label: "people-watch", qos: .userInitiated)

    /// Looks at the next camera in turn. Call a few times a second.
    func look(_ cameras: [PTZCamera]) {
        // Keep each picture coming while watching.
        for c in cameras where held[c.id] == nil {
            if let p = CameraPicture.of(c) { p.retain(); held[c.id] = p }
        }
        guard !busy, !cameras.isEmpty else { return }
        turn = (turn + 1) % cameras.count
        let c = cameras[turn]
        guard let img = held[c.id]?.liveImage else { counts[c.id] = nil; return }
        busy = true
        let taken = Date()
        queue.async { [weak self] in
            let n = AutoTracker.detect(img).count
            DispatchQueue.main.async {
                self?.counts[c.id] = (n, taken)
                self?.busy = false
            }
        }
    }

    func stop() {
        for p in held.values { p.release() }
        held = [:]
        counts = [:]
    }
}

/// Runs the director against the switcher and cameras.
final class AutoSwitch: ObservableObject {
    static let shared = AutoSwitch()

    @Published var mode = DirectorMode.off { didSet { modeChanged(oldValue) } }
    @Published var settings: DirectorSettings { didSet { save() } }
    /// What it's doing, for the Operate view.
    @Published private(set) var note = ""
    /// Suggest: when the shot on Next gets swapped. Auto: when it gets taken.
    @Published private(set) var due: Date?

    private var brain = DirectorBrain()
    private let people = PeopleWatch()
    private var timer: Timer?
    private var movedByHand: [UUID: Date] = [:]
    private var booth: Booth { Booth.shared }

    private init() {
        let d = UserDefaults.standard
        var s = DirectorSettings()
        if d.object(forKey: "autoHold") != nil { s.hold = d.double(forKey: "autoHold") }
        if d.object(forKey: "autoShortest") != nil { s.shortest = d.double(forKey: "autoShortest") }
        if d.object(forKey: "autoLongest") != nil { s.longest = d.double(forKey: "autoLongest") }
        settings = s
    }

    private func save() {
        let d = UserDefaults.standard
        d.set(settings.hold, forKey: "autoHold"); d.set(settings.shortest, forKey: "autoShortest"); d.set(settings.longest, forKey: "autoLongest")
        brain.settings = settings
    }

    /// Hooks into the camera controls (after the tracker's), to know when a person moves one.
    func attach() {
        let earlier = booth.ptz.onManualMove
        booth.ptz.onManualMove = { [weak self] id in
            earlier?(id)
            self?.movedByHand[id] = Date()
        }
    }

    private func modeChanged(_ old: DirectorMode) {
        guard mode != old else { return }
        brain.mode = mode
        brain.settings = settings
        if old == .off { brain.reset() }
        if mode == .off {
            timer?.invalidate(); timer = nil
            note = ""; due = nil
            people.stop()
            // Let go of the people it was framing (the volunteer's own tracking stays).
            for id in brain.framing { AutoTracker.shared.stop(id) }
        } else if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
            tick()
        }
    }

    private func tick() {
        let atem = booth.atem, ptz = booth.ptz, me = booth.me
        let s = atem.state
        let onSwitcher = ptz.cameras.filter { !$0.host.isEmpty && $0.atemInput != nil }
        people.look(onSwitcher)
        let cams: [DirectorCamera] = onSwitcher.compactMap { c in
            guard let input = c.atemInput else { return nil }
            let n = people.counts[c.id]
            // Following someone because the volunteer (or the camera itself) is, not because we are.
            let theirs = AutoTracker.shared.isTracking(c.id) && !brain.framing.contains(c.id)
            return DirectorCamera(id: c.id, name: c.name, input: input,
                                  items: ShotDeckState.shared.items(c, ptz),
                                  tracking: theirs,
                                  movedByHand: movedByHand[c.id],
                                  people: n?.people, seenAt: n?.at,
                                  canFrame: !c.ownTracking && !c.trackingOff && CameraPicture.of(c) != nil)
        }
        let actions = brain.tick(now: Date(), cameras: cams, program: s.program[me], preview: s.preview[me],
                                 inTransition: s.inTransition[me] ?? false)
        for a in actions {
            switch a {
            case .preview(let input): atem.setPreview(input, me: me)
            case .take: atem.auto(me: me)
            case .move(let id, let item):
                switch item {
                case .shot(let shot): ptz.autoGo(to: shot, camera: id)
                case .preset(let n, _): ptz.autoRecall(n, camera: id)
                }
                ShotDeckState.shared.lastUsed[id] = item.key
            case .frame(let id, let size):
                guard let c = ptz.cameras.first(where: { $0.id == id }) else { continue }
                if AutoTracker.shared.sessions[id] != nil { AutoTracker.shared.setSize(id, size) }
                else { AutoTracker.shared.start(c, size: size) }
            case .release(let id):
                AutoTracker.shared.stop(id)
            }
        }
        describe(cams, program: s.program[me], preview: s.preview[me])
    }

    private func describe(_ cams: [DirectorCamera], program: Int?, preview: Int?) {
        let next = cams.first { $0.input == preview }
        let shot = next.flatMap { brain.held[$0.id]?.shot?.name }
        let what = next.map { c in shot.map { "\(c.name): \($0)" } ?? c.name }
        if brain.volunteerHold {
            due = mode == .auto ? brain.liveSince.addingTimeInterval(brain.shotLength) : nil
            note = mode == .auto ? "Taking your pick on Next" : "Leaving your pick on Next until you take it"
        } else if let s = brain.suggestion, let what {
            if mode == .suggest {
                due = s.deadline
                note = "Suggesting \(what)"
            } else {
                due = brain.liveSince.addingTimeInterval(brain.shotLength)
                note = "Next up: \(what)"
            }
        } else {
            due = nil
            note = cams.count < 2 ? "Auto switching needs at least two cameras on the switcher." : "Lining up a shot…"
        }
    }
}
