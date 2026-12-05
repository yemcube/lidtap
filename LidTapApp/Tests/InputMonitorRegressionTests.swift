import CoreGraphics
import Foundation

@MainActor
func inputMonitorRegressionTests() {
    T.suite = "Input monitor regression"
    print("\n▶ Input monitor regression")

    T.run("retains a key that is superseded before a tap is classified") {
        let monitor = InputMonitor()
        var now = 1000.0
        var latest: [UInt32: Double] = [:]
        monitor.clock = { now }
        monitor.secondsSinceLast = { type in latest[type.rawValue].map { now - $0 } ?? 1e9 }

        now = 1000.12
        latest[CGEventType.keyDown.rawValue] = 1000.1
        monitor.poll(now: now)
        now = 1000.3
        latest[CGEventType.keyDown.rawValue] = 1000.25

        let keys = monitor.times([.key], from: 1000.02, to: 1000.24)
        T.expect(keys.count == 1 && abs(keys[0] - 1000.1) < 0.001,
                 "the key coincident with the tap was lost: \(keys)")
        T.expect(monitor.times([.key], from: 1000.27, to: 1000.29).isEmpty,
                 "a key outside the tap window should not match")
        T.expect(monitor.times([.key], from: 1000, to: 1001).count == 2,
                 "repeated polls should not count the latest event twice")
    }

    T.run("polling jitter does not turn one key into a typing burst") {
        let harness = AppHarness(name: "input-history-jitter", dataset: nil)
        let monitor = harness.app.input
        var now = 1000.12
        var delay = 0.010
        let keyTime = 1000.10
        monitor.clock = { now }
        monitor.secondsSinceLast = { type in
            guard type == .keyDown else { return 1e9 }
            // The system observes the same key after the polling thread has been delayed.
            now += delay
            return now - keyTime
        }
        monitor.poll(now: now)
        now = 1000.16; delay = 0
        monitor.poll(now: now)
        now = 1000.20; delay = 0.006
        monitor.poll(now: now)

        let keys = monitor.times([.key], from: 999.5, to: 1001)
        T.expect(keys.count == 1, "one physical key was counted \(keys.count) times: \(keys)")
        let tap = TapEvent(id: 1, time: 1001, date: Date(), g: [], a: [], peakG: 0, peakA: 0,
                           lid: nil, threshold: 1, noise: 0.1, gated: nil)
        T.expect(harness.app.inputGate(tap) == nil, "one old key incorrectly suppressed a later tap as a typing burst")
    }

    T.run("polling jitter still detects distinct keys in a typing burst") {
        let harness = AppHarness(name: "input-history-real-burst", dataset: nil)
        let monitor = harness.app.input
        var now = 2000.12
        var delay = 0.010
        var keyTime = 2000.10
        monitor.clock = { now }
        monitor.secondsSinceLast = { type in
            guard type == .keyDown else { return 1e9 }
            now += delay
            return now - keyTime
        }
        monitor.poll(now: now)
        now = 2000.32; delay = 0; keyTime = 2000.30
        monitor.poll(now: now)
        now = 2000.52; delay = 0.006; keyTime = 2000.50
        monitor.poll(now: now)

        let keys = monitor.times([.key], from: 1999.5, to: 2001)
        T.expect(keys.count == 3, "distinct keys were lost: \(keys)")
        let tap = TapEvent(id: 1, time: 2001, date: Date(), g: [], a: [], peakG: 0, peakA: 0,
                           lid: nil, threshold: 1, noise: 0.1, gated: nil)
        T.expect(harness.app.inputGate(tap)?.reason == "typing", "a real typing burst did not suppress the tap")
    }

    T.run("the input gate ignores a superseded key but permits a later tap") {
        let harness = AppHarness(name: "input-history-gate", dataset: nil)
        let monitor = harness.app.input
        monitor.allowsSystemFallback = true
        var now = 5000.12
        var lastKey = 5000.1
        monitor.clock = { now }
        monitor.secondsSinceLast = { $0 == .keyDown ? now - lastKey : 1e9 }
        monitor.poll(now: now)
        now = 5000.36
        lastKey = 5000.35

        func tap(at time: Double) -> TapEvent {
            TapEvent(id: 1, time: time, date: Date(), g: [], a: [], peakG: 0, peakA: 0,
                     lid: nil, threshold: 1, noise: 0.1, gated: nil)
        }
        T.expect(harness.app.inputGate(tap(at: 5000.12))?.reason == "typing",
                 "the key coincident with the tap did not suppress the action")

        now = 5001.67
        T.expect(harness.app.inputGate(tap(at: 5001.5)) == nil,
                 "old keyboard input should not suppress a later deliberate tap")
    }

    T.run("fallback captures input kinds without counting a delivered event twice") {
        let monitor = InputMonitor()
        var now = 2000.12
        let latest: [UInt32: Double] = [
            CGEventType.keyDown.rawValue: 2000.1,
            CGEventType.flagsChanged.rawValue: 2000.101,
            CGEventType.leftMouseDown.rawValue: 2000.1,
            CGEventType.scrollWheel.rawValue: 2000.11,
            CGEventType.mouseMoved.rawValue: 2000.11,
        ]
        monitor.clock = { now }
        monitor.secondsSinceLast = { type in latest[type.rawValue].map { now - $0 } ?? 1e9 }
        monitor.record(.click, at: 2000.1)  // also delivered by an event tap
        monitor.poll(now: now)
        now += 0.04
        monitor.poll(now: now)

        T.expect(monitor.times([.key], from: 2000, to: 2001).count == 2,
                 "simultaneous input types should remain separate")
        T.expect(monitor.times([.click], from: 2000, to: 2001).count == 1,
                 "a click reported by both sources must count once")
        T.expect(monitor.times([.scroll], from: 2000, to: 2001).count == 1,
                 "scroll input should be captured")
        T.expect(monitor.times([.move], from: 2000, to: 2001).count == 1,
                 "pointer input should be captured")

        now = 2006
        monitor.poll(now: now)
        T.expect(monitor.times([.key, .click, .scroll, .move], from: 2000, to: 2001).isEmpty,
                 "input history must expire after five seconds")
    }

    T.run("disabled fallback never queries system input") {
        let monitor = InputMonitor()
        var queried = false
        monitor.allowsSystemFallback = false
        monitor.clock = { queried = true; return 0 }
        monitor.secondsSinceLast = { _ in queried = true; return 0 }
        monitor.record(.key, at: 3000)
        let keys = monitor.times([.key], from: 2999, to: 3001)
        T.expect(keys == [3000] && !queried, "disabled fallback accessed system input or lost recorded input")
    }

    T.run("invalid and stale system timestamps do not create input") {
        let monitor = InputMonitor()
        monitor.allowsSystemFallback = false
        monitor.secondsSinceLast = { type in
            switch type {
            case .keyDown: return -.infinity
            case .keyUp: return .nan
            case .flagsChanged: return -0.1
            default: return 10
            }
        }
        monitor.poll(now: 4000)
        T.expect(monitor.times([.key, .click, .scroll, .move], from: 3990, to: 4001).isEmpty,
                 "invalid or stale system input should be ignored")
    }
}
