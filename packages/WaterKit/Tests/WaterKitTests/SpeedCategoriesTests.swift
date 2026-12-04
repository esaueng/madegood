import Foundation
import Testing

@testable import WaterKit

/// 1 Hz fixes along a line through (0, 0) heading east, with Doppler speed `speed(t)`.
/// `position(t)` is the signed distance east, m, so out-and-back runs are easy to build.
/// Course follows the direction of travel: 90° east, 270° back west.
private func fixes(
    _ range: ClosedRange<Int>, speed: (Double) -> Double, position: ((Double) -> Double)? = nil,
    originLongitude: Double = 0
) -> [GPSFix] {
    var along = 0.0
    var previous: (t: Double, v: Double)?
    return range.map { second in
        let t = Double(second)
        let v = speed(t)
        if let previous { along += (previous.v + v) / 2 * (t - previous.t) }
        previous = (t, v)
        let x = position?(t) ?? along
        let course = position.map { $0(t + 0.5) - $0(t - 0.5) >= 0 ? 90.0 : 270.0 } ?? 90
        let point = Geo.destination(lat: 0, lon: originLongitude, bearing: x >= 0 ? 90 : 270, distance: abs(x))
        return GPSFix(
            t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: v, course: course)
    }
}

/// A slowdown of `depth` m/s at `t0`, 3 s either side: 3 × depth metres of Doppler distance.
private func dip(_ t: Double, at t0: Double, depth: Double = 4) -> Double {
    depth * max(0, 1 - abs(t - t0) / 3)
}

/// Back and forth along the east-west line: leg i lasts `seconds` at `legs[i]` m/s,
/// heading east on even legs and west on odd ones, slowing by half through each turn.
private func shuttle(_ legs: [Double], seconds: Int = 30) -> [GPSFix] {
    let length = Double(seconds)
    func speed(_ t: Double) -> Double {
        let leg = min(legs.count - 1, Int(t / length))
        let turn = (t / length).rounded() * length
        let slowdown = turn > 0 && turn < Double(legs.count) * length ? 0.5 * max(0, 1 - abs(t - turn) / 3) : 0
        return legs[leg] * (1 - slowdown)
    }
    var x = 0.0
    var previous: (t: Double, v: Double)?
    return (0...(legs.count * seconds)).map { second in
        let t = Double(second)
        let leg = min(legs.count - 1, second / seconds)
        let direction = leg.isMultiple(of: 2) ? 1.0 : -1.0
        let v = speed(t)
        if let previous { x += direction * (previous.v + v) / 2 * (t - previous.t) }
        previous = (t, v)
        let point = Geo.destination(lat: 0, lon: 0, bearing: x >= 0 ? 90 : 270, distance: abs(x))
        return GPSFix(
            t: t, latitude: point.lat, longitude: point.lon, horizontalAccuracy: 5, speed: v,
            course: direction > 0 ? 90 : 270)
    }
}

private func close(_ a: Double?, _ b: Double, _ tolerance: Double = 1e-6) -> Bool {
    guard let a else { return false }
    return abs(a - b) <= tolerance
}

private func close(_ a: ClosedRange<Double>?, _ b: ClosedRange<Double>, _ tolerance: Double = 1e-6) -> Bool {
    guard let a else { return false }
    return abs(a.lowerBound - b.lowerBound) <= tolerance && abs(a.upperBound - b.upperBound) <= tolerance
}

private func windsurfReplay(_ fixes: [GPSFix]) -> SessionReplay {
    SessionReplay(
        track: Track(sessionId: UUID(), sport: .windsurfing, startedAt: Date(timeIntervalSince1970: 0), gps: fixes))
}

@Suite struct SpeedCategoriesTests {
    @Test func steadySpeedFillsEveryCategoryExceptAlphaAndFiveRuns() {
        // Long enough for the 1 h window and for the tracker to drop old fixes.
        let c = SpeedCategories.analyze(fixes(0...6000, speed: { _ in 5 }))
        #expect(close(c.peak2s?.speed, 5))
        #expect(close(c.best10s?.speed, 5))
        // One straight run is one run.
        #expect(c.best5x10s == nil)
        #expect(c.best5x10sRanges.isEmpty)
        #expect(close(c.best100m?.speed, 5))
        #expect(close(c.best100m?.range, 0...20))
        #expect(close(c.best500m?.speed, 5))
        #expect(close(c.nauticalMile?.speed, 5))
        // Exact ties keep the earliest span, which may end between fixes.
        #expect(close(c.nauticalMile?.range, 0...370.4))
        #expect(close(c.hour?.speed, 5))
        #expect(close(c.hour?.range, 0...3600))
        // A straight line never comes back within 50 m.
        #expect(c.alpha500 == nil)
    }

