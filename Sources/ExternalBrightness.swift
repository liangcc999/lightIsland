import CoreGraphics
import Foundation

final class ExternalBrightness {
    var onAvailabilityChange: (() -> Void)?
    var onUserAdjustment: ((CGDirectDisplayID, Double) -> Void)?
    private(set) var available = Set<CGDirectDisplayID>()

    // The event tap must decide immediately whether the key was handled. Only
    // this availability snapshot is read on the main thread; all DDC I/O,
    // ramps, and persistence run in order on the worker queue.
    private let queue = DispatchQueue(label: "org.musicisland.app.display-ddc", qos: .userInitiated)
    private let defaults: UserDefaults
    private static let storageKey = "ExternalDisplayBrightnessByMonitor"
    private var generation = 0
    private var workerGeneration = 0
    private var displays: [CGDirectDisplayID: Display] = [:]

    private final class Display {
        let device: DisplayDDC.Device
        let maximum: Int
        var value: Int
        var target: Double
        var ramp: DispatchWorkItem?

        init(device: DisplayDDC.Device, reading: DisplayDDC.Brightness) {
            self.device = device
            maximum = reading.maximum
            value = reading.value
            target = Double(reading.value) / Double(reading.maximum)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func refresh(displays ids: [CGDirectDisplayID], after delay: Double = 0) {
        generation += 1
        let generation = generation
        updateAvailable([])
        queue.async { [weak self] in
            guard let self else { return }
            self.workerGeneration = generation
            for display in self.displays.values { display.ramp?.cancel() }
            self.displays.removeAll()
            guard !ids.isEmpty else { return }
            self.queue.asyncAfter(deadline: .now() + delay) {
                self.probe(ids, generation: generation, attempts: 6)
            }
        }
    }

    func step(on id: CGDirectDisplayID, direction: Double) -> Bool {
        guard available.contains(id) else { return false }
        let generation = generation
        queue.async { [weak self] in
            guard let self, self.workerGeneration == generation, let display = self.displays[id] else { return }
            display.target = min(1, max(0, display.target + direction * 0.05))
            self.startRamp(display, save: true)
            let target = display.target
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == generation, self.available.contains(id) else { return }
                self.onUserAdjustment?(id, target)
            }
        }
        return true
    }

    private func probe(_ ids: [CGDirectDisplayID], generation: Int, attempts: Int) {
        guard workerGeneration == generation else { return }
        let pending = ids.filter { displays[$0] == nil && CGDisplayIsOnline($0) != 0 }
        guard !pending.isEmpty else { return }
        let awake = Set(pending.filter { CGDisplayIsAsleep($0) == 0 })
        let remembered = defaults.dictionary(forKey: Self.storageKey) ?? [:]
        for device in DisplayDDC.devices(for: ids) where awake.contains(device.id) {
            guard let reading = DisplayDDC.readBrightness(device) else { continue }
            let display = Display(device: device, reading: reading)
            displays[device.id] = display
            if let level = remembered[device.storageKey] as? Double, (0...1).contains(level) {
                display.target = level
                startRamp(display, save: false)
            }
        }
        publishAvailable()
        let missing = pending.filter { displays[$0] == nil }
        if attempts > 1, !missing.isEmpty {
            queue.asyncAfter(deadline: .now() + 0.65) { [weak self] in
                self?.probe(ids, generation: generation, attempts: attempts - 1)
            }
        }
    }

    private func startRamp(_ display: Display, save: Bool) {
        display.ramp?.cancel()
        display.ramp = nil
        let end = Int((display.target * Double(display.maximum)).rounded())
        guard end != display.value else {
            if save { remember(display) }
            return
        }
        let start = display.value
        let distance = Double(abs(end - start)) / Double(display.maximum)
        let duration = min(0.8, 0.19 + distance * 0.65)
        advance(display, from: start, to: end, startedAt: DispatchTime.now(), duration: duration, save: save, failures: 0)
    }

    private func advance(_ display: Display, from start: Int, to end: Int, startedAt: DispatchTime,
                         duration: Double, save: Bool, failures: Int) {
        let tick = DispatchWorkItem { [weak self, weak display] in
            guard let self, let display else { return }
            display.ramp = nil
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - startedAt.uptimeNanoseconds) / 1_000_000_000
            let progress = min(1, elapsed / duration)
            let eased = progress * progress * (3 - 2 * progress)
            let next = Int((Double(start) + Double(end - start) * eased).rounded())
            var failureCount = failures
            if next != display.value {
                if DisplayDDC.writeBrightness(next, to: display.device) {
                    display.value = next
                    failureCount = 0
                } else {
                    failureCount += 1
                }
            }
            if display.value == end {
                if save { self.remember(display) }
                return
            }
            if failureCount >= 3 {
                self.displays.removeValue(forKey: display.device.id)
                self.publishAvailable()
                return
            }
            self.advance(display, from: start, to: end, startedAt: startedAt, duration: duration,
                         save: save, failures: failureCount)
        }
        display.ramp = tick
        queue.asyncAfter(deadline: .now() + .milliseconds(24), execute: tick)
    }

    private func remember(_ display: Display) {
        var remembered = defaults.dictionary(forKey: Self.storageKey) ?? [:]
        remembered[display.device.storageKey] = display.target
        defaults.set(remembered, forKey: Self.storageKey)
    }

    private func publishAvailable() {
        let ids = Set(displays.keys)
        let generation = workerGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == generation else { return }
            self.updateAvailable(ids)
        }
    }

    private func updateAvailable(_ ids: Set<CGDirectDisplayID>) {
        guard available != ids else { return }
        available = ids
        onAvailabilityChange?()
    }
}
