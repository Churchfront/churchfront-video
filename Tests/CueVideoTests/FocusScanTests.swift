import XCTest
@testable import CueVideo

/// The scanning autofocus against a pretend PTZOptics lens with the timing measured at River
/// Run: slowest focus speed 30 units a second, position answers within 20 ms, the picture
/// half a second late, 30 frames a second (every frame scored), and a sharp band about 25 units wide.
final class FocusScanTests: XCTestCase {

    struct Run { var final: Int?; var failed: String?; var seconds: Double; var finalScoreShare: Double; var measured: Double? = nil }

    func simulate(peak: Int, start: Int, quickRate: Double = 300, lag: Double = 0.17, brainLag: Double = 0.17,
                  end: Int = 6000, noise: Double = 0.03, band: Double = 15, touchUp: Bool = false, trace: Bool = false) -> Run {
        var brain = FocusScanBrain()
        brain.lag = brainLag
        var seed: UInt64 = UInt64(peak &* 31 &+ start)
        func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 11) / Double(1 << 53) }
        func sharp(_ p: Double) -> Double {
            let d = p - Double(peak)
            return 20 + 200 / (1 + (d / band) * (d / band)) + 40 / (1 + (d / 400) * (d / 400))
        }
        // Lens: drive speed (units/s, signed) or a target it runs to.
        var pos = Double(start), velocity = 0.0, target: Double?
        var history: [(t: Double, p: Double)] = [(0, pos)]
        func past(_ t: Double) -> Double {
            if t <= 0 { return history[0].p }
            return history.last { $0.t <= t }?.p ?? pos
        }
        // Each VISCA speed step about 1.9 times the last, from 30 at the slowest; quickRate
        // is what speed 5 runs at on this pretend lens.
        func rate(_ v: Int) -> Double {
            guard v != 0 else { return 0 }
            let r = abs(v) == 1 ? 30 : quickRate * pow(1.9, Double(abs(v) - 5))
            return v > 0 ? r : -r
        }
        var final: Int?, failed: String?
        func obey(_ cmds: [FocusScanBrain.Command]) {
            for c in cmds {
                if trace { print(String(format: "%6.2f pos %5.0f  ", t, pos), c) }
                switch c {
                case .drive(let v): velocity = rate(v); target = nil
                case .go(let p): target = Double(p); velocity = 0
                case .done(let p): final = p
                case .failed(let w): failed = w; final = Int(target ?? pos)
                }
            }
        }
        var t = 0.0
        obey(touchUp ? brain.startTouchUp(at: 0, position: start) : brain.start(at: 0, position: start))
        let dt = 0.005
        var nextRead = 0.03, nextFrame = 0.02
        while t < 40, final == nil {
            t += dt
            if let g = target {
                let step = 800 * dt
                pos = abs(g - pos) <= step ? g : pos + (g > pos ? step : -step)
            } else {
                pos += velocity * dt
            }
            pos = max(0, min(Double(end), pos))
            history.append((t, pos))
            if t >= nextRead { nextRead = t + 0.03; obey(brain.position(Int(pos.rounded()), at: t + 0.017)) }
            if t >= nextFrame, final == nil {
                nextFrame = t + 1.0 / 30
                let s = sharp(past(t - lag)) * (1 + (rnd() - 0.5) * 2 * noise)
                obey(brain.frame(s, at: t))
            }
        }
        let landed = final ?? Int(pos)
        return Run(final: final, failed: failed, seconds: t, finalScoreShare: sharp(Double(landed)) / sharp(Double(peak)), measured: brain.measuredLag)
    }

    func check(_ r: Run, peak: Int, within: Int = 6, seconds: Double = 15, _ what: String) {
        print(String(format: "FOCUSRUN %@: landed %d (peak %d) in %.1f s, %.0f%% sharp", what, r.final ?? -1, peak, r.seconds, r.finalScoreShare * 100))
        XCTAssertNil(r.failed, "\(what): \(r.failed ?? "")")
        XCTAssertNotNil(r.final, "\(what): never finished")
        if let f = r.final { XCTAssertLessThanOrEqual(abs(f - peak), within, "\(what): landed \(f), peak \(peak), \(String(format: "%.1f", r.seconds)) s") }
        XCTAssertLessThan(r.seconds, seconds, "\(what): took \(r.seconds) s")
        XCTAssertGreaterThan(r.finalScoreShare, 0.9, "\(what): \(r.finalScoreShare) of best sharpness")
    }

    func testAlreadyInFocusStaysInFocus() {
        check(simulate(peak: 3000, start: 3004), peak: 3000, "in focus")
    }

    func testOutOfFocusEitherWay() {
        check(simulate(peak: 3000, start: 3300), peak: 3000, "300 past")
        check(simulate(peak: 3000, start: 2650), peak: 3000, "350 short")
        check(simulate(peak: 1200, start: 2900), peak: 1200, seconds: 20, "far off")
    }

    func testTheLagCancelsOutWhateverItReallyIs() {
        check(simulate(peak: 2500, start: 2800, lag: 0.3), peak: 2500, "lag 0.3")
        check(simulate(peak: 2500, start: 2800, lag: 0.1), peak: 2500, "lag 0.1")
        check(simulate(peak: 2500, start: 2200, lag: 0.4), peak: 2500, "lag 0.4")
    }

    func testDifferentQuickSpeeds() {
        check(simulate(peak: 2500, start: 2900, quickRate: 150), peak: 2500, "slow lens")
        check(simulate(peak: 2500, start: 2900, quickRate: 700), peak: 2500, "fast lens")
    }

    func testWiderBandAtAWideZoom() {
        check(simulate(peak: 2000, start: 2300, band: 80), peak: 2000, within: 15, "wide zoom")
    }

    func testSharpestNearTheLensEnd() {
        check(simulate(peak: 5900, start: 5500, end: 6000), peak: 5900, within: 8, seconds: 20, "near the end")
    }

    func testNoisyPicture() {
        for p in [1500, 3500] {
            check(simulate(peak: p, start: p + 250, noise: 0.08), peak: p, within: 10, "noisy \(p)")
        }
    }

    func testOneBadFrameDoesNotDecide() {
        XCTAssertEqual(PictureFocus.trimmedMean([10, 11, 12, 90]), 11.5)
    }

    func testTouchUpAfterAZoomIsQuick() {
        for off in [-60, -25, 0, 30, 70] {
            check(simulate(peak: 3000, start: 3000 + off, touchUp: true), peak: 3000, seconds: 5, "touch-up \(off)")
        }
        // Not close after all: it still finds focus.
        check(simulate(peak: 3000, start: 3600, touchUp: true), peak: 3000, "touch-up far")
    }

    func testItMeasuresTheRealPictureDelay() {
        for real in [0.1, 0.17, 0.3] {
            let r = simulate(peak: 2500, start: 2800, lag: real)
            let m = r.measured ?? -1
            print(String(format: "FOCUSRUN delay: real %.2f, measured %.3f", real, m))
            XCTAssertEqual(m, real, accuracy: 0.05, "real delay \(real)")
        }
    }
}