    @Test func distanceStartIsInterpolatedWhileAccelerating() {
        // v = t, so distance is t²/2: 200 m by t = 20. The fastest 100 m ends at 20 s and
        // starts where t²/2 = 100, at √200 s, between fixes.
        let c = SpeedCategories.analyze(fixes(0...20, speed: { $0 }))
        let start = 200.0.squareRoot()
        #expect(close(c.best100m?.range, start...20))
        #expect(close(c.best100m?.speed, 100 / (20 - start)))
        #expect(c.best500m == nil)
        #expect(c.nauticalMile == nil)
        // Mean of v = t over [10, 20].
        #expect(close(c.best10s?.speed, 15))
        #expect(close(c.peak2s?.speed, 19))
        #expect(c.hour == nil)
        #expect(c.best5x10s == nil)
    }

    @Test func nauticalMileSpansASpeedChange() {
        // 4 m/s to t = 1000, 8 m/s from t = 1001 to 1101. Back from 1101: 800 m to 1001,
        // 6 m over the change, then 1046 m at 4 m/s, which starts at 738.5 s. The first
        // 500 m wholly at 8 m/s (62.5 s) starts at 1001 s and ends between fixes.
        let c = SpeedCategories.analyze(fixes(0...1101, speed: { $0 <= 1000 ? 4 : 8 }))
        #expect(close(c.nauticalMile?.range, 738.5...1101))
        #expect(close(c.nauticalMile?.speed, 1852 / 362.5))
        #expect(close(c.best500m?.speed, 8))
        #expect(close(c.best500m?.range, 1001...1063.5))
    }

    // MARK: - Windows between fixes (review #7)

    @Test func timeWindowsMayStartAndEndBetweenFixes() {
        // Review regression: speeds 4, 10, 10, 4 at 1 Hz. The best 2 s is 0.5–2.5 s, where
        // speed is 7 m/s at both edges: 9.25 m/s. Windows ending at a fix gave 8.5.
        let short = [4.0, 10, 10, 4].enumerated().map { GPSFix(t: Double($0), latitude: 0, longitude: 0, speed: $1) }
        let best2s = SpeedProfile(short).bestWindow(2)
        #expect(close(best2s?.speed, 9.25, 1e-12))
        #expect(close(best2s?.range, 0.5...2.5, 1e-12))
        // 4 m/s at t = 0 and 11, 10 m/s between: 9.85 over 0.5–10.5 s (fix-ended: 9.70).
        let long = (0...11).map {
            GPSFix(t: Double($0), latitude: 0, longitude: 0, speed: $0 == 0 || $0 == 11 ? 4 : 10)
        }
        let best10s = SpeedProfile(long).bestWindow(10)
        #expect(close(best10s?.speed, 9.85, 1e-12))
        #expect(close(best10s?.range, 0.5...10.5, 1e-12))
        // Live and session detail use the same search.
        let replay = SessionReplay(
            track: Track(
                sessionId: UUID(), sport: .kayak, startedAt: Date(timeIntervalSince1970: 0),
                gps: fixes(0...11, speed: { $0 == 0 || $0 == 11 ? 4 : 10 })))
        #expect(close(replay.metrics.maxSpeed10s, 9.85, 1e-12))
        #expect(close(replay.metrics.maxSpeed10sRange, 0.5...10.5, 1e-12))
    }

    @Test func distanceSpansMayStartAndEndBetweenFixes() {
        // Review regression: the same 4–10–4 shape. The fastest 100 m runs from 1 − a to
        // 10 + a, where speed is 10 − 6a at both ends and 90 + 2a(10 − 3a) = 100 m:
        // a = (20 − √160) / 12, about 9.780 m/s (ending at a fix gave 9.677).
        let c = SpeedCategories.analyze(fixes(0...11, speed: { $0 == 0 || $0 == 11 ? 4 : 10 }))
        let a = (20 - 160.0.squareRoot()) / 12
        #expect(close(c.best100m?.range, (1 - a)...(10 + a), 1e-9))
        #expect(close(c.best100m?.speed, 100 / (9 + 2 * a), 1e-9))
    }

