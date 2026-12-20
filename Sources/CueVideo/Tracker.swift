import Foundation
import Combine
import Vision
import CueATEM

/// The three follow shots a broadcast camera operator works with, and how each is framed.
///
/// Framing follows standard broadcast practice:
/// - Eyes sit on or near the upper third line, with modest headroom (more room above the
///   head on wide shots, less on close ones), never the head in the middle of the frame.
/// - Frame edges cut between joints, not at them: a shoulders-up shot ends at mid-chest,
///   a waist-up shot just below the waist, a full-length shot leaves a little room under
///   the feet. Never at the neck, elbows, knees or ankles.
/// - Lead room (looking or walking room): a person facing or moving to one side gets more
///   space on that side, so they aren't walking into the edge of the frame.
/// - The camera doesn't chase every small move. It lets the person move a little inside the
///   frame, eases into and out of each move, and settles rather than hunting.
/// - Shot size stays consistent as people walk nearer or farther, with slow zooms.
///
/// Sizes are measured by the head: the drop from the eyes to the shoulders as a share of the
/// frame height. That stays visible in every shot size, and grows as the shot gets tighter.
enum ShotSize: String, CaseIterable, Identifiable {
    case shoulders, waist, full
    var id: String { rawValue }

    var name: String {
        switch self {
        case .shoulders: return "Shoulders up"
        case .waist: return "Waist up"
        case .full: return "Full length"
        }
    }
    var short: String {
        switch self { case .shoulders: return "Close"; case .waist: return "Waist"; case .full: return "Full" }
    }

    /// The built-in rule for this size. The setup file's "framing" can change any part of it
    /// while CueVideo runs (Setup, the config file, or Claude's set_framing).
    var standard: FramingRule {
        switch self {
        case .shoulders: return FramingRule(eyeLine: 0.29, scale: 0.36, leadRoom: 0.09, deadX: 0.08, deadY: 0.05)
        case .waist: return FramingRule(eyeLine: 0.29, scale: 0.21, leadRoom: 0.11, deadX: 0.07, deadY: 0.05)
        case .full: return FramingRule(eyeLine: 0.12, scale: 0.097, leadRoom: 0.13, deadX: 0.06, deadY: 0.04)
        }
    }
    /// The rule in use now: the standard with any changes from the setup file.
    var rule: FramingRule { standard.merged(Booth.shared.store.config.framing[rawValue]) }

    /// Where the eyes sit, down from the top of the frame (0 to 1).
    var eyeLine: Double { rule.eyeLine ?? 0.3 }
    /// Eyes to shoulders as a share of frame height, the standard for this size.
    var scale: Double { rule.scale ?? 0.2 }
    /// How far off center a person facing or walking one way sits, giving lead room.
    var leadRoom: Double { rule.leadRoom ?? 0.1 }
    /// How far they can drift across or up and down before the camera moves.
    var deadX: Double { rule.deadX ?? 0.07 }
    var deadY: Double { rule.deadY ?? 0.08 }

    /// The size a framing is closest to, from its head scale and what's in shot.
    static func classify(scale: Double?, anklesInShot: Bool, hipsInShot: Bool) -> ShotSize? {
        if let s = scale {
            if s < 0.145 { return .full }      // between the full and waist standards
            if s < 0.275 { return anklesInShot ? .full : .waist }
            return hipsInShot ? .waist : .shoulders
        }
        if anklesInShot { return .full }
        return hipsInShot ? .waist : nil
    }
}

/// One person found in a frame. Coordinates are normalized with the origin top left.
struct TrackedPerson {
    /// Everything of them in view, arms and legs included (for the outline and their look).
    var box: CGRect
    /// Head and torso only: where they are, however their arms move.
    var core: CGRect
    /// Between the eyes (or the nose, or the ears).
    var eye: CGPoint
    /// Eyes to shoulders, as a share of frame height. Nil when the body landmarks aren't clear.
    var scale: Double?
    var hipsInShot = false
    var anklesInShot = false
    /// -1 facing left in the picture, 1 facing right, 0 toward the camera or unclear.
    var facing = 0
    /// Shoulder to shoulder against the eyes-to-shoulders drop, both in frame heights. Narrower
    /// than usual for them means the whole body has turned, not just the head.
    var shoulderSpan: Double?
    /// What they look like, for telling people apart. Nil when they're too small to tell.
    var appearance: Appearance?
    /// Found by outline alone, with no landmarks: the eye point is a guess from the outline.
    var outline = false

    var size: ShotSize? { ShotSize.classify(scale: scale, anklesInShot: anklesInShot, hipsInShot: hipsInShot) }
}

/// Auto tracking: a camera follows one person around the stage.
///
/// It watches the same preview picture the volunteer sees (CameraPicture), finds people and their
/// body landmarks in each frame with Apple's Vision framework, keeps hold of the one it was
/// told to follow, works out whether the shot is shoulders up, waist up or full length, and
/// pans, tilts and (gently) zooms to frame them the way a broadcast operator would (see
/// ShotSize). Any manual move of that camera (joystick, shot, preset, home) ends tracking at
/// once. Zooming by hand keeps tracking going and makes that zoom the size to hold.
final class AutoTracker: ObservableObject {
    static let shared = AutoTracker()

    enum Phase: String { case starting, following, searching, lost }

    struct Session {
        let camera: UUID
        var phase: Phase = .starting
        var target: TrackedPerson?
        /// The shot it's framing to, and the head scale to hold (the standard for the size,
        /// or whatever the volunteer zoomed to).
        var size: ShotSize = .waist
        var holdScale: Double?
        /// What the person asked for; nil means work it out from the shot when tracking starts.
        var asked: ShotSize?
        /// What the picture is right now.
        var seen: ShotSize?
        var pick: CGPoint?
        var people: [TrackedPerson] = []
        var eye: CGPoint?          // smoothed
        var scale: Double?         // smoothed
        var lead = 0.0             // smoothed lead-room offset
        var lastSeen = Date()
        var started = Date()
        var lastFrame = Date()
        var manualZoomAt: Date?
        var panning = false, tilting = false, zooming = false
        /// Pan and tilt last sent, in the camera's units (hundredths of a degree a second).
        var sentPan = 0.0, sentTilt = 0.0, sentZoom = 0.0

