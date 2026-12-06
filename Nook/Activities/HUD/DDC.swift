/// DDC/CI, the VESA standard a monitor takes its settings over the display cable with: the messages
/// that read and set one of its controls. Only the bytes; `DDCLink` sends them.
nonisolated enum DDC {
    /// The brightness control (VCP code 0x10, "luminance").
    static let brightness: UInt8 = 0x10
    /// The monitor's 7-bit I2C address (0x6E on the wire) and the host's address, which leads every message.
    static let monitorAddress: UInt32 = 0x37
    static let hostAddress: UInt32 = 0x51

    /// A control's value and the most the monitor allows it, as the monitor reported them.
    struct Reading: Equatable, Sendable {
        var current: UInt16
        let maximum: UInt16

        var level: Float { Float(current) / Float(maximum) }
    }

    /// Asks for a control's value and maximum.
    static func getMessage(control: UInt8) -> [UInt8] {
        signed([0x01, control])
    }

    /// Sets a control.
    static func setMessage(control: UInt8, value: UInt16) -> [UInt8] {
        signed([0x03, control, UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    /// The monitor's answer to `getMessage`, or nil when it's garbled, refused, about another control,
    /// or reports a maximum of 0. The reply runs: source 0x6E, length, 0x02, result (0 is supported),
    /// control, type, maximum (2 bytes), current (2 bytes), checksum.
    static func reading(from reply: [UInt8], control: UInt8) -> Reading? {
        guard reply.count >= 11, reply[0] == 0x6E, reply[1] == 0x88, reply[2] == 0x02, reply[3] == 0x00, reply[4] == control,
              checksum(reply[0..<10], seed: 0x50) == reply[10]
        else { return nil }
        let maximum = UInt16(reply[6]) << 8 | UInt16(reply[7])
        let current = UInt16(reply[8]) << 8 | UInt16(reply[9])
        guard maximum > 0 else { return nil }
        return Reading(current: min(current, maximum), maximum: maximum)
    }

    /// Length first, checksum last. The checksum covers the monitor's and host's addresses too, though
    /// the I2C transfer sends those itself.
    private static func signed(_ payload: [UInt8]) -> [UInt8] {
        let body = [0x80 | UInt8(payload.count)] + payload
        return body + [checksum(body[...], seed: 0x6E ^ UInt8(hostAddress))]
    }

    /// XOR of every byte. Replies are checked against the host's 0x50, as the standard has it.
    private static func checksum(_ bytes: ArraySlice<UInt8>, seed: UInt8) -> UInt8 {
        bytes.reduce(seed, ^)
    }
}