    @Test func hourMayStartAndEndBetweenFixes() {
        // Review regression: 4 m/s at t = 0 and 3601, 10 m/s between. The best hour is
        // 0.5–3600.5 s: 9.999583 m/s (ending at a fix gave 9.999167).
        let c = SpeedCategories.analyze(fixes(0...3601, speed: { $0 == 0 || $0 == 3601 ? 4 : 10 }))
        #expect(close(c.hour?.speed, 35998.5 / 3600, 1e-9))
        #expect(close(c.hour?.range, 0.5...3600.5, 1e-9))
    }

    @Test func windowSearchesMatchABruteForceOracle() {
        // Irregular fixes and speeds from a fixed pseudo-random sequence. A fine grid can
        // only approach the exact best from below.
        var state: UInt64 = 0x2545_F491_4F6C_DD1D
        func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        var time = 0.0
        var route: [GPSFix] = []
        while time < 120 {
            route.append(GPSFix(t: time, latitude: 0, longitude: 0, speed: 4 + 8 * next()))
            time += 0.6 + 0.8 * next()
        }
        let profile = SpeedProfile(route)
        let step = 0.0005
        for window in [2.0, 10.0] {
            var grid = -Double.infinity
            var start = 0.0
            while start + window <= route[route.count - 1].t {
                if let area = profile.integral(from: start, to: start + window, maxGap: window) {
                    grid = max(grid, area / window)
                }
                start += step
            }
            let exact = profile.bestWindow(window)?.speed ?? 0
            #expect(exact >= grid - 1e-9)
            #expect(exact - grid < 1e-4)
        }
        // 100 m: for each end on the grid, find the start by bisection.
        var fastest = 0.0
        var end = route[0].t
        while end <= route[route.count - 1].t {
            if let total = profile.integral(from: route[0].t, to: end, maxGap: 10), total >= 100 {
                var low = route[0].t
                var high = end
                for _ in 0..<60 {
                    let mid = (low + high) / 2
                    if (profile.integral(from: mid, to: end, maxGap: 10) ?? 0) >= 100 { low = mid } else { high = mid }
                }
                fastest = max(fastest, 100 / (end - low))
            }
            end += step * 4
        }
        let exact = SpeedCategories.analyze(route).best100m?.speed ?? 0
        #expect(exact >= fastest - 1e-9)
        #expect(exact - fastest < 1e-3)
    }

    // MARK: - Runs and 5 × 10 s (review #3)

    @Test func oneStraightRunCountsOnceForFiveByTen() {
        // Review regression: 60 s straight at 12 m/s scored a five-run average of 12 m/s.
        let c = SpeedCategories.analyze(fixes(0...60, speed: { _ in 12 }))
        #expect(close(c.best10s?.speed, 12))
        #expect(c.best5x10s == nil)
        #expect(c.best5x10sRanges.isEmpty)
    }

    @Test func fiveByTenTakesTheBestTenSecondsOfFiveRuns() {
        // Six runs between gybes at 8–13 m/s: the five fastest average 11 m/s, one
        // window inside each of the last five runs.
        let c = SpeedCategories.analyze(shuttle([8, 9, 10, 11, 12, 13]))
        #expect(close(c.best5x10s, 11))
        #expect(c.best5x10sRanges.count == 5)
        for (leg, range) in zip(1...5, c.best5x10sRanges) {
            #expect(close(range.upperBound - range.lowerBound, 10, 1e-9))
            #expect(range.lowerBound >= Double(30 * leg) && range.upperBound <= Double(30 * (leg + 1)))
        }
    }

    @Test func stopsSeparateRuns() {
        // Five 20 s runs at 10 m/s on one heading, each followed by 3 s stopped.
        let c = SpeedCategories.analyze(fixes(0...114, speed: { $0.truncatingRemainder(dividingBy: 23) < 20 ? 10 : 0 }))
        #expect(close(c.best5x10s, 10))
        #expect(c.best5x10sRanges.count == 5)
    }

    @Test func aGapDoesNotSplitARun() {
        // Four 40 s runs; fixes 95–105 s are missing in the third. Either side holds a 10 s
        // window, but on the same heading it is still one run, so there are four runs.
        var route = shuttle([8, 9, 10, 11], seconds: 40)
        route.removeAll { (95...105).contains($0.t) }
        #expect(SpeedCategories.analyze(route).best5x10s == nil)
        #expect(close(SpeedCategories.analyze(shuttle([8, 9, 10, 11, 12], seconds: 40)).best5x10s, 10))
    }

