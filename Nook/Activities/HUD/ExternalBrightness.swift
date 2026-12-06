import CoreGraphics
import Foundation
import IOKit

/// External monitors' brightness, set over DDC/CI as the monitor's own buttons set it. Each external
/// display is asked once for its brightness (again after a display change or wake); one that doesn't
/// answer, or sits behind a dock or adapter that doesn't pass DDC, is left alone until then.
/// The level kept here is what Nook last set, so a key press shows at once and the monitor catches up.
final class ExternalBrightness {
    private struct Monitor {
        let port: DDCPort
        var reading: DDC.Reading
        var steppedAt: Date?
    }

    private let link = DDCLink()
    private var enabled = false
    private var monitors: [CGDirectDisplayID: Monitor] = [:]
    /// Displays that didn't answer since they were last asked.
    private var silent: Set<CGDirectDisplayID> = []
    private var asking: Set<CGDirectDisplayID> = []
    /// The value each monitor is still to be sent, newest only, and those being sent one now.
    private var pending: [CGDirectDisplayID: UInt16] = [:]
    private var sending: Set<CGDirectDisplayID> = []

    func canSet(_ display: CGDirectDisplayID) -> Bool { monitors[display] != nil }

    /// What Nook last set or read, from 0 to 1.
    func level(_ display: CGDirectDisplayID) -> Float? { monitors[display]?.reading.level }

    /// Asks the external displays not asked yet, or every one again with `again` (displays changed, the
    /// Mac woke). Off, it forgets them all.
    func update(enabled: Bool, again: Bool = false) {
        self.enabled = enabled && link.isAvailable
        guard self.enabled else {
            monitors.removeAll()
            silent.removeAll()
            pending.removeAll()
            return
        }
        let present = Self.externalDisplays()
        monitors = monitors.filter { present.contains($0.key) }
        if again { silent.removeAll() } else { silent.formIntersection(present) }
        for display in present where (again || monitors[display] == nil) && !silent.contains(display) && !asking.contains(display) {
            ask(display)
        }
    }

    /// One press on a monitor Nook can set: the new level, from what it last had. Nil when it can't.
    func step(_ display: CGDirectDisplayID, up: Bool, fine: Bool) -> Float? {
        guard var monitor = monitors[display] else { return nil }
        let maximum = Float(monitor.reading.maximum)
        let next = BrightnessStep.next(from: monitor.reading.level, up: up, fine: fine)
        monitor.reading.current = UInt16((next * maximum).rounded())
        monitor.steppedAt = .now
        monitors[display] = monitor
        send(monitor.reading.current, to: display)
        return monitor.reading.level
    }

    private func ask(_ display: CGDirectDisplayID) {
        asking.insert(display)
        let askedAt = Date.now
        Task {
            let answer = await link.probe(display, control: DDC.brightness)
            asking.remove(display)
            guard enabled, Self.externalDisplays().contains(display) else { return }
            guard let answer else {
                monitors[display] = nil
                silent.insert(display)
                return
            }
            // A press while asking set a newer level than the answer.
            let stepped = monitors[display]?.steppedAt.map { $0 > askedAt } ?? false
            let reading = stepped ? monitors[display]!.reading : answer.reading
            monitors[display] = Monitor(port: answer.port, reading: reading, steppedAt: monitors[display]?.steppedAt)
        }
    }

    /// Presses come faster than a monitor takes them: only the newest waiting value is sent.
    private func send(_ value: UInt16, to display: CGDirectDisplayID) {
        pending[display] = value
        if !sending.contains(display) { sendNext(to: display) }
    }

    private func sendNext(to display: CGDirectDisplayID) {
        guard let port = monitors[display]?.port, let value = pending.removeValue(forKey: display) else {
            sending.remove(display)
            return
        }
        sending.insert(display)
        Task {
            await link.set(port, control: DDC.brightness, value: value)
            sendNext(to: display)
        }
    }

    private static func externalDisplays() -> Set<CGDirectDisplayID> {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &displays, &count)
        return Set(displays.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) == 0 })
    }
}

/// The DDC link to one monitor: the IOAVService of the display port it's plugged into.
nonisolated final class DDCPort: @unchecked Sendable {
    fileprivate let service: CFTypeRef

    fileprivate init(_ service: CFTypeRef) { self.service = service }
}