        // Motion, measured. The camera reports its angle of view, so moves are worked out in
        // real angles: how fast the person is really going, and how fast the camera really
        // turns for the speed it was asked (some Canon modes slow panning when zoomed in).
        var fov = 40.0                       // horizontal angle of view now, degrees
        var lastPos: (pan: Double, tilt: Double, at: Date)?
        var gainPan = 1.0, gainTilt = 1.0    // how fast it really turns ÷ how fast it was asked
        var sentAt = Date()
        var sentLog: [(at: Date, pan: Double, tilt: Double)] = []
        var lastEye: (p: CGPoint, at: Date)?
        /// The eye line last framed to. When it changes (Headroom, or a new shot size) the
        /// camera tilts to the new line however small the change, then settles as usual.
        var framedEyeLine: Double?
        /// While reframing to a new eye line: which way the eyes have to go (1 up, -1 down).
        var reframeY: Double?
        /// VISCA cameras: pan and tilt each nudge, drive or stay still (see VISCAAxis), and the
        /// nudge ends already timed to stop.
        var panAxis = VISCAAxis(tilt: false), tiltAxis = VISCAAxis(tilt: true)
        var nudgeEnds: Set<Date> = []
        var imgVX = 0.0, imgVY = 0.0         // the person's motion in the picture, frames a second
        var moveX = 0.0, moveY = 0.0         // their real motion (right and up), frames a second
        var polling = false
        /// VISCA cameras: when to read the zoom next (at the start, and once a zoom has stopped).
        /// Their pan and tilt aren't read while tracking: a moving PTZOptics takes about 0.4 s
        /// to answer, so its motion is worked out from the speeds sent instead.
        var zoomReadAt: Date? = Date()
        /// The latest drive command's trip to the camera, for the log.
        var lastDrive: DriveTiming?
        /// Recent measured positions (degrees), for how fast the camera really moved.
        var polls: [(at: Date, pan: Double, tilt: Double)] = []
        /// Zoom hold, kept calm: when the size first looked wrong, and the last zoom's end and direction.
        var zoomWrongSince: Date?
        var zoomEnded = Date.distantPast
        var zoomDir = 0
        /// The last few unsmoothed head scales: zooming stops on these, since the smoothed
        /// scale runs most of a second behind and let each zoom overshoot.
        var rawScales: [Double] = []
        /// For the first moments, the size to hold follows the (smoothed) size they're at.
        var holdLearnUntil = Date.distantPast
        /// Walking: the direction they've been clearly moving, and since when.
        /// Walking: how sure we are they're walking each way (-1 to 1; the sign is the direction),
        /// and their steady walking speed in frames a second, held through a moment's dip.
        var walkW = 0.0, walkSpeed = 0.0, walkWY = 0.0, walkSpeedY = 0.0
        /// Since when the camera has been running past them: their picture drifting back
        /// against the way they were walking, as it does the moment they stop.
        var outrunSince: Date?, outrunSinceY: Date?
        /// Their shoulder span squared up to the camera (the widest lately), and which way their
        /// whole body has been turned (-1 left, 1 right, 0 square on) and since when.
        var squareSpan: Double?, turn = 0, turnSince = Date()

        // Who it's following. A few pictures of what they look like (the first `anchors` are
        // kept for good: the ones from the stage scan, or the first sight of them; the rest
        // are the most recent), so the camera stays with them when people cross and waits
        // for them, not the nearest person, after losing sight.
        /// Their name from the stage scan, when following someone by name.
        var person: String?
        var gallery: [Appearance] = []
        var anchors = 1
        var galleryAt = Date.distantPast
        /// How much their own look varies, and how different the people near them look.
        var ownLook: Double?, otherLook: Double?
        /// Since when they've been the only person around (then it's safe to learn their look).
        var aloneSince: Date?
        /// Since when their landmarks have been hidden and only their outline shows.
        var headAt: Date?
    }

    @Published private(set) var sessions: [UUID: Session] = [:]
    /// Cameras that follow people themselves (`ownTracking`) with their tracking on, as last
    /// read from the camera. CueVideo only turns it on and off; the camera does the following.
    @Published private(set) var ownTracking: Set<UUID> = []

    private var feeds: [UUID: AnyCancellable] = [:]
    private var cameras: [UUID: PTZCamera] = [:]
    private var pictures: [UUID: CameraPicture] = [:]
    private var busy: Set<UUID> = []
    private var waiters: [UUID: [(String?) -> Void]] = [:]
    private var timer: Timer?
    private var ownTrackingTimer: Timer?
    /// When Track last turned each camera's own tracking on or off, so an answer already on
    /// its way from before doesn't flip the button back.
    private var ownToggled: [UUID: Date] = [:]
    // Concurrent, so cameras tracking at once each get their own frames looked at; `busy` keeps
    // one frame per camera in flight.
    private let vision = DispatchQueue(label: "cuevideo.tracker", qos: .userInitiated, attributes: .concurrent)

    private var ptz: PTZController { Booth.shared.ptz }
    private var config: CueConfig { Booth.shared.store.config }

    private init() {}