    @Test func aOneFixCourseSpikeIsNotATurn() {
        // Four 40 s runs, with the course reversed at a single fix in the third. Two
        // reversed fixes in a row are a turn, which makes a fifth run.
        var route = shuttle([8, 9, 10, 11], seconds: 40)
        route[100].course = 270
        #expect(SpeedCategories.analyze(route).best5x10s == nil)
        route[101].course = 270
        #expect(SpeedCategories.analyze(route).best5x10s != nil)
    }

    @Test func courseDropoutsDoNotConfirmSpikes() {
        // Review regression: 70 s east at 10 m/s with a reversed course at 12, 24, 36 and
        // 48 s, each followed by a fix with no course. Four false turns made five runs.
        var route = fixes(0...70, speed: { _ in 10 })
        for spike in [12, 24, 36, 48] {
            route[spike].course = 270
            route[spike + 1].course = nil
        }
        #expect(SpeedCategories.analyze(route).best5x10s == nil)
        // A reversal that holds after the dropout is still a turn.
        var turned = shuttle([8, 9, 10, 11, 12])
        turned[60].course = nil
        #expect(close(SpeedCategories.analyze(turned).best5x10s, 10))
    }

    @Test func aTurnConfirmedAfterADropoutKeepsItsTime() {
        // Re-check regression: a five-leg shuttle whose last leg (120–140 s) has no course
        // from 121 to 136 s. The run still starts at 120 s, so its 10 s counts.
        var route = shuttle([10, 10, 10, 10, 10]).filter { $0.t <= 140 }
        for i in 121...136 { route[i].course = nil }
        #expect(close(SpeedCategories.analyze(route).best5x10s, 10))
    }

    @Test func stoppedFixesDoNotSlowTheDistanceSearch() {
        // Review regression: a long stop leaves a flat stretch of Doppler distance. The
        // fastest span starts at the last stopped fix, as before the search skipped it.
        let route = fixes(0...20_200, speed: { $0 < 30 || $0 > 20_030 ? 7 : 0 })
        let c = SpeedCategories.analyze(route)
        #expect(close(c.best100m?.speed, 7))
        #expect(close(c.best500m?.speed, 7))
    }

    // MARK: - Alpha (review #4)

    @Test func alphaNeedsTheEndNearTheStart() {
        // 10 m/s out east for 30 s, slowing by up to 4 m/s through the gybe, then straight
        // back. A start at s and an end fix at e are within 50 m when s + e is in 55...65,
        // and 500 m caps e − s at 51.2 s (12 m lost in the gybe). The first end fix that
        // allows 51.2 s is 54 s, from 2.8 s.
        let route = fixes(
            0...60, speed: { 10 - dip($0, at: 30) }, position: { $0 <= 30 ? 10 * $0 : 600 - 10 * $0 })
        let c = SpeedCategories.analyze(route)
        #expect(close(c.alpha500?.range, 2.8...54, 1e-9))
        #expect(close(c.alpha500?.speed, 500 / 51.2, 1e-9))
    }

    @Test func alphaMayBeShorterThan500Metres() {
        // Review regression: 200 m out, a gybe, 200 m back to the start. 388 m in 40 s.
        let route = fixes(
            0...40, speed: { 10 - dip($0, at: 20) }, position: { $0 <= 20 ? 10 * $0 : 400 - 10 * $0 })
        let c = SpeedCategories.analyze(route)
        #expect(close(c.alpha500?.range, 0...40, 1e-9))
        #expect(close(c.alpha500?.speed, 388 / 40.0, 1e-9))
        // Under 250 m is too short.
        let short = fixes(
            0...20, speed: { 10 - dip($0, at: 10) }, position: { $0 <= 10 ? 10 * $0 : 200 - 10 * $0 })
        #expect(SpeedCategories.analyze(short).alpha500 == nil)
    }

