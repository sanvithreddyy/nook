import CoreGraphics
import Testing

/// Brightness keys on any display: which display a press changes, how far, and the DDC/CI messages
/// that set an external monitor.
struct BrightnessTests {
    // MARK: DDC messages

    /// The bytes a DDC/CI host sends to read brightness: length, "get VCP", control 0x10, checksum
    /// over 0x6E 0x51 and the rest.
    @Test func getMessage() {
        #expect(DDC.getMessage(control: DDC.brightness) == [0x82, 0x01, 0x10, 0xAC])
    }

    @Test func setMessage() {
        #expect(DDC.setMessage(control: DDC.brightness, value: 50) == [0x84, 0x03, 0x10, 0x00, 0x32, 0x9A])
        #expect(DDC.setMessage(control: DDC.brightness, value: 0x0102) == [0x84, 0x03, 0x10, 0x01, 0x02, 0xAB])
    }

    /// A monitor at 50 of 100, as it answers; checked against the host's 0x50.
    private let reply: [UInt8] = [0x6E, 0x88, 0x02, 0x00, 0x10, 0x00, 0x00, 0x64, 0x00, 0x32, 0xF2]

    @Test func readsAReply() {
        #expect(DDC.reading(from: reply, control: DDC.brightness) == DDC.Reading(current: 50, maximum: 100))
        // The link reads a byte more than the reply holds.
        #expect(DDC.reading(from: reply + [0], control: DDC.brightness)?.level == 0.5)
    }

    @Test func refusesABadReply() {
        var garbled = reply
        garbled[9] = 0x33
        #expect(DDC.reading(from: garbled, control: DDC.brightness) == nil)
        #expect(DDC.reading(from: Array(reply.prefix(10)), control: DDC.brightness) == nil)
        #expect(DDC.reading(from: [UInt8](repeating: 0, count: 12), control: DDC.brightness) == nil)
        // About another control.
        #expect(DDC.reading(from: reply, control: 0x12) == nil)
    }

    /// Result 1 is the monitor saying it has no such control; a maximum of 0 can't make a level.
    @Test func refusesAnUnsupportedControl() {
        #expect(DDC.reading(from: resigned(reply, 3, 0x01), control: DDC.brightness) == nil)
        #expect(DDC.reading(from: resigned(resigned(reply, 6, 0), 7, 0), control: DDC.brightness) == nil)
    }

    /// A current value past the maximum reads as the maximum.
    @Test func clampsToTheMaximum() {
        let over = resigned(reply, 9, 0x70)
        #expect(DDC.reading(from: over, control: DDC.brightness) == DDC.Reading(current: 100, maximum: 100))
    }

    /// The reply with one byte changed and its checksum made good again.
    private func resigned(_ bytes: [UInt8], _ index: Int, _ value: UInt8) -> [UInt8] {
        var changed = bytes
        changed[index] = value
        changed[10] = changed[0..<10].reduce(0x50, ^)
        return changed
    }

    // MARK: Steps

    @Test func stepsOnTheGrid() {
        #expect(BrightnessStep.next(from: 0.5, up: true, fine: false) == 0.5625)
        #expect(BrightnessStep.next(from: 0.5, up: false, fine: true) == 0.484375)
        // A monitor's whole-number level snaps to the nearest step first: 50 of 100 is 0.5.
        #expect(BrightnessStep.next(from: 0.51, up: true, fine: false) == 0.5625)
        #expect(BrightnessStep.next(from: 1, up: true, fine: false) == 1)
        #expect(BrightnessStep.next(from: 0, up: false, fine: true) == 0)
    }

    /// Sixteen presses take a monitor with a maximum of 100 from 0 to 100 and back, a step each time,
    /// with its whole-number values.
    @Test func monitorValuesStepEvenly() {
        var value: UInt16 = 0
        var seen: [UInt16] = []
        for _ in 0..<16 {
            let next = BrightnessStep.next(from: Float(value) / 100, up: true, fine: false)
            value = UInt16((next * 100).rounded())
            seen.append(value)
        }
        #expect(seen == [6, 13, 19, 25, 31, 38, 44, 50, 56, 63, 69, 75, 81, 88, 94, 100])
        for _ in 0..<16 {
            value = UInt16((BrightnessStep.next(from: Float(value) / 100, up: false, fine: false) * 100).rounded())
        }
        #expect(value == 0)
    }

    // MARK: Which display

    @Test func pointerOnAMonitorNookCanSet() {
        #expect(BrightnessTarget.choose(underPointer: 3, canSet: { $0 == 3 }, builtInAvailable: true) == .external(3))
        #expect(BrightnessTarget.choose(underPointer: 3, canSet: { $0 == 3 }, builtInAvailable: false) == .external(3))
    }

    /// A monitor that didn't answer, the built-in screen itself, or the pointer between screens: the
    /// built-in screen, as macOS does, or macOS itself without one.
    @Test func otherwiseTheBuiltInScreen() {
        #expect(BrightnessTarget.choose(underPointer: 3, canSet: { _ in false }, builtInAvailable: true) == .builtIn)
        #expect(BrightnessTarget.choose(underPointer: 1, canSet: { $0 == 3 }, builtInAvailable: true) == .builtIn)
        #expect(BrightnessTarget.choose(underPointer: nil, canSet: { _ in true }, builtInAvailable: true) == .builtIn)
        #expect(BrightnessTarget.choose(underPointer: 3, canSet: { _ in false }, builtInAvailable: false) == nil)
    }
}
