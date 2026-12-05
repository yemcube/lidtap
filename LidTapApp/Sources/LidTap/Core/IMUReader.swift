import Foundation
import IOKit
import IOKit.hid

/// Seconds on the same clock as IOHID report timestamps (mach_absolute_time).
enum MachClock {
    static let tick: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1e9
    }()

    static func now() -> Double { Double(mach_absolute_time()) * tick }
}

/// Tracks both streams independently so one active sensor cannot hide a stalled one.
/// All times are on the sensor thread's monotonic clock.
struct SensorStreamWatchdog {
    private var lastAccel: Double
    private var lastGyro: Double
    private var lastReopen: Double

    init(now: Double) {
        lastAccel = now
        lastGyro = now
        lastReopen = now
    }

    mutating func received(_ kind: IMUReader.Kind, at time: Double) {
        switch kind {
        case .accel: lastAccel = max(lastAccel, time)
        case .gyro: lastGyro = max(lastGyro, time)
        }
    }

    private func unavailable(at now: Double) -> [IMUReader.Kind] {
        var result: [IMUReader.Kind] = []
        if now - lastAccel > 2.5 { result.append(.accel) }
        if now - lastGyro > 2.5 { result.append(.gyro) }
        return result
    }

    func stalled(at now: Double) -> [IMUReader.Kind] {
        guard now - lastReopen > 5 else { return [] }
        return unavailable(at: now)
    }

    /// Opening a device is not enough: reports from both streams must also be recent.
    func streamError(at now: Double, accelOpened: Bool, gyroOpened: Bool) -> String? {
        let missing = unavailable(at: now)
        return IMUReader.unavailableStreamsError(accel: accelOpened && !missing.contains(.accel),
                                                 gyro: gyroOpened && !missing.contains(.gyro))
    }

    /// Cap retries without treating a successful reopen as a new report.
    mutating func reopened(at now: Double) {
        lastReopen = now
    }

    /// Test hook matching IMUReader.simulateStall().
    mutating func simulateStall(at now: Double) {
        lastAccel = now - 10
        lastGyro = now - 10
        lastReopen = now - 10
    }
}

/// Reads the undocumented Bosch IMU and lid-angle sensor on Apple Silicon MacBooks.
///
/// The IMU sits on the logic board (in the base) and appears as `AppleSPUHIDDevice` services:
/// usage page 0xFF00, usage 3 = accelerometer, 9 = gyroscope. Each 22-byte report carries
/// int32 Q16.16 x/y/z at offsets 6/10/14 (g and deg/s). The sensors only stream after their
/// `AppleSPUHIDDriver` services are woken. The lid sensor is usage page 0x20 / usage 0x8A.
final class IMUReader {
    enum Kind { case accel, gyro }

    /// A device can be present but unavailable to this process, so don't claim a missing
    /// stream necessarily means unsupported hardware or denied permission.
    static func unavailableStreamsError(accel: Bool, gyro: Bool) -> String? {
        switch (accel, gyro) {
        case (true, true): return nil
        case (false, true):
            return "Accelerometer unavailable. LidTap will retry; if this continues, check Input Monitoring."
        case (true, false):
            return "Gyroscope unavailable. LidTap will retry; if this continues, check Input Monitoring."
        case (false, false):
            return "Motion sensors unavailable. Check that this Mac has a supported motion sensor and, if needed, allow Input Monitoring. LidTap will retry."
        }
    }

    /// Called on the sensor thread for every report.
    var onSample: ((Kind, Double, SIMD3<Double>) -> Void)?

    private let lock = NSLock()
    private var _lidAngle: Int?
    private var _error: String?
    private(set) var foundAccel = false
    private(set) var foundGyro = false
    private(set) var foundLid = false

    var lidAngle: Int? { lock.withLock { _lidAngle } }
    var error: String? { lock.withLock { _error } }
    /// How many times the watchdog (or a request) reopened the sensors.
    var reopenCount: Int { lock.withLock { _reopens } }

    private var _reopens = 0
    private var _reopenRequested = false
    private var _stallRequested = false
    private var watchdog = SensorStreamWatchdog(now: 0)  // sensor thread only
    private var devices: [IOHIDDevice] = []

    /// Ask the sensor thread to close and reopen the devices (used by tests; the watchdog does it on stalls).
    func requestReopen() { lock.withLock { _reopenRequested = true } }

    /// Test hook: make the watchdog believe no data has arrived for 10 s (it should then reopen by itself).
    func simulateStall() { lock.withLock { _stallRequested = true } }

    private var thread: Thread?
    private var keep: [AnyObject] = []
    private var reportBuffers: [UnsafeMutablePointer<UInt8>] = []
    private var lidDevice: IOHIDDevice?

    func start() {
        guard thread == nil else { return }
        let t = Thread { [weak self] in self?.run() }
        t.name = "LidTap.IMU"
        t.qualityOfService = .userInteractive
        t.start()
        thread = t
    }