    @Test func aFullCircleIsNotAnAlpha() {
        // Review regression: 51 fixes round a 500 m circle at 10 m/s, alone and between
        // straight runs on the same heading. Start and end meet, but there is no gybe.
        let r = 500 / (2 * Double.pi)
        let metresPerDegree = Geo.earthRadius * .pi / 180
        func circle(from t0: Double, east x0: Double) -> [GPSFix] {
            (0...50).map { second in
                let phi = 10 * Double(second) / r
                return GPSFix(
                    t: t0 + Double(second), latitude: r * (1 - cos(phi)) / metresPerDegree,
                    longitude: (x0 + r * sin(phi)) / metresPerDegree, horizontalAccuracy: 5, speed: 10,
                    course: (90 - phi * 180 / .pi + 720).truncatingRemainder(dividingBy: 360))
            }
        }
        #expect(SpeedCategories.analyze(circle(from: 0, east: 0)).alpha500 == nil)
        let lead = fixes(0...29, speed: { _ in 10 })
        let exit = fixes(80...110, speed: { _ in 10 }, position: { 300 + 10 * ($0 - 80) })
        let c = SpeedCategories.analyze(lead + circle(from: 30, east: 300) + exit.dropFirst())
        #expect(c.alpha500 == nil)
        #expect(close(c.best500m?.speed, 10))
    }

    @Test func aLoopDoesNotScoreAnAlphaInItsSecondTurn() {
        // Review regression: a 1 Hz loop at 10 m/s, two 100 m straights joined by 30 m
        // semicircles. An end fix already turning away again scored an alpha (0–33 s).
        let r = 30.0
        let metresPerDegree = Geo.earthRadius * .pi / 180
        let semicircle = Double.pi * r
        let route = (0...38).map { second -> GPSFix in
            let s = 10 * Double(second)
            var (x, y, theta): (Double, Double, Double)
            if s < 100 {
                (x, y, theta) = (s, 0, 0)
            } else if s < 100 + semicircle {
                let phi = (s - 100) / r
                (x, y, theta) = (100 + r * sin(phi), r - r * cos(phi), phi)
            } else if s < 200 + semicircle {
                (x, y, theta) = (100 - (s - 100 - semicircle), 2 * r, .pi)
            } else {
                let phi = (s - 200 - semicircle) / r
                (x, y, theta) = (-r * sin(phi), r + r * cos(phi), .pi + phi)
            }
            return GPSFix(
                t: Double(second), latitude: y / metresPerDegree, longitude: x / metresPerDegree,
                horizontalAccuracy: 5, speed: 10,
                course: (90 - theta * 180 / .pi + 720).truncatingRemainder(dividingBy: 360))
        }
        #expect(SpeedCategories.analyze(route).alpha500 == nil)
    }

    @Test func twoTurnsAcrossACourseDropoutAreNotOneAlpha() {
        // Re-check regression: 20 s east at 10 m/s, 24 s north at 1.5 m/s, 20 s west at
        // 10 m/s, ending 36 m from the start. With every course, the north leg is its own
        // run and there is no alpha. Without the north courses after the first, the turn
        // still starts at 20 s, and the west heading settles more than 20 s later.
        let metresPerDegree = Geo.earthRadius * .pi / 180
        var route = (0...64).map { second -> GPSFix in
            let t = Double(second)
            let (x, y, speed, course): (Double, Double, Double, Double) =
                t < 20
                ? (10 * t, 0, 10, 90)
                : t < 44 ? (200, 1.5 * (t - 20), 1.5, 0) : (200 - 10 * (t - 44), 36, 10, 270)
            return GPSFix(
                t: t, latitude: y / metresPerDegree, longitude: x / metresPerDegree, horizontalAccuracy: 5,
                speed: speed, course: course)
        }
        #expect(SpeedCategories.analyze(route).alpha500 == nil)
        for i in 21...43 { route[i].course = nil }
        #expect(SpeedCategories.analyze(route).alpha500 == nil)
    }

    @Test func alphaInterpolatesAcrossTheAntimeridian() {
        // Review regression: out and back at 12 m/s, 12 m lost in the gybe. The best alpha
        // ends at 50 s and starts at 7.33 s, 88 m out, between fixes at 84 m and 96 m.
        // The antimeridian is put at 90 m, between those two.
        let origin = 180 - 90 / (Geo.earthRadius * .pi / 180)
        let route = fixes(
            0...60, speed: { 12 - dip($0, at: 30) }, position: { $0 <= 30 ? 12 * $0 : 720 - 12 * $0 },
            originLongitude: origin)
        let c = SpeedCategories.analyze(route)
        #expect(close(c.alpha500?.range, (50 - 512 / 12.0)...50, 1e-6))
        #expect(close(c.alpha500?.speed, 500 / (512 / 12.0), 1e-9))
    }