/// Sends DDC messages on its own queue: each takes tens of milliseconds and the monitor needs a pause
/// after it, which must never hold up the main thread. macOS has no public API for this, so it uses
/// IOKit's IOAVService I2C functions and CoreDisplay's location of each display in the I/O registry,
/// resolved at runtime; without them no external display is set.
nonisolated final class DDCLink: @unchecked Sendable {
    private typealias InfoFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?
    private typealias CreateFn = @convention(c) (CFAllocator?, io_service_t) -> Unmanaged<CFTypeRef>?
    private typealias TransferFn = @convention(c) (CFTypeRef, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

    private struct Functions {
        let info: InfoFn
        let create: CreateFn
        let read: TransferFn
        let write: TransferFn
    }

    private let functions: Functions?
    private let queue = DispatchQueue(label: "nook.ddc", qos: .userInitiated)

    init() {
        guard let coreDisplay = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
              let ioKit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let info = dlsym(coreDisplay, "CoreDisplay_DisplayCreateInfoDictionary"),
              let create = dlsym(ioKit, "IOAVServiceCreateWithService"),
              let read = dlsym(ioKit, "IOAVServiceReadI2C"),
              let write = dlsym(ioKit, "IOAVServiceWriteI2C")
        else {
            functions = nil
            return
        }
        functions = Functions(info: unsafeBitCast(info, to: InfoFn.self),
                              create: unsafeBitCast(create, to: CreateFn.self),
                              read: unsafeBitCast(read, to: TransferFn.self),
                              write: unsafeBitCast(write, to: TransferFn.self))
    }

    var isAvailable: Bool { functions != nil }

    /// The display's port and the control's reading, or nil when there's no port or no answer.
    func probe(_ display: CGDirectDisplayID, control: UInt8) async -> (port: DDCPort, reading: DDC.Reading)? {
        await withCheckedContinuation { done in
            queue.async {
                guard let port = self.port(for: display), let reading = self.read(control, from: port) else {
                    return done.resume(returning: nil)
                }
                done.resume(returning: (port, reading))
            }
        }
    }

    func set(_ port: DDCPort, control: UInt8, value: UInt16) async {
        await withCheckedContinuation { done in
            queue.async {
                let message = DDC.setMessage(control: control, value: value)
                var tries = 0
                while !self.send(message, to: port), tries < 2 {
                    tries += 1
                    usleep(20_000)
                }
                // Monitors drop a message that follows another too closely.
                usleep(50_000)
                done.resume()
            }
        }
    }

    /// Monitors take varying time to answer, so each retry waits longer before reading.
    private func read(_ control: UInt8, from port: DDCPort) -> DDC.Reading? {
        guard let functions else { return nil }
        for wait: UInt32 in [50_000, 90_000, 150_000] {
            if send(DDC.getMessage(control: control), to: port) {
                usleep(wait)
                var reply = [UInt8](repeating: 0, count: 12)
                let status = reply.withUnsafeMutableBytes {
                    functions.read(port.service, DDC.monitorAddress, DDC.hostAddress, $0.baseAddress!, UInt32($0.count))
                }
                if status == kIOReturnSuccess, let reading = DDC.reading(from: reply, control: control) { return reading }
            }
            usleep(40_000)
        }
        return nil
    }

    private func send(_ message: [UInt8], to port: DDCPort) -> Bool {
        guard let functions else { return false }
        var bytes = message
        return bytes.withUnsafeMutableBytes {
            functions.write(port.service, DDC.monitorAddress, DDC.hostAddress, $0.baseAddress!, UInt32($0.count))
        } == kIOReturnSuccess
    }

    /// CoreDisplay names the framebuffer driving the display; its external AV service is the I2C link.
    private func port(for display: CGDirectDisplayID) -> DDCPort? {
        guard let functions,
              let info = functions.info(display)?.takeRetainedValue() as? [String: Any],
              let location = info["IODisplayLocation"] as? String
        else { return nil }
        let framebuffer = IORegistryEntryFromPath(kIOMainPortDefault, location)
        guard framebuffer != 0 else { return nil }
        defer { IOObjectRelease(framebuffer) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(framebuffer, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iterator) }
        while true {
            let entry = IOIteratorNext(iterator)
            guard entry != 0 else { return nil }
            defer { IOObjectRelease(entry) }
            guard IOObjectConformsTo(entry, "DCPAVServiceProxy") != 0,
                  IORegistryEntryCreateCFProperty(entry, "Location" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String == "External",
                  let service = functions.create(kCFAllocatorDefault, entry)?.takeRetainedValue()
            else { continue }
            return DDCPort(service)
        }
    }
}
