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
    /// Found by their face alone: on a close shot the body can be too cropped to make out.
    var faceOnly = false
    /// Their upper-body outline, when one was found as well.
    var rect: CGRect?

    /// Where the eyes are when only the outline shows, from where they were in it when both
    /// did (`seen`): someone turning side-on hides their landmarks but not their outline.
    static func eye(in now: CGRect, from seen: (eye: CGPoint, rect: CGRect)) -> CGPoint {
        CGPoint(x: now.midX + seen.eye.x - seen.rect.midX, y: now.minY + max(0.05, seen.eye.y - seen.rect.minY))
    }

    /// Someone from their face: the eyes sit a quarter of the face's height above its middle,
    /// and eyes to shoulders is about 1.28 faces (measured against body landmarks on close shots).
    static func from(face f: CGRect) -> TrackedPerson {
        let scale = f.height * 1.28
        let eye = CGPoint(x: f.midX, y: f.midY - f.height * 0.24), top = eye.y - scale * 0.6
        let core = CGRect(x: eye.x - scale * 0.5, y: top, width: scale, height: scale * 1.6)
        return TrackedPerson(box: core, core: core, eye: eye, scale: scale, faceOnly: true)
    }

    /// Gives each face to the body it belongs to, and returns the faces that have none. A body
    /// with a head but nothing to measure its size by, as on a close shot that cuts off the
    /// shoulders, gets its size from the face.
    static func match(_ faces: [CGRect], to people: inout [TrackedPerson]) -> [CGRect] {
        faces.filter { f in
            let near = f.insetBy(dx: -f.width * 0.3, dy: -f.height * 0.3)
            let own = people.indices.filter { near.contains(people[$0].eye) }
            guard !own.isEmpty else { return true }
            // Already measured by one of them: that's the better measure.
            guard own.allSatisfy({ people[$0].scale == nil }) else { return false }
            let p = from(face: f)
            func away(_ i: Int) -> Double { hypot(people[i].eye.x - p.eye.x, people[i].eye.y - p.eye.y) }
            if let i = own.min(by: { away($0) < away($1) }) {
                people[i].scale = p.scale
                people[i].core = p.core
                people[i].box = people[i].box.union(p.core)
            }
            return false
        }
    }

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
        /// For the first moments, the size to hold follows the (smoothed) size they're at.
        var holdLearnUntil = Date.distantPast
        /// Walking: the direction they've been clearly moving, and since when.
        /// Walking: how sure we are they're walking each way (-1 to 1; the sign is the direction),
        /// and their steady walking speed in frames a second, held through a moment's dip.
        var walkW = 0.0, walkSpeed = 0.0, walkWY = 0.0, walkSpeedY = 0.0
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
        /// Cameras with only a few speeds (BirdDog): which one each way, and where the camera
        /// was when it last saw them, to go back to if it loses them.
        var stepPan = StepDrive(), stepTilt = StepDrive()
        var lastGood: PTZPosition?, lastGoodAt = Date.distantPast
        var wentBack = false
        /// Going back there now: one move the camera finishes by itself, whatever speeds were
        /// sent last, so it has to be stopped on purpose. Its zoom is separate, because a
        /// manual zoom takes over from that and not from the pan and tilt.
        var returning = false, returningZoom = false
        /// Whether that move may tilt, and the tilt when last read (in the camera's own counts).
        var returningTilt = false, tiltNow: Int?
        /// How big their head really looks from here, in degrees: the same however it's zoomed.
        var headSize: Double?
        /// When a BirdDog last said its angle of view: until it has, and once it stops, `fov` is
        /// only a guess.
        var fovAt = Date.distantPast
        var fovKnown: Bool { Date().timeIntervalSince(fovAt) < 2 }
        /// Where their eyes were in their outline when both were last seen, and when.
        var inOutline: (eye: CGPoint, rect: CGRect, at: Date)?
        /// Looking for them: which way they went (-1 left, 1 right, 0 not clear), and how far
        /// the camera has turned from where it last saw them, in degrees.
        var wentTo: Int?, turned = 0.0, searchFrom = Date()
        /// Since when there's been just one person it could be, though they don't look alike.
        var loneSince: Date?, loneAt = Date.distantPast
        /// The angle of view to widen to while looking for them, once it has started.
        var widenTo: Double?
        /// Since when their landmarks have been hidden and only their outline shows.
        var headAt: Date?

        /// Whether tracking has the camera moving, or may have.
        var moving: Bool { sentPan != 0 || sentTilt != 0 || sentZoom != 0 || returning || returningZoom }
    }

    @Published private(set) var sessions: [UUID: Session] = [:]

    private var feeds: [UUID: AnyCancellable] = [:]
    private var cameras: [UUID: PTZCamera] = [:]
    private var pictures: [UUID: CameraPicture] = [:]
    private var busy: Set<UUID> = []
    private var waiters: [UUID: [(String?) -> Void]] = [:]
    private var timer: Timer?
    // Concurrent, so cameras tracking at once each get their own frames looked at; `busy` keeps
    // one frame per camera in flight.
    private let vision = DispatchQueue(label: "cuevideo.tracker", qos: .userInitiated, attributes: .concurrent)

    private var ptz: PTZController { Booth.shared.ptz }
    private var config: CueConfig { Booth.shared.store.config }

    private init() {}

    /// Hooks the tracker to the camera controls. Called once at launch.
    func attach() {
        ptz.onManualMove = { [weak self] id in self?.stop(id) }
        ptz.onManualZoom = { [weak self] id in self?.manualZoom(id) }
        ptz.onDriveTiming = { [weak self] id, t in self?.sessions[id]?.lastDrive = t }
    }

    /// Cameras driven over VISCA, whose motion tracking works out from what it sent.
    private func isVISCA(_ id: UUID) -> Bool { (cameras[id]?.proto ?? .canonXC) != .canonXC }

    /// The speeds a camera has, if it has only a few and they're known.
    private func steps(_ id: UUID) -> DriveSteps? { cameras[id]?.proto == .birdDog ? .birdDogP200 : nil }

    func isTracking(_ id: UUID) -> Bool { sessions[id] != nil }

    /// Start following someone on a camera. `point` (0 to 1, top left) picks the person
    /// nearest it; without one, the person nearest the middle. `size` frames them as that
    /// shot; without one, as whichever shot the camera is closest to now. `done` gets nil
    /// once someone is found, or the reason no one was.
    /// `person` follows someone labelled in the last stage scan, by name, wherever they are in the shot.
    func start(_ camera: PTZCamera, at point: CGPoint? = nil, size: ShotSize? = nil, person: String? = nil, done: ((String?) -> Void)? = nil) {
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
        if steps(camera.id) != nil { look(camera.id) }   // nothing moves until this answers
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
        guard let s = sessions[id] else { return }
        sessions[id] = nil
        feeds[id] = nil
        busy.remove(id)
        cameras[id] = nil
        pictures.removeValue(forKey: id)?.release()
        if s.sentPan != 0 || s.sentTilt != 0 || s.returning { ptz.trackDrive(pan: 0, tilt: 0, camera: id) }
        if s.sentZoom != 0 || s.returningZoom { ptz.trackZoom(0, camera: id) }
        finish(id, "Tracking was stopped.")
        if sessions.isEmpty { timer?.invalidate(); timer = nil }
    }

    func stopAll() { for id in sessions.keys { stop(id) } }

    /// The volunteer (or Claude) zoomed: stop holding the old size for a moment, then hold the new one.
    private func manualZoom(_ id: UUID) {
        guard var s = sessions[id] else { return }
        s.manualZoomAt = Date()
        s.zooming = false
        s.sentZoom = 0
        s.returningZoom = false   // theirs now: stopping the way back mustn't stop it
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
                // Couldn't look: no news, so nothing to go after. If it goes on, `tick` stops the
                // camera, as when the picture stops coming in.
                if let people { self.update(id, people) }
            }
        }
    }

    /// People in a frame, with their landmarks where Vision can see them. Nil if it couldn't
    /// look, which isn't the same as no one being there.
    static func detect(_ img: CGImage) -> [TrackedPerson]? {
        let pose = VNDetectHumanBodyPoseRequest()
        let rects = VNDetectHumanRectanglesRequest()
        rects.upperBodyOnly = true
        let faceFinder = VNDetectFaceRectanglesRequest()
        do { try VNImageRequestHandler(cgImage: img).perform([pose, rects, faceFinder]) } catch { return nil }
        // Only faces big enough to be a close shot: small ones are the pose's job, and more
        // likely to be a picture on the wall.
        var faces = (faceFinder.results ?? []).filter { $0.confidence >= 0.5 && $0.boundingBox.height >= 0.12 }
            .map { CGRect(x: $0.boundingBox.minX, y: 1 - $0.boundingBox.maxY, width: $0.boundingBox.width, height: $0.boundingBox.height) }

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
        faces = TrackedPerson.match(faces, to: &found)
        // People too small or turned away for landmarks still show as a body: follow them by
        // their outline (no shot size or zoom from these).
        for r in rects.results ?? [] where r.confidence > 0.3 {
            let b = r.boundingBox
            let box = CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
            if let i = found.firstIndex(where: { $0.box.intersects(box) && box.contains($0.eye) }) { found[i].rect = box; continue }
            // An outline with a face in it has a real head position after all.
            if let i = faces.firstIndex(where: { box.contains(CGPoint(x: $0.midX, y: $0.midY)) }) {
                var p = TrackedPerson.from(face: faces.remove(at: i))
                p.box = box; p.rect = box; p.faceOnly = false
                found.append(p)
                continue
            }
            found.append(TrackedPerson(box: box, core: box, eye: CGPoint(x: box.midX, y: box.minY + box.height * 0.12), scale: nil, outline: true))
        }
        found += faces.map(TrackedPerson.from(face:))
        // What each person looks like (the biggest few in the shot), to tell them apart.
        let biggest = found.indices.sorted { found[$0].box.width * found[$0].box.height > found[$1].box.width * found[$1].box.height }
        for i in biggest.prefix(6) { found[i].appearance = Appearance.of(img, box: found[i].box) }
        return found
    }

    private func update(_ id: UUID, _ people: [TrackedPerson]) {
        guard var s = sessions[id] else { return }
        let now = Date()
        let everyone = people
        // A face with no body to it only counts when there's no one else to follow. On a P200,
        // that's no one it could be: a plant that passes for a tiny body mustn't hide the face.
        let known = steps(id) == nil ? nil : s.headSize
        // Someone gone a while may be much further off by now.
        let least = now.timeIntervalSince(s.lastSeen) > 2 ? 0.25 : 0.4
        let bodies = people.filter { !$0.faceOnly && Self.rightSize(scale: $0.scale, fov: s.fov, known: known, least: least) }
        let people = bodies.isEmpty ? people : bodies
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
        let few = steps(id) != nil
        let candidates = people.map { p in
            var c = IdentityMatch.Candidate(position: dist(p.core.center, last.core.center),
                                            appearance: s.gallery.isEmpty ? nil : p.appearance?.distance(to: s.gallery))
            if few {
                // A plant or a coat can pass for a tiny person: never them if the size is far out.
                if !Self.rightSize(scale: p.scale, fov: s.fov, known: s.headSize, least: least) { c.position = .infinity }
                // Nothing to judge the size by: only right where they just were.
                else if p.scale == nil, !p.outline, s.headSize != nil, gone > 0.7 || dist(p.eye, last.eye) > 0.15 { c.position = .infinity }
                // Out of sight a while, and the camera has moved: anywhere in the picture will
                // do, for someone who looks like them.
                else if gone > 1, let look = c.appearance, let limit = IdentityMatch.Model(own: s.ownLook, others: s.otherLook).limit, look <= limit {
                    c.position = min(c.position, reach * 0.99)
                }
            }
            return c
        }
        var choice = IdentityMatch.choose(candidates, reach: reach, gone: gone, model: .init(own: s.ownLook, others: s.otherLook))
        // After a gap, being nearest isn't enough: it's their look, or being the only one there.
        if few, gone > 0.7, case .take(_, sure: false) = choice { choice = .wait }
        if few, gone > 0.7, choice == .wait {
            // Across the room, or in other light, they don't look like they did close up. Just
            // one person there, the right size, for most of a second: it's them.
            let could = Self.couldBe(everyone, fov: s.fov, known: s.headSize, least: least)
            if could.count == 1 {
                if could[0].scale != nil || s.headSize == nil, let one = people.firstIndex(where: { $0.eye == could[0].eye }) {
                    // Steadily there, not a flicker now and then.
                    if s.loneSince == nil || now.timeIntervalSince(s.loneAt) > 0.4 { s.loneSince = now }
                    s.loneAt = now
                    if now.timeIntervalSince(s.loneSince!) > 0.7 { choice = .take(one, sure: false) }
                }
            } else if could.count > 1 { s.loneSince = nil }
        }
        if case let .take(i, sure) = choice {
            var next = people[i]
            if s.wentTo != nil {
                s.wentTo = nil; s.loneSince = nil
            }
            if few, gone > 1 {
                // Found again: stop, and start afresh from here.
                hold(&s)
                s.headAt = nil; s.inOutline = nil
                s.eye = nil; s.scale = nil; s.lastEye = nil
                s.walkW = 0; s.walkSpeed = 0; s.walkWY = 0; s.walkSpeedY = 0; s.moveX = 0; s.moveY = 0; s.imgVX = 0; s.imgVY = 0
            }
            if few {
                if !next.outline, let r = next.rect { s.inOutline = (next.eye, r, now) }
                else if next.outline, let o = s.inOutline, now.timeIntervalSince(o.at) < 3 {
                    next.eye = TrackedPerson.eye(in: next.box, from: (o.eye, o.rect))
                    next.outline = false
                }
            }
            // Arms up or across the body can hide the landmarks for a moment, leaving only an
            // outline whose middle shifts with the arms. For that moment keep the head where it
            // was last really seen; after it, follow the outline as before.
            if next.outline, !last.outline || s.headAt != nil {
                if s.headAt == nil { s.headAt = now }
                if now.timeIntervalSince(s.headAt!) < 0.8 { next.eye = last.eye; next.core = last.core; next.outline = last.outline }
            } else { s.headAt = nil }
            // With only a few speeds, there's no gliding through that moment: a head held still
            // while the camera turns looks like someone walking, and sends it off after them.
            // Finish the move for an instant, then stand still until they're really seen.
            if steps(id) != nil, let from = s.headAt, now.timeIntervalSince(from) < 0.8 {
                s.lastSeen = now
                s.phase = .following
                if now.timeIntervalSince(from) > 0.15 { hold(&s) }
                sessions[id] = s
                return
            }
            learn(&s, next, candidates, i, sure: sure, reach: reach, gone: gone, now: now)
            s.target = next
            s.lastSeen = now
            s.wentBack = false
            s.widenTo = nil
            if s.fovKnown, let n = next.scale { let d = n * s.fov; s.headSize = s.headSize.map { $0 + (d - $0) * 0.08 } ?? d }
            s.phase = .following
            let o = s.eye ?? next.eye
            s.eye = CGPoint(x: o.x + (next.eye.x - o.x) * 0.5, y: o.y + (next.eye.y - o.y) * 0.4)
            if let n = next.scale { s.scale = s.scale.map { $0 + (n - $0) * 0.08 } ?? n }
            if let z = next.size { s.seen = z }
            // Until it's said how far it's zoomed in, there's no telling how far a move would go.
            if !few || s.fovKnown { steer(&s, next) } else { hold(&s) }
        } else {
            // A camera whose slowest tilt crosses a tight shot in a second or two can't be left
            // running on old news as long as one that glides.
            if few, gone > 0.3 { search(&s, gone: gone) }
            else if gone > 0.6 { hold(&s) }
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
        let latency = tune.latency ?? 0.45     // the preview picture (and Vision) run about this far behind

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
            // A P200's picture shows a change of speed about 0.15 to 0.3 s after it's sent.
            let v = steps(s.camera) == nil
                ? Self.sentSpeed(s.sentLog, from: ta.addingTimeInterval(-0.4), to: ta.addingTimeInterval(-0.1))
                : Self.sentSpeed(s.sentLog, from: now.addingTimeInterval(-0.42), to: now.addingTimeInterval(-0.22))
            camRX = v.pan / 100 * s.gainPan / fovX
            camRY = v.tilt / 100 * s.gainTilt / fovY
        } else if before.count >= 2 {
            // Over the last three reads (about half a second), so the camera's own starts and
            // stops don't look like the person moving.
            let a = before[max(0, before.count - 3)], b = before[before.count - 1]
            let dt = b.at.timeIntervalSince(a.at)
            if dt > 0.05, dt < 1 { camRX = (b.pan - a.pan) / dt / fovX; camRY = (b.tilt - a.tilt) / dt / fovY }
        }
        let follow = steps(s.camera) == nil ? 0.2 : 0.35
        s.moveX += ((s.imgVX + camRX) - s.moveX) * follow
        s.moveY += ((camRY - s.imgVY) - s.moveY) * follow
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
        func walking(_ v: Double, _ w: inout Double, _ speed: inout Double, _ min: Double, toward: Int) -> Double {
            let d = v > min ? 1 : (v < -min ? -1 : 0)
            w = Self.walkWeight(w, moving: d, dt: dtFrame, rise: Self.walkConfirm(direction: d, bodyTurn: toward))
            if w == 0 { speed = 0; return 0 }
            if d != 0, (d > 0) == (w > 0) { speed += (v - speed) * 0.15 }
            guard (speed > 0) == (w > 0) else { return 0 }
            let a = abs(w)
            return speed * a * a * (3 - 2 * a)   // eased in and out
        }
        // A camera with only a few speeds can't follow anything slower than half its slowest:
        // on a close shot that's a lean or a sway, not a walk, and it's left to the framing.
        let slow = steps(s.camera).map { (x: $0.pan[0].speed / fovX, y: $0.tilt[0].speed / fovY) }
        let walkMin = max(tune.walkThreshold ?? 0.12, (slow?.x ?? 0) / 2)
        let walkMinY = max((tune.walkThreshold ?? 0.12) * 1.25, (slow?.y ?? 0) / 2)
        let walkVX = walking(s.moveX, &s.walkW, &s.walkSpeed, walkMin, toward: bodyDir)
        let walkVY = walking(s.moveY, &s.walkWY, &s.walkSpeedY, walkMinY, toward: 0)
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

        // The tighter the shot, the further its slowest move goes: leave more room before making one.
        let deadX = max(size.deadX, min(0.12, (slow?.x ?? 0) / 4)), deadY = max(size.deadY, min(0.1, (slow?.y ?? 0) / 8))
        // Move while they're off the mark or walking; settle once they stand still on it.
        if abs(ex) > deadX || walkingX || urgency > 0 { s.panning = true }
        else if abs(ex) < deadX * 0.5 && !walkingX { s.panning = false }
        let tiltOn = config.trackTilt
        if tiltOn, abs(ey) > deadY || walkingY { s.tilting = true }
        else if !tiltOn || (abs(ey) < deadY * 0.5 && !walkingY) { s.tilting = false }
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
        let camNowX = s.sentPan / 100 * s.gainPan / fovX, camNowY = s.sentTilt / 100 * s.gainTilt / fovY
        let rx = rate(ex, walkVX, s.panning, camNowX)
        let ry = rate(ey, walkVY, s.tilting, camNowY)
        let camX = camRX
        // Back into the camera's units: degrees a second (× 100), allowing for how it really turns.
        func units(_ r: Double, _ fov: Double, _ g: Double, _ correcting: Bool) -> Double {
            Self.cameraSpeed(raw: r * fov * 100 / max(0.05, g), correcting: correcting)
        }
        var pan = units(rx, fovX, s.gainPan, s.panning)
        var tilt = units(ry, fovY, s.gainTilt, s.tilting)
        if let st = steps(s.camera) {
            // Only a few speeds, the slowest a brisk move on a tight shot: easing means nothing
            // to it. Pick real speeds instead, counting what's been sent but not yet seen.
            let sent = Self.sentSpeed(s.sentLog, from: now.addingTimeInterval(-StepDrive.delay), to: now)
            let kp = min(1.6, (tune.correction ?? 1.2) * k)
            pan = 100 * s.stepPan.next(off: ex, moving: StepDrive.walk(walkVX, off: ex), onTheWay: sent.pan / 100 * StepDrive.delay / fovX,
                                       fov: fovX, gain: kp, on: s.panning, speeds: st.pan.map(\.speed), dt: dtFrame)
            tilt = 100 * s.stepTilt.next(off: ey, moving: StepDrive.walk(walkVY, off: ey), onTheWay: sent.tilt / 100 * StepDrive.delay / fovY,
                                         fov: fovY, gain: kp, on: s.tilting, speeds: st.tilt.map(\.speed), dt: dtFrame)
        }
        let d = s.lastDrive
        TrackLog.shared.write(String(format: "%.3f,%@,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.3f,%.2f,%.2f,%.0f,%.0f,%.2f,%d,%.3f,%.3f,%d,%.2f,%.2f,%.3f,%.1f,%.1f,%d",
            now.timeIntervalSince1970, cameras[s.camera]?.name ?? "?", eye.x, ex, ey, s.imgVX, s.moveX, camX, rx,
            s.fov, s.gainPan, pan, tilt, urgency, s.panning ? 1 : 0, box.minX, box.maxX,
            bodyDir, person.shoulderSpan.flatMap { sp in s.squareSpan.map { sp / max($0, 0.001) } } ?? -1, s.walkW,
            d?.sent.timeIntervalSince1970 ?? 0, d?.sendMs ?? -1, d?.ackMs ?? -1, d?.dropped ?? 0))

        // Hold the shot size as they come nearer or move away, calmly: only when the size has
        // been clearly wrong (over about a third) for 1.5 s, slowly, with a rest of 2 s after
        // each zoom and no reversing within 5 s, so turning, bending or nodding never sets it
        // hunting in and out.
        var zoom = 0.0
        if config.trackZoom, s.manualZoomAt == nil, let hold = s.holdScale, let sc = s.scale, person.scale != nil {
            let r = log(hold / sc)             // positive: they look too small, zoom in
            let dir = r > 0 ? 1 : -1
            if s.zooming {
                if abs(r) < 0.08 || (dir != s.zoomDir) {
                    s.zooming = false; s.zoomEnded = now; s.zoomWrongSince = nil
                }
            } else if abs(r) > (tune.zoomThreshold ?? 0.3) {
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
                let v = min(0.45, max(0.04, abs(r) * 0.3))  // faster when far off, gentle near the size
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

    /// How sure we are someone is walking, -1 to 1 (the sign is the direction), after one
    /// frame: clear movement one way (`moving`) builds it to full in `rise` seconds; no clear
    /// movement, or movement the other way, lets it fade to nothing over `fall` seconds first.
    static func walkWeight(_ w: Double, moving: Int, dt: Double, rise: Double, fall: Double = 0.6) -> Double {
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

    /// Looking for someone who's gone, with a BirdDog. If they went off one side, it carries on
    /// that way, further if need be; if not, it goes back to where it last saw them. It widens
    /// out as it looks: the zoom hold brings the shot back in once they're found, so only when
    /// that's on.
    private func search(_ s: inout Session, gone: Double) {
        // Not without knowing where it's pointing. And with tilt switched off on the way back,
        // it stops, and goes back without.
        if !s.fovKnown || (s.returning && s.returningTilt && !config.trackTilt) {
            hold(&s)
            if !s.fovKnown { return }
        }
        if s.wentTo == nil {
            // Only somewhere it has just been counts as where it last saw them. Not knowing where
            // that is, it can't come back, so it doesn't turn away either.
            if s.lastSeen.timeIntervalSince(s.lastGoodAt) > 2 { s.lastGood = nil }
            s.searchFrom = Date()
            // Where they were heading in the picture when last seen, not the smoothed place.
            s.wentTo = s.lastGood == nil ? 0 : Self.wentWhere(eyeX: s.lastEye.map { Double($0.p.x) + s.imgVX * 0.4 } ?? 0.5, walking: s.walkW)
            s.turned = 0
            s.wentBack = false
            s.widenTo = config.trackZoom ? min(45, max(s.fov, s.fov * 2.5, 40)) : s.fov
            s.panning = false; s.tilting = false; s.zooming = false
            s.stepPan = StepDrive(); s.stepTilt = StepDrive()
        }
        let dir = s.wentTo!, wide = s.widenTo!
        let turned = Self.searched(measured: s.turned, log: s.sentLog, from: s.searchFrom, to: Date())
        let pan = Double(dir) * Self.searchSpeed(gone: gone, turned: turned, wide: wide)
        // Asked every time: the setting can be switched off, or the volunteer can zoom, part way.
        let mayZoom = config.trackZoom && s.manualZoomAt == nil
        if !mayZoom, s.returningZoom { s.returningZoom = false; ptz.trackZoom(0, camera: s.camera) }
        // Off one side: out straight away. Otherwise look where they were for a moment first.
        let zoom = Self.searchZoom(gone: gone, dir: dir, fov: s.fov, wide: wide,
                                   allowed: mayZoom && s.fovKnown && s.holdScale != nil)   // with no size to go back to, it would stay wide
        send(&s, pan * 100, 0, zoom)
        if !s.wentBack, gone > (dir == 0 ? 1.5 : 10.5), let good = s.lastGood {
            // Back where they were (still wide, if it widened, or as the volunteer zoomed it).
            s.wentBack = true
            s.returning = true
            s.returningTilt = config.trackTilt
            let p = PTZPosition(pan: good.pan, tilt: config.trackTilt ? good.tilt : s.tiltNow ?? good.tilt, zoom: good.zoom)
            s.returningZoom = dir == 0 && mayZoom
            ptz.trackGo(to: p, zoom: s.returningZoom, camera: s.camera)
        }
    }

    /// Zoom while looking for them: out until it's `wide`. Not `allowed` with zoom-to-hold-size
    /// off, or once the volunteer has zoomed: then the size is theirs until the person is
    /// found (see `steer`).
    static func searchZoom(gone: Double, dir: Int, fov: Double, wide: Double, allowed: Bool) -> Double {
        allowed && fov < wide && gone > (dir == 0 ? 3 : 1) && gone < 12 ? -0.7 : 0
    }

    /// Which way someone went: off the side they were nearest, or else the way they were
    /// walking. 0 when they were in the middle and standing.
    static func wentWhere(eyeX: Double, walking: Double) -> Int {
        if eyeX < 0.22 { return -1 }
        if eyeX > 0.78 { return 1 }
        return abs(walking) > 0.5 ? (walking > 0 ? 1 : -1) : 0
    }

    /// How far it has turned looking for them, in degrees: as measured, or worked out from the
    /// speeds sent if that's further, so it still stops when the camera isn't saying where it is.
    static func searched(measured: Double, log: [(at: Date, pan: Double, tilt: Double)], from: Date, to: Date) -> Double {
        let time = to.timeIntervalSince(from)
        guard time > 0 else { return abs(measured) }
        return max(abs(measured), abs(sentSpeed(log, from: from, to: to).pan) / 100 * time)
    }

    /// How fast to turn after them, in degrees a second (one of the P200's own speeds): to a
    /// third of the wide view first, then, still gone after 6 s, to most of a whole one.
    static func searchSpeed(gone: Double, turned: Double, wide: Double) -> Double {
        guard gone < 10 else { return 0 }
        return abs(turned) < wide * (gone < 6 ? 0.35 : 0.9) ? 9 : 0
    }

    /// Whether a head this size could be theirs, from how big it has looked (in degrees):
    /// within about a half and double.
    static func rightSize(scale: Double?, fov: Double, known: Double?, least: Double = 0.4) -> Bool {
        guard let scale, let known, known > 0 else { return true }
        let r = scale * fov / known
        return r > least && r < 2.5
    }

    /// Everyone in the picture who might be them, for size. Someone whose size can't be told
    /// (only an outline, say) might be, so with them there no one is alone. Something measured
    /// and far too big or small isn't them, and is often a plant or a coat.
    static func couldBe(_ people: [TrackedPerson], fov: Double, known: Double?, least: Double) -> [TrackedPerson] {
        people.filter { rightSize(scale: $0.scale, fov: fov, known: known, least: least) }
    }

    private func hold(_ s: inout Session) {
        s.panning = false; s.tilting = false; s.zooming = false
        s.stepPan = StepDrive(); s.stepTilt = StepDrive()
        send(&s, 0, 0, 0)
        // `send` only sends changes, and on the way back the speeds are already 0.
        // Cut short, it hasn't been back: if they're still gone it sets off again.
        if s.returning { s.returning = false; s.wentBack = false; ptz.trackDriveRaw(pan: 0, tilt: 0, camera: s.camera) }
        if s.returningZoom { s.returningZoom = false; ptz.trackZoom(0, camera: s.camera) }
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
            s.returningZoom = false   // this replaces it
            ptz.trackZoom(zoom, camera: s.camera)
        }
    }

    /// Stops a camera whose picture has stopped coming in, so it never drifts on old frames.
    private func tick() {
        let now = Date()
        for id in sessions.keys { if steps(id) != nil { look(id) } else if isVISCA(id) { readZoom(id) } else { poll(id) } }
        // Standing still, there's nothing to stop, but it isn't following anyone any more.
        for (id, var s) in sessions where now.timeIntervalSince(s.lastFrame) > 0.6 && (s.moving || s.phase == .following) {
            if s.moving { hold(&s) }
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

    /// A BirdDog answers straight away even while it's moving, so its zoom is read all the
    /// time (a wrong angle of view makes someone standing still look like they're walking),
    /// and so is where it is while it can see them.
    private func look(_ id: UUID) {
        ptz.readPosition(camera: id) { [weak self] p in
            guard let self, let p, p.zoom > 50, self.sessions[id] != nil else { return }
            self.sessions[id]?.fov = Double(p.zoom) / 100
            self.sessions[id]?.fovAt = Date()
        }
        ptz.readShotPosition(camera: id) { [weak self] p in
            guard let self, let p, let s = self.sessions[id] else { return }
            self.sessions[id]?.tiltNow = p.tilt
            if s.wentTo != nil, let from = s.lastGood { self.sessions[id]?.turned = Double(p.pan - from.pan) / VISCAUnits.birdDogP200().countsPerDegree }
            guard s.phase == .following, Date().timeIntervalSince(s.lastSeen) < 0.15 else { return }
            self.sessions[id]?.lastGood = p
            self.sessions[id]?.lastGoodAt = Date()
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

/// Following with a camera that has only a few speeds, on one axis: holds the speeds either
/// side of the one wanted and changes between them as the person drifts off the mark and
/// back, rather than asking for speeds in between that it doesn't have.
struct StepDrive {
    /// Seconds from sending a speed to seeing it in the picture and acting on that.
    static let delay = 0.3
    /// Degrees a second now, signed; always 0 or one of the camera's speeds.
    private(set) var speed = 0.0
    private var since = 1.0

    /// Their walking speed, as far as it's still worth following. Someone falling behind the
    /// camera has stopped or turned round: carrying on at the speed they were walking takes
    /// the shot right off them.
    static func walk(_ v: Double, off: Double) -> Double {
        guard v * off < 0 else { return v }
        return v * min(1, max(0, 1 - (abs(off) - 0.02) / 0.06))
    }

    /// `off`: how far off the mark they are in the picture; `onTheWay`: how much of that the
    /// speeds already sent will take up; `moving`: how fast they're walking. All in frames
    /// (a second), positive right or up. `fov` is the frame in degrees.
    mutating func next(off: Double, moving: Double, onTheWay: Double, fov: Double, gain: Double,
                       on: Bool, speeds: [Double], dt: Double) -> Double {
        since += dt
        let left = off + moving * Self.delay - onTheWay
        // Up to two and a half times as hard as they near the edge.
        let push = gain * (1 + 1.5 * min(1, max(0, (abs(left) - 0.15) / 0.15)))
        let want = (moving + push * left) * fov
        guard on, want != 0 else { return set(0) }
        let dir = want > 0 ? 1.0 : -1.0, size = abs(want), ahead = left * dir
        // Never turn straight round: stop first, and look.
        if speed * dir < 0 { return set(0) }
        // Having just stopped for someone standing still, wait until the picture shows it
        // before correcting again, or on a tight shot it nudges back and forth for ever.
        if speed == 0, moving == 0, abs(left) < 0.15, since < Self.delay + 0.1 { return 0 }
        let low = speeds.last { $0 <= size } ?? 0
        let high = speeds.first { $0 > size } ?? low
        let now = abs(speed)
        // How far the faster of the two goes in one look at the picture: closer than that is on the mark.
        let band = max(0.02, high * dt / fov / 2)
        var pick: Double
        if now == high { pick = ahead > band ? high : low }
        else if now == low { pick = ahead > band * 2 ? high : low }
        else { pick = ahead > band ? high : low }
        // Up through the speeds one at a time, a moment on each. Down straight away.
        if pick > now {
            if since < 0.12 { return speed }
            pick = min(pick, speeds.first { $0 > now } ?? pick)
        }
        return set(pick * dir)
    }

    private mutating func set(_ v: Double) -> Double {
        if v != speed { speed = v; since = 0 }
        return speed
    }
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
            let head = "time,camera,eye_x,err_x,err_y,picture_vx,person_vx,camera_vx_then,want_vx,fov_deg,pan_gain,pan_sent,tilt_sent,edge_urgency,panning,box_min_x,box_max_x,body_turn,shoulder_share,walk_sure,drive_out_time,drive_queue_ms,drive_ack_ms,drives_replaced\n"
            FileManager.default.createFile(atPath: url.path, contents: Data(head.utf8))
            handle = try? FileHandle(forWritingTo: url)
            handle?.seekToEndOfFile()
            lines = 0
        }
        handle?.write(Data((line + "\n").utf8))
        lines += 1
    }
}