    @Test func alphaDoesNotSpanAnAnchorWithoutSpeed() {
        // Review regression: 10 m/s out and back, five rejected fixes at 20–24 s, then a
        // re-anchor at 25 s that has no Doppler speed. Alpha may not start before it.
        var route = fixes(0...60, speed: { _ in 10 }, position: { $0 <= 30 ? 10 * $0 : 600 - 10 * $0 })
        for i in 20...24 { route[i].horizontalAccuracy = 80 }
        route[25].speed = nil
        let replay = windsurfReplay(route)
        #expect(replay.metrics.rejectedFixes == 5)
        #expect(replay.metrics.speedCategories?.alpha500 == nil)
        // No span crosses the re-anchor (docs/metrics.md "Speed"), and neither side has 500 m.
        #expect(replay.metrics.speedCategories?.best500m == nil)
        #expect(close(replay.metrics.speedCategories?.best100m?.speed, 10))
    }

    @Test func alphaMayStartAtASpeedlessAnchor() {
        // Re-check regression: out and back, fixes rejected at 5–9 s, a re-anchor at 10 s
        // without Doppler. No span reaches back across the re-anchor (docs/metrics.md
        // "Speed"), so the run starts at the first Doppler reading after it, 11 s. Doppler
        // gives 488 m from 11 s to 61 s, and the route is back there at 61 s, so 11–61 s is
        // an alpha.
        var route = fixes(
            0...61, speed: { 10 - dip($0, at: 36) }, position: { $0 <= 36 ? 10 * $0 : 720 - 10 * $0 })
        for i in 5...9 { route[i].horizontalAccuracy = 80 }
        route[10].speed = nil
        let replay = windsurfReplay(route)
        #expect(replay.metrics.rejectedFixes == 5)
        #expect(close(replay.metrics.speedCategories?.alpha500?.range, 11...61, 1e-9))
        #expect(close(replay.metrics.speedCategories?.alpha500?.speed, 488 / 50.0, 1e-9))
    }

    @Test func alphaNeedsTheRunBeforeTheTurn() {
        // Re-check regression: east at 10 m/s until 9 s, a GPS gap to 16 s, then 10 m/s
        // north (courses at 16 and 17 s), round a 65 m square with no course, and west back
        // to the 16 s position at 42 s. No span crosses the gap (docs/metrics.md "Speed"),
        // so nothing before the turn at 16 s is left to start from: every metre would be on
        // the run after it, and that is not an alpha.
        let metresPerDegree = Geo.earthRadius * .pi / 180
        func fix(_ t: Double, x: Double, y: Double, course: Double?) -> GPSFix {
            GPSFix(
                t: t, latitude: y / metresPerDegree, longitude: x / metresPerDegree, horizontalAccuracy: 5,
                speed: 10, course: course)
        }
        let east: [GPSFix] = (0...9).map { fix(Double($0), x: 10 * Double($0) - 100, y: 0, course: 90) }
        let square: [GPSFix] = (16...42).map { second in
            let t = Double(second)
            let along = 10 * (t - 16)
            let (x, y): (Double, Double) =
                switch along {
                case ..<65: (0, along)
                case ..<130: (along - 65, 65)
                case ..<195: (65, 195 - along)
                default: (260 - along, 0)
                }
            let course: Double? = t < 18 ? 0 : (t >= 36 ? 270 : nil)
            return fix(t, x: x, y: y, course: course)
        }
        let replay = windsurfReplay(east + square)
        #expect(replay.metrics.rejectedFixes == 0)
        #expect(replay.metrics.speedCategories?.alpha500 == nil)
    }

    @Test func alphaMayStartRightUpToTheTurn() {
        // Re-check regression: the same square as above without the gap, at 2 m/s east until
        // the turn at 16 s and 10 m/s after it. The mean rises all the way to the turn, so
        // the best start is the limit of starts just before it. 16–41 s (250 m) is the first
        // such alpha at 10 m/s; 16–42 s ties it.
        let metresPerDegree = Geo.earthRadius * .pi / 180
        var tracker = SpeedCategoryTracker()
        for second in 0...42 {
            let t = Double(second)
            let along = 10 * (t - 16)
            let (x, y): (Double, Double) =
                switch along {
                case ..<0: (2 * (t - 16), 0)
                case ..<65: (0, along)
                case ..<130: (along - 65, 65)
                case ..<195: (65, 195 - along)
                default: (260 - along, 0)
                }
            let course: Double? = t < 16 ? 90 : (t < 18 ? 0 : (t >= 36 ? 270 : nil))
            tracker.ingest(
                t: t, speed: t < 16 ? 2 : 10, latitude: y / metresPerDegree, longitude: x / metresPerDegree,
                course: course)
        }
        #expect(close(tracker.categories.alpha500?.range, 16...41, 1e-9))
        #expect(close(tracker.categories.alpha500?.speed, 10, 1e-9))
    }