    private func run() {
        do {
            try open()
        } catch {
            lock.withLock { _error = "\(error)" }
            Log.sensor.error("\(String(describing: error), privacy: .public)")
        }
        var buf = [UInt8](repeating: 0, count: 8)
        watchdog = SensorStreamWatchdog(now: MachClock.now())
        while true {
            // With no devices scheduled the run loop returns at once, so pace the loop ourselves.
            if devices.isEmpty { Thread.sleep(forTimeInterval: 0.05) } else { CFRunLoopRunInMode(.defaultMode, 0.05, false) }
            // Watchdog: reports can stop after sleep/wake or if another process powers the sensor down.
            let now = MachClock.now()
            if lock.withLock({ () -> Bool in defer { _stallRequested = false }; return _stallRequested }) {
                watchdog.simulateStall(at: now)
            }
            let requested = lock.withLock { () -> Bool in defer { _reopenRequested = false }; return _reopenRequested }
            let stalled = watchdog.stalled(at: now)
            if requested || !stalled.isEmpty {
                let reason = requested ? "requested" : "no \(stalled.map { String(describing: $0) }.joined(separator: "/")) data"
                Log.sensor.notice("Reopening motion sensor (\(reason, privacy: .public))")
                reopen()
                watchdog.reopened(at: MachClock.now())
            }
            let streamError = watchdog.streamError(at: MachClock.now(), accelOpened: foundAccel, gyroOpened: foundGyro)
            lock.withLock { _error = streamError }
            if let lid = lidDevice {
                var len: CFIndex = 8
                if IOHIDDeviceGetReport(lid, kIOHIDReportTypeFeature, 1, &buf, &len) == kIOReturnSuccess, len >= 3 {
                    let angle = Int(buf[1]) | Int(buf[2]) << 8
                    lock.withLock { _lidAngle = angle }
                }
            }
        }
    }

    private final class CallbackBox {
        weak var reader: IMUReader?
        let kind: Kind
        init(reader: IMUReader, kind: Kind) { self.reader = reader; self.kind = kind }
    }

    private struct OpenError: Error, CustomStringConvertible {
        let description: String
    }

    private func open() throws {
        for driver in services("AppleSPUHIDDriver") {
            for (key, value) in [("SensorPropertyReportingState", 1), ("SensorPropertyPowerState", 1), ("ReportInterval", 1000)] {
                IORegistryEntrySetCFProperty(driver, key as CFString, NSNumber(value: value))
            }
            IOObjectRelease(driver)
        }
        let loop = CFRunLoopGetCurrent()
        for service in services("AppleSPUHIDDevice") {
            defer { IOObjectRelease(service) }
            let page = intProperty(service, "PrimaryUsagePage"), usage = intProperty(service, "PrimaryUsage")
            if page == 0x20, usage == 0x8A, lidDevice == nil {
                if let dev = IOHIDDeviceCreate(kCFAllocatorDefault, service),
                   IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess {
                    lidDevice = dev
                    foundLid = true
                }
                continue
            }
            guard page == 0xFF00, usage == 3 || usage == 9, intProperty(service, "MaxInputReportSize") == 22 else { continue }
            let kind: Kind = usage == 3 ? .accel : .gyro
            if (kind == .accel && foundAccel) || (kind == .gyro && foundGyro) { continue }
            guard let dev = IOHIDDeviceCreate(kCFAllocatorDefault, service),
                  IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else { continue }
            let index = devices.count
            let report: UnsafeMutablePointer<UInt8>
            if index < reportBuffers.count {
                report = reportBuffers[index]
            } else {
                report = .allocate(capacity: 4096)
                reportBuffers.append(report)
            }
            let box = CallbackBox(reader: self, kind: kind)
            keep += [box]
            devices.append(dev)
            IOHIDDeviceRegisterInputReportWithTimeStampCallback(dev, report, 4096, { context, _, _, _, _, report, length, timestamp in
                guard let context, length == 22 else { return }
                let box = Unmanaged<CallbackBox>.fromOpaque(context).takeUnretainedValue()
                func q16(_ offset: Int) -> Double {
                    var v: Int32 = 0
                    memcpy(&v, report + offset, 4)
                    return Double(Int32(littleEndian: v)) / 65536.0
                }
                guard let reader = box.reader else { return }
                let t = Double(timestamp) * MachClock.tick
                reader.watchdog.received(box.kind, at: t)
                reader.onSample?(box.kind, t, SIMD3(q16(6), q16(10), q16(14)))
            }, Unmanaged.passUnretained(box).toOpaque())
            IOHIDDeviceScheduleWithRunLoop(dev, loop!, CFRunLoopMode.defaultMode.rawValue)
            if kind == .accel { foundAccel = true } else { foundGyro = true }
        }
        if let message = Self.unavailableStreamsError(accel: foundAccel, gyro: foundGyro) {
            // A successfully opened stream stays scheduled; the watchdog retries the missing one.
            throw OpenError(description: message)
        }
    }

    private func reopen() {
        let loop = CFRunLoopGetCurrent()!
        for (dev, buffer) in zip(devices, reportBuffers) {
            IOHIDDeviceRegisterInputReportWithTimeStampCallback(dev, buffer, 4096, nil, nil)
            IOHIDDeviceUnscheduleFromRunLoop(dev, loop, CFRunLoopMode.defaultMode.rawValue)
            IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        if let lid = lidDevice { IOHIDDeviceClose(lid, IOOptionBits(kIOHIDOptionsTypeNone)) }
        devices = []
        keep = []
        lidDevice = nil
        foundAccel = false
        foundGyro = false
        foundLid = false
        lock.withLock { _reopens += 1 }
        // Keep the two buffers allocated and reuse them after the old devices are closed and unscheduled.
        do {
            try open()
        } catch {
            lock.withLock { _error = "\(error)" }
        }
    }

    private func services(_ className: String) -> [io_service_t] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var out: [io_service_t] = []
        while true {
            let s = IOIteratorNext(iterator)
            if s == 0 { return out }
            out.append(s)
        }
    }

    private func intProperty(_ service: io_service_t, _ key: String) -> Int? {
        guard let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else { return nil }
        return (value as? NSNumber)?.intValue
    }
}