    /// Hooks the tracker to the camera controls. Called once at launch.
    func attach() {
        // A camera tracking on its own is left to it: moving it by hand doesn't turn its tracking off.
        ptz.onManualMove = { [weak self] id in
            guard let self, !self.ownTracking.contains(id) else { return }
            self.stop(id)
        }
        ptz.onManualZoom = { [weak self] id in self?.manualZoom(id) }
        // Its tracking can also be turned on and off from elsewhere (the camera's own app or a
        // Stream Deck), so read it every few seconds.
        readOwnTracking()
        ownTrackingTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.readOwnTracking() }
        ptz.onDriveTiming = { [weak self] id, t in self?.sessions[id]?.lastDrive = t }
    }

    /// Cameras driven over VISCA, whose motion tracking works out from what it sent.
    private func isVISCA(_ id: UUID) -> Bool { (cameras[id]?.proto ?? .canonXC) != .canonXC }

    private func readOwnTracking() {
        for c in ptz.cameras where c.ownTracking {
            let asked = Date()
            ptz.readOwnTracking(camera: c.id) { [weak self] on in
                guard let self, let on, asked > self.ownToggled[c.id] ?? .distantPast else { return }
                if on { self.ownTracking.insert(c.id) } else { self.ownTracking.remove(c.id) }
            }
        }
        ownTracking.formIntersection(ptz.cameras.filter(\.ownTracking).map(\.id))
    }

    func isTracking(_ id: UUID) -> Bool { sessions[id] != nil || ownTracking.contains(id) }

    /// Start following someone on a camera. `point` (0 to 1, top left) picks the person
    /// nearest it; without one, the person nearest the middle. `size` frames them as that
    /// shot; without one, as whichever shot the camera is closest to now. `done` gets nil
    /// once someone is found, or the reason no one was.
    /// `person` follows someone labelled in the last stage scan, by name, wherever they are in the shot.
    func start(_ camera: PTZCamera, at point: CGPoint? = nil, size: ShotSize? = nil, person: String? = nil, done: ((String?) -> Void)? = nil) {
        if camera.trackingOff {
            done?("Tracking is switched off for \(camera.name) in Setup, Cameras.")
            return
        }
        if camera.ownTracking {
            // The camera picks who to follow itself, so a point, size or name can't be passed on.
            if person != nil {
                done?("\(camera.name) follows people with its own tracking, so it can't follow someone by name.")
                return
            }
            ptz.setOwnTracking(true, camera: camera.id)
            ownToggled[camera.id] = Date()
            ownTracking.insert(camera.id)
            done?(nil)
            return
        }
        stop(camera.id)
        guard let picture = CameraPicture.of(camera) else {
            done?("Auto tracking needs the camera's picture: set it (RTSP, NDI or a Canon's own preview) in Setup, Cameras.")
            return
        }
        var s = Session(camera: camera.id)
        if let person {
            guard let cast = StageCast.shared.look(person) else {
                let names = StageCast.shared.names
                done?(names.isEmpty ? "No one has been labelled yet. Run a stage scan first."
                                    : "No one called \(person) in the last stage scan. It has: \(names.joined(separator: ", ")).")
                return
            }
            s.person = cast.name
            s.gallery = Array(cast.looks.prefix(4))
            s.anchors = s.gallery.count
        }
        s.pick = point
        s.asked = size
        if let a = s.asked { s.size = a }
        sessions[camera.id] = s
        cameras[camera.id] = camera
        if let done { waiters[camera.id, default: []].append(done) }
        pictures[camera.id] = picture
        picture.retain()
        feeds[camera.id] = picture.frames.sink { [weak self] img in self?.frame(img, camera.id) }
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        }
    }

    /// Reframe a tracking camera as a different shot size.
    func setSize(_ id: UUID, _ size: ShotSize) {
        guard var s = sessions[id] else { return }
        s.asked = size
        s.size = size
        s.holdScale = size.scale
        s.manualZoomAt = nil
        // A size picked on purpose reframes now, without the usual wait.
        s.zoomWrongSince = .distantPast
        s.zoomEnded = .distantPast
        s.zoomDir = 0
        sessions[id] = s
    }

    func stop(_ id: UUID) {
        if ownTracking.remove(id) != nil {
            ptz.setOwnTracking(false, camera: id)
            ownToggled[id] = Date()
            return
        }
        guard let s = sessions[id] else { return }
        sessions[id] = nil
        feeds[id] = nil
        busy.remove(id)
        cameras[id] = nil
        pictures.removeValue(forKey: id)?.release()
        if s.sentPan != 0 || s.sentTilt != 0 { ptz.trackDrive(pan: 0, tilt: 0, camera: id) }
        if s.sentZoom != 0 { ptz.trackZoom(0, camera: id) }
        finish(id, "Tracking was stopped.")
        if sessions.isEmpty { timer?.invalidate(); timer = nil }
    }

    func stopAll() { for id in Set(sessions.keys).union(ownTracking) { stop(id) } }

    /// The volunteer (or Claude) zoomed: stop holding the old size for a moment, then hold the new one.
    private func manualZoom(_ id: UUID) {
        guard var s = sessions[id] else { return }
        s.manualZoomAt = Date()
        s.zooming = false
        s.sentZoom = 0
        s.zoomReadAt = nil   // read it once the volunteer's zoom has settled
        sessions[id] = s
    }

    // MARK: Frames

    private func frame(_ img: CGImage, _ id: UUID) {
        guard sessions[id] != nil, !busy.contains(id) else { return }  // still working on the last frame: skip
        busy.insert(id)
        vision.async { [weak self] in
            let people = Self.detect(img)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy.remove(id)
                self.update(id, people)
            }
        }
    }

    /// People in a frame, with their landmarks where Vision can see them.
    static func detect(_ img: CGImage) -> [TrackedPerson] {
        let pose = VNDetectHumanBodyPoseRequest()
        let rects = VNDetectHumanRectanglesRequest()
        rects.upperBodyOnly = true
        do { try VNImageRequestHandler(cgImage: img).perform([pose, rects]) } catch { return [] }

        var found: [TrackedPerson] = []
        for o in pose.results ?? [] {
            guard let pts = try? o.recognizedPoints(.all) else { continue }
            func at(_ j: VNHumanBodyPoseObservation.JointName, _ min: Float = 0.3) -> CGPoint? {
                guard let p = pts[j], p.confidence >= min else { return nil }
                return CGPoint(x: p.location.x, y: 1 - p.location.y)
            }
            func mid(_ a: CGPoint?, _ b: CGPoint?) -> CGPoint? {
                switch (a, b) {
                case let (a?, b?): return CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
                default: return a ?? b
                }
            }
            let eyes = mid(at(.leftEye), at(.rightEye))
            let ears = mid(at(.leftEar), at(.rightEar))
            guard let eye = eyes ?? at(.nose) ?? ears else { continue }
            let ls = at(.leftShoulder), rs = at(.rightShoulder)
            let shoulders = mid(ls, rs) ?? at(.neck)
            let all = pts.values.filter { $0.confidence >= 0.3 }.map { CGPoint(x: $0.location.x, y: 1 - $0.location.y) }
            guard let minX = all.map(\.x).min(), let maxX = all.map(\.x).max(), let maxY = all.map(\.y).max() else { continue }
            // Shot size in one unit (the eyes-to-shoulders drop), measured from the longest span in
            // view, since a small span is only a few pixels on a wide shot: eyes to ankles (about
            // 7.8 times eyes to shoulders on a standing adult), eyes to hips (about 3.7 times;
            // both measured on the stage cameras with Vision's own joints),
            // else eyes to shoulders. Taking the larger of the long spans keeps someone sitting
            // down (whose eyes-to-ankles is shorter) from looking far away.
            let hip = mid(at(.leftHip), at(.rightHip)) ?? at(.root)
            let ankle = mid(at(.leftAnkle), at(.rightAnkle))
            var long: [Double] = []
            if let a = ankle, a.y - eye.y > 0.05 { long.append(Double(a.y - eye.y) / 7.8) }
            if let h = hip, h.y - eye.y > 0.03 { long.append(Double(h.y - eye.y) / 3.7) }
            let short = shoulders.map { Double($0.y - eye.y) }.flatMap { $0 > 0.01 ? $0 : nil }
            let scale: Double? = long.max() ?? short
            // Top of the head is about half the eyes-to-shoulders drop above the eyes.
            let top = eye.y - CGFloat(scale ?? 0.05) * 0.6
            // Head and torso, without the arms or legs: a raised or reaching arm widens the whole
            // body's box but leaves this where it is, so a gesture never reads as moving.
            let trunk = [eye, shoulders, ls, rs, hip, at(.leftHip), at(.rightHip), at(.nose), at(.leftEar), at(.rightEar)].compactMap { $0 }
            let tMinX = trunk.map(\.x).min() ?? eye.x, tMaxX = trunk.map(\.x).max() ?? eye.x
            let tMaxY = trunk.map(\.y).max() ?? eye.y
            // With only the head in view, allow for the shoulders (about the eyes-to-shoulders drop each side).
            let pad = CGFloat(shoulders == nil ? (scale ?? 0.05) : 0)
            let core = CGRect(x: tMinX - pad, y: top, width: max(0.02, tMaxX - tMinX + pad * 2), height: max(0.02, tMaxY - top))
            var p = TrackedPerson(box: CGRect(x: minX, y: top, width: max(0.02, maxX - minX), height: max(0.02, maxY - top)),
                                  core: core, eye: eye, scale: scale)
            p.hipsInShot = at(.root) != nil || at(.leftHip) != nil || at(.rightHip) != nil
            p.anklesInShot = at(.leftAnkle) != nil || at(.rightAnkle) != nil
            // Facing: the nose sits off the line between the shoulders on the side they face.
            if let nose = at(.nose), let l = ls, let r = rs {
                let w = abs(l.x - r.x)
                let off = (nose.x - (l.x + r.x) / 2) / max(w, 0.01)
                if w > 0.02, abs(off) > 0.3 { p.facing = off > 0 ? 1 : -1 }
            } else if at(.leftEar) != nil, at(.rightEar) == nil, let n = at(.nose), let e = at(.leftEar) {
                p.facing = n.x > e.x ? 1 : -1  // profile: only one ear shows
            } else if at(.rightEar) != nil, at(.leftEar) == nil, let n = at(.nose), let e = at(.rightEar) {
                p.facing = n.x > e.x ? 1 : -1
            }
            // Frame x is in widths; a 16:9 width is 16/9 heights.
            if let l = ls, let r = rs, let sc = scale, sc > 0.005 { p.shoulderSpan = Double(abs(l.x - r.x)) * 16 / 9 / sc }
            found.append(p)
        }
        // People too small or turned away for landmarks still show as a body: follow them by
        // their outline (no shot size or zoom from these).
        for r in rects.results ?? [] where r.confidence > 0.3 {
            let b = r.boundingBox
            let box = CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
            if found.contains(where: { $0.box.intersects(box) && box.contains($0.eye) }) { continue }
            found.append(TrackedPerson(box: box, core: box, eye: CGPoint(x: box.midX, y: box.minY + box.height * 0.12), scale: nil, outline: true))
        }
        // What each person looks like (the biggest few in the shot), to tell them apart.
        let biggest = found.indices.sorted { found[$0].box.width * found[$0].box.height > found[$1].box.width * found[$1].box.height }
        for i in biggest.prefix(6) { found[i].appearance = Appearance.of(img, box: found[i].box) }
        return found
    }

    private func update(_ id: UUID, _ people: [TrackedPerson]) {
        guard var s = sessions[id] else { return }
        let now = Date()
        s.people = people
        s.lastFrame = now

        if s.target == nil {
            let pick: TrackedPerson?
            if s.person != nil {
                // Someone named in the stage scan: whoever looks like them, wherever they stand.
                pick = IdentityMatch.find(people.map { $0.appearance?.distance(to: s.gallery) }).map { people[$0] }
            } else {
                // First sight: take the person under the click, or nearest it (the middle by default).
                let p = s.pick ?? CGPoint(x: 0.5, y: 0.5)
                pick = people.first { $0.box.contains(p) } ?? people.min { dist($0.core.center, p) < dist($1.core.center, p) }
            }
            if let pick {
                s.target = pick
                s.eye = pick.eye
                s.scale = pick.scale
                s.seen = pick.size
                // Frame as asked; otherwise keep the shot the volunteer set up: its size class for
                // headroom and lead room, and its exact size to hold (no zoom at the start).
                s.size = s.asked ?? pick.size ?? .waist
                s.holdScale = s.asked != nil ? s.size.scale : pick.scale
                s.holdLearnUntil = now.addingTimeInterval(1.5)
                s.lastSeen = now
                s.phase = .following
                if s.gallery.isEmpty, let look = pick.appearance { s.gallery = [look]; s.anchors = 1; s.galleryAt = now }
                sessions[id] = s
                finish(id, nil)
                return
            }
            sessions[id] = s
            if now.timeIntervalSince(s.started) > 4 { finish(id, notFound(s)) }
            return
        }

        // Keep hold of the same person: by where they were and by what they look like.
        let last = s.target!
        let gone = now.timeIntervalSince(s.lastSeen)
        let reach = min(0.5, 0.2 + max(last.core.width, last.core.height) * 0.6 + gone * 0.15)
        let candidates = people.map { p in
            IdentityMatch.Candidate(position: dist(p.core.center, last.core.center),
                                    appearance: s.gallery.isEmpty ? nil : p.appearance?.distance(to: s.gallery))
        }
        let choice = IdentityMatch.choose(candidates, reach: reach, gone: gone, model: .init(own: s.ownLook, others: s.otherLook))
        if case let .take(i, sure) = choice {
            var next = people[i]
            // Arms up or across the body can hide the landmarks for a moment, leaving only an
            // outline whose middle shifts with the arms. For that moment keep the head where it
            // was last really seen; after it, follow the outline as before.
            if next.outline, !last.outline || s.headAt != nil {
                if s.headAt == nil { s.headAt = now }
                if now.timeIntervalSince(s.headAt!) < 0.8 { next.eye = last.eye; next.core = last.core; next.outline = last.outline }
            } else { s.headAt = nil }
            learn(&s, next, candidates, i, sure: sure, reach: reach, gone: gone, now: now)
            s.target = next
            s.lastSeen = now
            s.phase = .following
            let o = s.eye ?? next.eye
            s.eye = CGPoint(x: o.x + (next.eye.x - o.x) * 0.5, y: o.y + (next.eye.y - o.y) * 0.4)
            if let n = next.scale {
                s.scale = s.scale.map { $0 + (n - $0) * 0.08 } ?? n
                s.rawScales.append(n)
                if s.rawScales.count > 5 { s.rawScales.removeFirst() }
            }
            if let z = next.size { s.seen = z }
            steer(&s, next)
        } else {
            if gone > 0.6 { hold(&s) }
            s.phase = gone > 5 ? .lost : .searching
        }
        sessions[id] = s
    }

    /// Learns what the followed person looks like, only from frames where it's certain who
    /// they are: their look confirmed it, or they've been the only person around for a second.
    /// Two people crossing never teaches it the wrong one.
    private func learn(_ s: inout Session, _ next: TrackedPerson, _ candidates: [IdentityMatch.Candidate], _ i: Int,
                       sure: Bool, reach: Double, gone: Double, now: Date) {
        let alone = candidates.filter { $0.position < reach * 1.5 }.count == 1
        if !alone { s.aloneSince = nil } else if s.aloneSince == nil { s.aloneSince = now }
        let settled = gone < 0.7 && (s.aloneSince.map { now.timeIntervalSince($0) > 1 } ?? false)
        guard sure || settled, let look = next.appearance else { return }
        if let d = candidates[i].appearance { s.ownLook = s.ownLook.map { $0 + (d - $0) * 0.2 } ?? d }
        if sure {
            for (j, c) in candidates.enumerated() where j != i && c.position < reach * 1.5 {
                if let d = c.appearance { s.otherLook = s.otherLook.map { $0 + (d - $0) * 0.2 } ?? d }
            }
        }
        guard now.timeIntervalSince(s.galleryAt) > 0.7 else { return }
        s.galleryAt = now
        if s.gallery.count >= 6, s.gallery.count > s.anchors { s.gallery.remove(at: s.anchors) }
        if s.gallery.count < 6 { s.gallery.append(look) }
    }

    private func notFound(_ s: Session) -> String {
        s.person.map { "Can't see \($0) in the picture." } ?? "No one is in the picture."
    }

    /// Pan, tilt and zoom toward the framing for this shot size.
    private func steer(_ s: inout Session, _ person: TrackedPerson) {
        guard let eye = s.eye else { return }
        let now = Date()

        // After a manual zoom settles, hold whatever size the volunteer chose.
        if let m = s.manualZoomAt {
            if now.timeIntervalSince(m) > 0.8 {
                s.manualZoomAt = nil
                s.zoomReadAt = now
                if let sc = s.scale {
                    s.holdScale = sc
                    s.size = ShotSize.classify(scale: sc, anklesInShot: person.anklesInShot, hipsInShot: person.hipsInShot) ?? s.size
                }
            }
        }
        let size = s.size
        if s.asked == nil, now < s.holdLearnUntil, let sc = s.scale { s.holdScale = sc }

        let ey = size.eyeLine - eye.y          // eyes above the line: tilt up
        let k = config.trackSpeed
        let fovX = s.fov, fovY = s.fov * 9 / 16
        let tune = config.trackTuning
        // The preview picture (and Vision) run about this far behind: the camera's own figure,
        // else the tracking setting.
        let latency = cameras[s.camera]?.pictureDelay ?? tune.latency ?? 0.45

        // How fast they're really moving: their motion in the picture plus the camera's own
        // motion at the time that picture was taken. In frames a second, right and up.
        let dtFrame = min(0.3, max(0.03, s.lastEye.map { now.timeIntervalSince($0.at) } ?? 0.07))
        if let last = s.lastEye {
            let dt = now.timeIntervalSince(last.at)
            if dt > 0.02, dt < 0.6 {
                let vx = (person.eye.x - last.p.x) / dt, vy = (person.eye.y - last.p.y) / dt
                s.imgVX += (vx - s.imgVX) * 0.35
                s.imgVY += (vy - s.imgVY) * 0.35
            } else { s.imgVX = 0; s.imgVY = 0 }
        }
        s.lastEye = (person.eye, now)
        // How fast the person is really moving (frames a second, right and up): their drift in
        // the picture plus how fast the camera was really turning when that picture was taken,
        // measured from its position reads, never assumed from what it was told.
        let ta = now.addingTimeInterval(-latency + 0.05)
        let before = s.polls.filter { $0.at <= ta }
        var camRX = 0.0, camRY = 0.0
        if isVISCA(s.camera) {
            // From the speeds sent, averaged over the 0.3 s before the picture was taken. The
            // camera acknowledges a drive within a few hundredths of a second and is moving
            // about 0.1 s after it.
            let v = Self.sentSpeed(s.sentLog, from: ta.addingTimeInterval(-0.4), to: ta.addingTimeInterval(-0.1))
            camRX = v.pan / 100 * s.gainPan / fovX
            camRY = v.tilt / 100 * s.gainTilt / fovY
        } else if before.count >= 2 {
            // Over the last three reads (about half a second), so the camera's own starts and
            // stops don't look like the person moving.
            let a = before[max(0, before.count - 3)], b = before[before.count - 1]
            let dt = b.at.timeIntervalSince(a.at)
            if dt > 0.05, dt < 1 { camRX = (b.pan - a.pan) / dt / fovX; camRY = (b.tilt - a.tilt) / dt / fovY }
        }
        // Their speed settles quickly when it drops (they stop) and more calmly when it rises.
        func follow(_ m: inout Double, _ v: Double) { m += (v - m) * (abs(v) < abs(m) || v * m < 0 ? 0.4 : 0.2) }
        follow(&s.moveX, s.imgVX + camRX)
        follow(&s.moveY, camRY - s.imgVY)
        // Which way their whole body is turned: shoulders narrower than usual for them, and the
        // head pointing the same way, held a moment. A head turn alone (looking to one side of
        // the room from a music stand) leaves the shoulders square, so it doesn't count.
        if let span = person.shoulderSpan {
            // The widest lately, slowly forgotten (about halving in ten seconds) as zoom and pose drift.
            s.squareSpan = max(span, (s.squareSpan ?? span) * 0.995)
        }
        let turnNow = Self.bodyTurn(facing: person.facing, span: person.shoulderSpan, square: s.squareSpan)
        if turnNow != s.turn { s.turn = turnNow; s.turnSince = now }
        let bodyDir = now.timeIntervalSince(s.turnSince) > 0.3 ? s.turn : 0

        // Walking, as a steady speed the camera keeps up, not an on-off switch. Clear movement
        // one way builds up the sureness that they're walking (fully sure in half a second, or a
        // quarter the way their body is turned); anything else lets it fade over 0.6 s. The camera
        // is given their walking speed, smoothed and held through a moment's dip, in proportion
        // to that sureness. An on-off switch here sent the camera fast, then slow, then fast
        // again, as their measured speed wobbled either side of the line.
        // The moment they stop, the camera is still turning, so their picture drifts back the
        // way they came. Held for a sixth of a second, that lets go of the walk in a fifth of
        // a second instead of 0.4, still easing (see easeRate), so the camera glides to a stop.
        func outrun(_ w: Double, _ picture: Double, _ since: inout Date?) -> Bool {
            let against = (w > 0.3 && picture < -0.08) || (w < -0.3 && picture > 0.08)
            if !against { since = nil; return false }
            if since == nil { since = now }
            return now.timeIntervalSince(since!) > 0.16
        }
        let outrunX = outrun(s.walkW, s.imgVX, &s.outrunSince)
        let outrunY = outrun(s.walkWY, -s.imgVY, &s.outrunSinceY)
        func walking(_ v: Double, _ w: inout Double, _ speed: inout Double, _ min: Double, toward: Int, outrun: Bool) -> Double {
            let d = outrun ? 0 : (v > min ? 1 : (v < -min ? -1 : 0))
            w = Self.walkWeight(w, moving: d, dt: dtFrame, rise: Self.walkConfirm(direction: d, bodyTurn: toward), fall: outrun ? 0.2 : 0.4)
            if w == 0 { speed = 0; return 0 }
            if d != 0, (d > 0) == (w > 0) { speed += (v - speed) * 0.15 }
            guard (speed > 0) == (w > 0) else { return 0 }
            let a = abs(w)
            return speed * a * a * (3 - 2 * a)   // eased in and out
        }
        let walkMin = tune.walkThreshold ?? 0.12
        let viscaCam = isVISCA(s.camera)
        let walkMinX = viscaCam ? Self.viscaWalkThreshold(walkMin, slowest: VISCAUnits.ptzOptics.panSpeeds.first ?? 0, gain: s.gainPan, fov: fovX) : walkMin
        let walkMinY = viscaCam ? Self.viscaWalkThreshold(walkMin * 1.25, slowest: VISCAUnits.ptzOptics.tiltSpeeds.first ?? 0, gain: s.gainTilt, fov: fovY) : walkMin * 1.25
        let walkVX = walking(s.moveX, &s.walkW, &s.walkSpeed, walkMinX, toward: bodyDir, outrun: outrunX)
        let walkVY = walking(s.moveY, &s.walkWY, &s.walkSpeedY, walkMinY, toward: 0, outrun: outrunY)
        let walkingX = abs(s.walkW) > 0.3, walkingY = abs(s.walkWY) > 0.3
        let relX = s.imgVX, relY = -s.imgVY

        // Lead room: only when they're really walking does the full lead go ahead of them.
        // Never from which way the camera is panning: that fed on itself, the lead pushing the
        // camera on, the move reading as a walk, and the shot swinging past someone standing
        // still. Standing, which way they face (turning to each side of the room) only nudges it.
        // Eased so the frame doesn't jump when they turn.
        s.lead += (Self.leadTarget(walkVX: abs(s.walkW) > 0.5 ? walkVX : 0, facing: bodyDir, leadRoom: size.leadRoom) - s.lead) * 0.06
        let ex = eye.x - (0.5 + s.lead)        // right of the mark: pan right

        // Edge alarm: how close their body is to the side of the frame they're heading for,
        // 0 (comfortable) to 1 (touching it). Near the edge the camera corrects harder.
        // Their head and torso's edge (never an arm: gestures don't move the camera), or on a
        // tight shot (torso wider than half the frame) their head.
        let box = person.core
        let urgency = Self.edgeUrgency(core: box, eyeX: eye.x, right: ex > 0)

        // A VISCA camera's speeds are known (measured steps), so judge where they'll be by the
        // time a command takes effect: the picture is `latency` old, and since it was taken
        // they and the camera have both kept moving. That stops the camera as it arrives
        // rather than a picture-delay late, the overshoot that made it run on past someone
        // stopping and then swing back.
        let visca = isVISCA(s.camera)
        let camNowX = s.sentPan / 100 * s.gainPan / fovX, camNowY = s.sentTilt / 100 * s.gainTilt / fovY
        let exP = visca ? ex + (s.moveX - camNowX) * latency : ex
        let eyP = visca ? ey + (s.moveY - camNowY) * latency : ey

        // Move while they're off the mark or walking; settle once they stand still on it.
        if abs(exP) > size.deadX || walkingX || urgency > 0 { s.panning = true }
        else if abs(exP) < size.deadX * 0.5 && !walkingX { s.panning = false }
        let tiltOn = config.trackTilt
        if s.framedEyeLine.map({ abs($0 - size.eyeLine) > 0.001 }) ?? false, abs(eyP) > 0.012 { s.reframeY = eyP > 0 ? 1 : -1 }
        s.framedEyeLine = size.eyeLine
        if tiltOn, let dir = s.reframeY {
            // A new headroom: tilt to it however small the change, and stop once the eyes are
            // there or past it (never chasing back), then the usual dead zone again.
            if eyP * dir < 0.012 { s.reframeY = nil; s.tilting = walkingY } else { s.tilting = true }
        } else if tiltOn, abs(eyP) > size.deadY || walkingY { s.tilting = true }
        else if !tiltOn || (abs(eyP) < size.deadY * 0.5 && !walkingY) { s.tilting = false }
        _ = (relX, relY)

        // The camera speed to ask for, in frames a second: their own speed, plus a gentle pull
        // toward the mark (stronger near the edge). Tested in simulation against a camera that
        // turns faster or slower than expected and a picture delay of 0.3 to 0.65 s: it keeps
        // up with walking and settles without hunting. Every change of speed, starting, stopping
        // or catching up, is eased (see easeRate), so the camera glides instead of lurching.
        func rate(_ e: Double, _ move: Double, _ on: Bool, _ prev: Double) -> Double {
            let kp = min(2.5, min(1.6, (tune.correction ?? 1.2) * k) * (1 + 1.5 * urgency))
            let want = on ? move + kp * e : 0
            return Self.easeRate(from: prev, to: want, dt: dtFrame, urgent: urgency > 0.3, speed: k)
        }
        let rx = rate(exP, walkVX, s.panning, camNowX)
        let ry = rate(eyP, walkVY, s.tilting, camNowY)
        let camX = camRX
        // Back into the camera's units: degrees a second (× 100), allowing for how it really turns.
        func units(_ r: Double, _ fov: Double, _ g: Double, _ correcting: Bool) -> Double {
            Self.cameraSpeed(raw: r * fov * 100 / max(0.05, g), correcting: correcting)
        }
        var pan = units(rx, fovX, s.gainPan, s.panning)
        var tilt = units(ry, fovY, s.gainTilt, s.tilting)
        if visca {
            // Nudges of a known size while they stand, a ramped drive while they walk (see VISCAAxis).
            func input(_ e: Double, _ eP: Double, _ walking: Bool, _ walkV: Double, _ edge: Double, _ dead: Double,
                       _ fov: Double, _ gain: Double, enabled: Bool) -> VISCAAxis.Input {
                VISCAAxis.Input(now: now, error: e, predicted: eP, walking: walking, walkSpeed: walkV, urgency: edge,
                                dead: dead, fov: fov, gain: gain, dt: dtFrame, latency: latency, speed: k,
                                correction: tune.correction ?? 1.2, enabled: enabled)
            }
            var panIn = input(ex, exP, walkingX, walkVX, urgency, size.deadX, fovX, s.gainPan, enabled: true)
            panIn.drift = s.moveX
            pan = s.panAxis.next(panIn)
            // A new headroom is followed however small the change (see reframeY).
            let tiltDead = s.reframeY != nil ? 0.012 : size.deadY
            var tiltIn = input(ey, eyP, walkingY, walkVY, 0, tiltDead, fovY, s.gainTilt, enabled: tiltOn)
            tiltIn.drift = s.moveY
            tilt = s.tiltAxis.next(tiltIn)
            timeNudgeEnds(&s)
        }
        let d = s.lastDrive
        TrackLog.shared.write(String(format: "%.3f,%@,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.2f,%.2f,%.0f,%.0f,%.2f,%d,%.3f,%.3f,%d,%.2f,%.2f,%.3f,%.1f,%.1f,%d,%@,%@,%@,%.3f,%.3f,%.3f,%.2f,%d,%d",
            now.timeIntervalSince1970, cameras[s.camera]?.name ?? "?", eye.x, ex, ey, s.imgVX, s.moveX, camX, rx,
            s.fov, s.gainPan, pan, tilt, urgency, s.panning ? 1 : 0, box.minX, box.maxX,
            bodyDir, person.shoulderSpan.flatMap { sp in s.squareSpan.map { sp / max($0, 0.001) } } ?? -1, s.walkW,
            d?.sent.timeIntervalSince1970 ?? 0, d?.sendMs ?? -1, d?.ackMs ?? -1, d?.dropped ?? 0,
            visca ? s.panAxis.mode.rawValue : "-", visca ? s.tiltAxis.mode.rawValue : "-",
            size.rawValue, s.holdScale ?? -1, s.scale ?? -1, person.scale ?? -1, s.sentZoom,
            person.hipsInShot ? 1 : 0, s.zooming ? 1 : 0))

        // Hold the shot size as they come nearer or move away, calmly: only when the size has
        // been clearly wrong (over about a third) for 1.5 s, slowly, with a rest of 2 s after
        // each zoom and no reversing within 5 s, so turning, bending or nodding never sets it
        // hunting in and out.
        var zoom = 0.0
        if config.trackZoom, s.manualZoomAt == nil, let hold = s.holdScale, let sc = s.scale, person.scale != nil {
            let r = log(hold / sc)             // positive: they look too small, zoom in
            let dir = r > 0 ? 1 : -1
            // What the picture shows now (the middle of the last few frames, unsmoothed).
            let rawNow = s.rawScales.isEmpty ? sc : s.rawScales.sorted()[s.rawScales.count / 2]
            let rNow = log(hold / rawNow)
            // Too close is corrected sooner than too wide: a waist shot asked for must not
            // settle as a shoulders-up one (it did, at River Run, 2026-12-20).
            let threshold = r < 0 ? min(0.2, tune.zoomThreshold ?? 0.3) : (tune.zoomThreshold ?? 0.3)
            if s.zooming {
                // Stop on the picture as it is now, a little early, so it doesn't coast past.
                if abs(rNow) < 0.12 || (rNow > 0 ? 1 : -1) != s.zoomDir {
                    s.zooming = false; s.zoomEnded = now; s.zoomWrongSince = nil
                }
            } else if abs(r) > threshold {
                if s.zoomWrongSince == nil { s.zoomWrongSince = now }
                let settled = now.timeIntervalSince(s.zoomEnded) > 2
                let reversing = dir != s.zoomDir && now.timeIntervalSince(s.zoomEnded) < 5
                if now.timeIntervalSince(s.zoomWrongSince!) > (tune.zoomWait ?? 1.5), settled, !reversing {
                    s.zooming = true; s.zoomDir = dir
                }
            } else {
                s.zoomWrongSince = nil
            }
            if s.zooming {
                let v = min(0.3, max(0.04, abs(rNow) * 0.3))  // faster when far off, gentle near the size
                zoom = ((r > 0 ? v : -v) * 50).rounded() / 50
            }
        } else if s.zooming {
            s.zooming = false; s.zoomEnded = now
        }
        send(&s, pan, tilt, zoom)
    }

    /// Where the lead room puts the mark, off the middle (negative: left of it, leaving room on
    /// the right). The full lead ahead of someone walking; a little toward where someone
    /// standing faces.
    static func leadTarget(walkVX: Double, facing: Int, leadRoom: Double) -> Double {
        if walkVX != 0 { return walkVX > 0 ? -leadRoom : leadRoom }
        return Double(-facing) * leadRoom * 0.35
    }

    /// Which way someone's whole body is turned: their head's way, when their shoulders show
    /// under 70% of their squared-up width. 0 when square on or unclear.
    static func bodyTurn(facing: Int, span: Double?, square: Double?) -> Int {
        guard facing != 0, let span, let square, square > 0 else { return 0 }
        return span < square * 0.7 ? facing : 0
    }

    /// How fast someone has to be moving (frames a second) to count as walking with a VISCA
    /// camera: the usual threshold, or three quarters of the camera's slowest step at this angle
    /// of view, whichever is more. On a tight shot the slowest step crosses a third of the frame
    /// a second, so the camera can't follow slower than that; it can only nudge them back to
    /// the mark. And a small misjudgment of its own speed (the zoom table's angle of view
    /// against the real one) made a person standing still look like they were walking the way
    /// it panned, which kept it panning.
    static func viscaWalkThreshold(_ base: Double, slowest: Double, gain: Double, fov: Double) -> Double {
        guard fov > 0 else { return base }
        return max(base, slowest * gain / fov * 0.75)
    }

    /// How sure we are someone is walking, -1 to 1 (the sign is the direction), after one
    /// frame: clear movement one way (`moving`) builds it to full in `rise` seconds; no clear
    /// movement, or movement the other way, lets it fade to nothing over `fall` seconds first.
    static func walkWeight(_ w: Double, moving: Int, dt: Double, rise: Double, fall: Double = 0.4) -> Double {
        let dir = w > 0 ? 1 : (w < 0 ? -1 : 0)
        if moving != 0, dir == 0 || dir == moving { return max(-1, min(1, w + Double(moving) * dt / rise)) }
        let faded = w - Double(dir) * dt / fall
        return dir > 0 ? max(0, faded) : min(0, faded)
    }

    /// The next camera speed (frames a second) on the way from `prev` to `want`: at most
    /// 1.5 frames a second more each second (3 near the edge of frame, or when slowing),
    /// and only part of the way there each frame, so it eases into the new speed.
    static func easeRate(from prev: Double, to want: Double, dt: Double, urgent: Bool, speed k: Double) -> Double {
        let slowing = abs(want) < abs(prev) || want * prev < 0
        let limit = (slowing || urgent ? 3.0 : 1.5) * max(1, k) * dt
        // Slows a little more readily than it speeds up, so it doesn't coast past someone stopping.
        let step = min(limit, max(abs(want - prev) * (slowing ? 0.5 : 0.35), 0.005))
        return prev + max(-step, min(step, want - prev))
    }

    /// A speed for the camera, in its units (hundredths of a degree a second; 20 is its
    /// slowest). Settled, anything under 15 is no move, so it doesn't twitch. Correcting (they're
    /// outside the dead zone), anything that isn't nothing is at least the slowest speed: zoomed
    /// in tight, a correction can work out under 15, and rounding it to nothing left the camera
    /// never fixing it (a head held against the top of the frame, the tilt never moving).
    static func cameraSpeed(raw: Double, correcting: Bool) -> Double {
        if abs(raw) < (correcting ? 1 : 15) { return 0 }
        return (min(10000, max(20, abs(raw))) / 10).rounded() * 10 * (raw < 0 ? -1 : 1)
    }

    /// Seconds of steady movement before it counts as a walk: sooner the way they're turned.
    static func walkConfirm(direction: Int, bodyTurn: Int) -> Double {
        direction != 0 && direction == bodyTurn ? 0.25 : 0.5
    }

    /// How close someone is to the side of the frame they're heading for: 0 comfortable, 1 touching.
    static func edgeUrgency(core: CGRect, eyeX: CGFloat, right: Bool) -> Double {
        let gap = core.width < 0.5 ? (right ? 1 - core.maxX : core.minX)
                                   : (right ? 1 - eyeX : eyeX) - 0.1
        return min(1, max(0, (0.2 - Double(gap)) / 0.2))
    }

    private func hold(_ s: inout Session) {
        s.panning = false; s.tilting = false; s.zooming = false
        s.panAxis.reset(); s.tiltAxis.reset()
        send(&s, 0, 0, 0)
    }

    /// Stops each VISCA nudge on time: when it's due, the axis goes still and the camera is told.
    private func timeNudgeEnds(_ s: inout Session) {
        let id = s.camera
        for until in [s.panAxis.nudge?.until, s.tiltAxis.nudge?.until].compactMap({ $0 }) where !s.nudgeEnds.contains(until) {
            s.nudgeEnds.insert(until)
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, until.timeIntervalSinceNow)) { [weak self] in
                guard let self, var s = self.sessions[id] else { return }
                s.nudgeEnds.remove(until)
                let now = Date()
                let pan = s.panAxis.endNudge(at: now), tilt = s.tiltAxis.endNudge(at: now)
                self.send(&s, pan, tilt, s.sentZoom)
                self.sessions[id] = s
            }
        }
    }

    private func send(_ s: inout Session, _ pan: Double, _ tilt: Double, _ zoom: Double) {
        if pan != s.sentPan || tilt != s.sentTilt {
            s.sentPan = pan; s.sentTilt = tilt
            s.sentAt = Date()
            s.sentLog.append((Date(), pan, tilt))
            if s.sentLog.count > 40 { s.sentLog.removeFirst(s.sentLog.count - 40) }
            ptz.trackDriveRaw(pan: Int(pan), tilt: Int(tilt), camera: s.camera)
        }
        if zoom != s.sentZoom {
            // Read where the zoom ended up once the camera has stopped.
            if zoom == 0 { s.zoomReadAt = Date().addingTimeInterval(0.4) }
            s.sentZoom = zoom
            ptz.trackZoom(zoom, camera: s.camera)
        }
    }

    /// Stops a camera whose picture has stopped coming in, so it never drifts on old frames.
    private func tick() {
        let now = Date()
        // Tracking switched off in Setup while it ran: stop now.
        for id in Set(sessions.keys).union(ownTracking) where ptz.cameras.first(where: { $0.id == id })?.trackingOff == true { stop(id) }
        for id in sessions.keys { if isVISCA(id) { readZoom(id) } else { poll(id) } }
        for (id, var s) in sessions where now.timeIntervalSince(s.lastFrame) > 0.6 && (s.sentPan != 0 || s.sentTilt != 0 || s.sentZoom != 0) {
            hold(&s)
            s.phase = .searching
            sessions[id] = s
        }
        for (id, s) in sessions where s.target == nil && now.timeIntervalSince(s.started) > 4 {
            finish(id, s.person.map { "Can't see \($0) in the picture, or the picture isn't coming in." } ?? "No one is in the picture, or the picture isn't coming in.")
        }
    }

    /// A VISCA camera's angle of view, read only when it's due (at the start, and after a zoom
    /// has stopped), never while tracking is zooming it.
    private func readZoom(_ id: UUID) {
        guard var s = sessions[id], !s.polling, s.sentZoom == 0, let at = s.zoomReadAt, at <= Date() else { return }
        s.polling = true
        sessions[id] = s
        ptz.readZoom(camera: id) { [weak self] z in
            guard let self, var s = self.sessions[id] else { return }
            s.polling = false
            if let z, z > 50 { s.fov = Double(z) / 100; s.zoomReadAt = nil }
            else { s.zoomReadAt = Date().addingTimeInterval(1) }
            self.sessions[id] = s
        }
    }

    /// The average speed sent (camera units, right and up) between two times, from the log of
    /// speeds sent: each held from when it was sent until the next.
    static func sentSpeed(_ log: [(at: Date, pan: Double, tilt: Double)], from: Date, to: Date) -> (pan: Double, tilt: Double) {
        let span = to.timeIntervalSince(from)
        guard span > 0 else { return (0, 0) }
        var pan = 0.0, tilt = 0.0
        for (i, e) in log.enumerated() {
            let start = max(from, e.at)
            let end = min(to, i + 1 < log.count ? log[i + 1].at : to)
            guard end > start else { continue }
            let w = end.timeIntervalSince(start)
            pan += e.pan * w; tilt += e.tilt * w
        }
        return (pan / span, tilt / span)
    }

    /// Reads where the camera really is: its angle of view, and how fast it's really turning
    /// compared with the speed it was asked for.
    private func poll(_ id: UUID) {
        guard var s = sessions[id], !s.polling else { return }
        s.polling = true
        sessions[id] = s
        ptz.readPosition(camera: id) { [weak self] pos in
            guard let self, var s = self.sessions[id] else { return }
            s.polling = false
            if let pos {
                let now = Date()
                if pos.zoom > 50 { s.fov = Double(pos.zoom) / 100 }
                let pan = Double(pos.pan) / 100, tilt = Double(pos.tilt) / 100
                if let last = s.lastPos {
                    let dt = now.timeIntervalSince(last.at)
                    // Learn only from a steady speed held long enough for the camera to reach it.
                    if dt > 0.1 {
                        // Degrees it was asked to turn over that time (the camera reacts about
                        // 0.15 s late), against how far it really turned. Learn only from
                        // clear moves in one direction.
                        func asked(_ axis: (Double, Double) -> Double) -> Double {
                            let from = last.at.addingTimeInterval(-0.15), to = now.addingTimeInterval(-0.15)
                            var total = 0.0
                            let log = s.sentLog
                            for (i, e) in log.enumerated() {
                                let start = max(from, e.at)
                                let end = min(to, i + 1 < log.count ? log[i + 1].at : to)
                                if end > start { total += axis(e.pan, e.tilt) / 100 * end.timeIntervalSince(start) }
                            }
                            return total
                        }
                        func learn(_ g: inout Double, _ moved: Double, _ want: Double) {
                            guard abs(want) > 0.3, moved * want > 0 else { return }
                            let seen = abs(moved) / abs(want)
                            if seen.isFinite { g += (min(1.5, max(0.05, seen)) - g) * 0.35 }
                        }
                        learn(&s.gainPan, pan - last.pan, asked { p, _ in p })
                        learn(&s.gainTilt, tilt - last.tilt, asked { _, t in t })
                    }
                }
                s.lastPos = (pan, tilt, now)
                s.polls.append((now, pan, tilt))
                if s.polls.count > 16 { s.polls.removeFirst(s.polls.count - 16) }
            }
            self.sessions[id] = s
        }
    }

    private func finish(_ id: UUID, _ why: String?) {
        guard let w = waiters.removeValue(forKey: id) else { return }
        for f in w { f(why) }
    }

    private func dist(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }
}

extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}

/// A frame-by-frame record of what tracking saw and did, for tuning:
/// ~/Library/Logs/CueVideo/tracking.csv (the last few minutes of tracking).
final class TrackLog {
    static let shared = TrackLog()
    private let url: URL
    private var handle: FileHandle?
    private var lines = 0

    init() {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Logs/CueVideo", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("tracking.csv")
    }

    func write(_ line: String) {
        if handle == nil || lines > 20000 {
            try? handle?.close()
            // drive_out_time: when the latest acknowledged drive command went onto the socket;
            // drive_queue_ms from asking to sending it; drive_ack_ms from sending to the camera's
            // acknowledgement (-1: none came); drives_replaced: older speeds it replaced unsent.
            let head = "time,camera,eye_x,err_x,err_y,picture_vx,person_vx,camera_vx_then,want_vx,fov_deg,pan_gain,pan_sent,tilt_sent,edge_urgency,panning,box_min_x,box_max_x,body_turn,shoulder_share,walk_sure,drive_out_time,drive_queue_ms,drive_ack_ms,drives_replaced,pan_mode,tilt_mode,size,hold_scale,scale_smoothed,scale_now,zoom_sent,hips_in_shot,zooming\n"
            FileManager.default.createFile(atPath: url.path, contents: Data(head.utf8))
            handle = try? FileHandle(forWritingTo: url)
            handle?.seekToEndOfFile()
            lines = 0
        }
        handle?.write(Data((line + "\n").utf8))
        lines += 1
    }
}