    @Test func aStartAtTheTurnNeedsStartsBeforeItInRange() {
        // Re-check regression: 2 m/s east until the turn at 16 s, then 10 m/s 50 m north,
        // 100 m east, 50 m south and 50 m west, ending at 41 s exactly 50 m east of the turn.
        // Only the turn fix itself is within 50 m; every start before the turn is farther, so
        // there is no start on the run before it and no alpha. With the 15 s fix 1.02 m west
        // of the turn, rounding put a start 2e-15 s before the turn; that is not a start
        // before it either.
        let metresPerDegree = Geo.earthRadius * .pi / 180
        for west: Double in [2, 1.02] {
            var tracker = SpeedCategoryTracker()
            for second in 0...41 {
                let t = Double(second)
                let along = 10 * (t - 16)
                let (x, y): (Double, Double) =
                    switch along {
                    case ..<0: (t == 15 ? -west : 2 * (t - 16), 0)
                    case ..<50: (0, along)
                    case ..<150: (along - 50, 50)
                    case ..<200: (100, 200 - along)
                    default: (300 - along, 0)
                    }
                let course: Double? = t < 16 ? 90 : (t < 18 ? 0 : (t >= 36 ? 270 : nil))
                tracker.ingest(
                    t: t, speed: t < 16 ? 2 : 10, latitude: y / metresPerDegree, longitude: x / metresPerDegree,
                    course: course)
            }
            #expect(tracker.categories.alpha500 == nil, "15 s fix \(west) m west")
        }
    }

    @Test func alphaDoesNotSpanAPositionAnchor() {
        let route = fixes(0...60, speed: { _ in 10 }, position: { $0 <= 30 ? 10 * $0 : 600 - 10 * $0 })
        var tracker = SpeedCategoryTracker()
        var control = SpeedCategoryTracker()
        for fix in route {
            tracker.ingest(
                t: fix.t, speed: fix.speed ?? 0, latitude: fix.latitude, longitude: fix.longitude,
                isAnchor: fix.t == 25, course: fix.course)
            control.ingest(
                t: fix.t, speed: fix.speed ?? 0, latitude: fix.latitude, longitude: fix.longitude, course: fix.course)
        }
        #expect(tracker.categories.alpha500 == nil)
        #expect(control.categories.alpha500 != nil)
        #expect(close(tracker.categories.best500m?.speed, 10))
    }

    @Test func spansDoNotCrossLongGapsOrBreaks() {
        // Two 300 m runs at 5 m/s. An 11 s gap splits them; a 10 s gap does not.
        let first = fixes(0...60, speed: { _ in 5 })
        let split =
            first
            + fixes(0...60, speed: { _ in 5 }).map { fix in
                var fix = fix
                fix.t += 71
                return fix
            }
        #expect(SpeedCategories.analyze(split).best500m == nil)
        #expect(close(SpeedCategories.analyze(split).best100m?.speed, 5))
        let joined =
            first
            + fixes(0...60, speed: { _ in 5 }).map { fix in
                var fix = fix
                fix.t += 70
                return fix
            }
        #expect(close(SpeedCategories.analyze(joined).best500m?.speed, 5))

        var tracker = SpeedCategoryTracker()
        for (index, fix)
            in (first
            + first.map {
                var f = $0; f.t += 61; return f
            }).enumerated()
        {
            if index == first.count { tracker.breakRun() }
            tracker.ingest(t: fix.t, speed: fix.speed ?? 0, latitude: fix.latitude, longitude: fix.longitude)
        }
        #expect(tracker.categories.best500m == nil)
    }

    @Test func ignoresUnusableFixes() {
        var route = fixes(0...30, speed: { _ in 5 })
        route[10].speed = nil
        route[11].speed = -1
        route[12].speed = .nan
        let c = SpeedCategories.analyze(route.reversed())
        // Fixes 9 and 13 are 4 s apart, inside the gap limit; speed stays 5 throughout.
        #expect(close(c.best100m?.speed, 5))
        #expect(close(c.best10s?.speed, 5))
    }

