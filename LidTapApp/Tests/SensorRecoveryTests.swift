import Foundation

@MainActor
func sensorRecoveryTests() {
    T.suite = "Sensor recovery"
    print("\n▶ Sensor recovery (simulated streams)")

    T.run("both live streams do not trigger a reopen") {
        var watchdog = SensorStreamWatchdog(now: 100)
        for second in 1...20 {
            let now = 100 + Double(second)
            watchdog.received(.accel, at: now)
            watchdog.received(.gyro, at: now)
            T.expect(watchdog.stalled(at: now).isEmpty, "healthy streams reopened at \(now)")
        }
    }

    T.run("a missing stream is not masked by the other at startup") {
        var noAccel = SensorStreamWatchdog(now: 0)
        noAccel.received(.gyro, at: 4.9)
        T.expect(noAccel.stalled(at: 4.9).isEmpty, "startup grace period was skipped")
        noAccel.received(.gyro, at: 5.1)
        T.expect(noAccel.stalled(at: 5.1) == [.accel], "missing accelerometer was not detected")

        var noGyro = SensorStreamWatchdog(now: 0)
        noGyro.received(.accel, at: 5.1)
        T.expect(noGyro.stalled(at: 5.1) == [.gyro], "missing gyroscope was not detected")
    }

    T.run("unavailable streams have clear errors and a complete recovery clears the error") {
        let noAccel = IMUReader.unavailableStreamsError(accel: false, gyro: true) ?? ""
        T.expect(noAccel.contains("Accelerometer") && noAccel.contains("retry"), "missing accelerometer was not explained")
        let noGyro = IMUReader.unavailableStreamsError(accel: true, gyro: false) ?? ""
        T.expect(noGyro.contains("Gyroscope") && noGyro.contains("retry"), "missing gyroscope was not explained")
        let noSensors = IMUReader.unavailableStreamsError(accel: false, gyro: false) ?? ""
        T.expect(noSensors.contains("supported") && noSensors.contains("Input Monitoring"), "missing sensors omitted troubleshooting")
        T.expect(IMUReader.unavailableStreamsError(accel: true, gyro: true) == nil, "fully available sensors still show an error")
    }

    T.run("an opened but silent stream stays unavailable until reports resume") {
        var watchdog = SensorStreamWatchdog(now: 0)
        watchdog.received(.gyro, at: 3)
        let missing = watchdog.streamError(at: 3, accelOpened: true, gyroOpened: true)
        T.expect(missing?.contains("Accelerometer") == true, "an open but silent accelerometer did not report an error")
        T.expect(watchdog.stalled(at: 3).isEmpty, "retry pacing was bypassed")

        watchdog.reopened(at: 5.1)
        watchdog.received(.gyro, at: 5.2)
        T.expect(watchdog.streamError(at: 5.2, accelOpened: true, gyroOpened: true)?.contains("Accelerometer") == true,
                 "opening the device cleared the error without an accelerometer report")
        T.expect(watchdog.stalled(at: 5.2).isEmpty, "reopening again was not paced")
        watchdog.received(.accel, at: 5.3)
        T.expect(watchdog.streamError(at: 5.3, accelOpened: true, gyroOpened: true) == nil,
                 "error remained after the missing stream resumed")
    }

    T.run("motion status requires both streams") {
        let noAccel = SensorStatus(rate: 800, accelRate: 0)
        T.expect(!noAccel.motionStreaming && noAccel.motionDetail.contains("accelerometer"),
                 "a live gyroscope made a silent accelerometer look healthy")
        let both = SensorStatus(rate: 800, accelRate: 800)
        T.expect(both.motionStreaming && both.motionDetail.contains("accelerometer"), "healthy streams were not reported")
        let openedButStalled = SensorStatus(rate: 800, accelRate: 0, error: "Accelerometer unavailable. LidTap will retry.")
        T.expect(!openedButStalled.motionStreaming && openedButStalled.motionDetail.contains("retry"),
                 "the stalled sensor error was not shown")
    }

    T.run("one stream stalling after startup is detected while the other continues") {
        var watchdog = SensorStreamWatchdog(now: 0)
        watchdog.received(.accel, at: 7)
        watchdog.received(.gyro, at: 7)
        watchdog.received(.accel, at: 9.6)
        T.expect(watchdog.stalled(at: 9.6) == [.gyro], "live accelerometer masked a stalled gyroscope")

        watchdog.received(.gyro, at: 10)
        watchdog.received(.accel, at: 10)
        watchdog.received(.gyro, at: 12.6)
        T.expect(watchdog.stalled(at: 12.6) == [.accel], "live gyroscope masked a stalled accelerometer")
    }

    T.run("failed retries are paced and healthy streams stop retries") {
        var watchdog = SensorStreamWatchdog(now: 0)
        T.expect(watchdog.stalled(at: 5.1) == [.accel, .gyro], "both missing streams were not detected")
        watchdog.reopened(at: 5.1)
        watchdog.received(.gyro, at: 10)
        T.expect(watchdog.stalled(at: 10).isEmpty, "reopened again before the retry interval")
        watchdog.received(.gyro, at: 10.2)
        T.expect(watchdog.stalled(at: 10.2) == [.accel], "missing stream was not retried")
        watchdog.reopened(at: 10.2)
        watchdog.received(.accel, at: 15.3)
        watchdog.received(.gyro, at: 15.3)
        T.expect(watchdog.stalled(at: 15.3).isEmpty, "recovered streams were reopened")
    }

    T.run("stall simulation bypasses the retry delay") {
        var watchdog = SensorStreamWatchdog(now: 20)
        watchdog.simulateStall(at: 20.1)
        T.expect(watchdog.stalled(at: 20.1) == [.accel, .gyro], "stall simulation did not trigger recovery")
    }
}