    @Test func liveEngineMatchesPostAnalysisAndMaxSpeeds() {
        let speed: (Double) -> Double = { t in 3 + 6 * max(0, sin(t / 40)) + 0.5 * sin(t / 3) }
        let route = fixes(0...1500, speed: speed, position: { 150 * sin($0 / 60) })
        let track = Track(
            sessionId: UUID(), sport: .windsurfing, startedAt: Date(timeIntervalSince1970: 0), gps: route)
        let replay = SessionReplay(track: track)
        guard let live = replay.metrics.speedCategories else {
            Issue.record("windsurfing replay has no speed categories")
            return
        }
        #expect(live == SpeedCategories.analyze(route))
        #expect(live.peak2s?.speed == replay.metrics.maxSpeed2s)
        #expect(live.best10s?.speed == replay.metrics.maxSpeed10s)
        #expect(live.best10s?.range == replay.metrics.maxSpeed10sRange)
        #expect(live.alpha500 != nil)
        #expect(live.best5x10s != nil)
        #expect((live.best5x10s ?? .infinity) <= (live.best10s?.speed ?? 0))
        #expect((live.best100m?.speed ?? 0) >= (live.alpha500?.speed ?? .infinity))

        guard case .object(let summary) = replay.summary else {
            Issue.record("summary is not an object")
            return
        }
        #expect(summary["best5x10s"] == live.best5x10s.map(JSONValue.number))
        #expect(summary["best500m"] == live.best500m.map { .number($0.speed) })
        #expect(summary["alpha500"] == live.alpha500.map { .number($0.speed) })
        #expect(summary["best1h"] == nil)
    }

    @Test func statsReportCategoriesForWindsurfingOnly() {
        let route = shuttle([8, 9, 10, 11, 12, 13])
        var track = Track(sessionId: UUID(), sport: .windsurfing, startedAt: Date(timeIntervalSince1970: 0), gps: route)
        let stats = SessionStats(track: track)
        #expect(stats.speedCategories == SpeedCategories.analyze(route).summaryFields)
        #expect(close(stats.speedCategories?["best5x10s"], 11))
        #expect(stats.speedCategories?["best1h"] == nil)
        #expect(stats.textReport().contains("5 × 10 s"))
        track.sport = .kayak
        #expect(SessionStats(track: track).speedCategories == nil)
    }

    @Test func statsUseTheEnginesFilteredFixes() {
        // Review regression: Doppler above the filter's 50 m/s limit is rejected live and
        // in session detail, so the CLI must not report it as a best either.
        let route = fixes(0...200, speed: { _ in 60 })
        let track = Track(sessionId: UUID(), sport: .windsurfing, startedAt: Date(timeIntervalSince1970: 0), gps: route)
        let stats = SessionStats(track: track)
        let replay = SessionReplay(track: track)
        #expect(stats.speedCategories == replay.metrics.speedCategories?.summaryFields)
        #expect((stats.speedCategories?.values.max() ?? 0) <= GPSFilter.Config().maxSpeed)
    }

    @Test func statsMaxSpeedsUseTheEnginesFilteredFixes() {
        // Re-check regression: accurate fixes reporting 60 m/s are all rejected by the GPS
        // filter, so the CLI shows no max or average speed, like live and session detail.
        let track = Track(
            sessionId: UUID(), sport: .kayak, startedAt: Date(timeIntervalSince1970: 0),
            gps: fixes(0...200, speed: { _ in 60 }))
        let stats = SessionStats(track: track)
        let replay = SessionReplay(track: track)
        #expect(stats.maxSpeed2s == replay.metrics.maxSpeed2s)
        #expect(stats.maxSpeed10s == replay.metrics.maxSpeed10s)
        #expect((stats.maxSpeed2s ?? 0) <= GPSFilter.Config().maxSpeed)
        #expect((stats.maxSpeed10s ?? 0) <= GPSFilter.Config().maxSpeed)
        #expect((stats.averageSpeed ?? 0) <= GPSFilter.Config().maxSpeed)
    }

    @Test func otherSportsDoNotTrackCategories() {
        let track = Track(
            sessionId: UUID(), sport: .sailing, startedAt: Date(timeIntervalSince1970: 0),
            gps: fixes(0...100, speed: { _ in 5 }))
        let replay = SessionReplay(track: track)
        #expect(replay.metrics.speedCategories == nil)
        guard case .object(let summary) = replay.summary else { return }
        #expect(summary["best500m"] == nil)
    }
}
