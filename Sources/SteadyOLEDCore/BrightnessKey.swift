import Foundation

/// Decodes the packed `data1` field of an NX_SYSDEFINED auxiliary key event.
public struct BrightnessKey: Equatable, Sendable {
    public let direction: Int
    public let isDown: Bool

    public init?(data1: Int) {
        switch (data1 & 0xFFFF_0000) >> 16 {
        case 2: direction = 1       // NX_KEYTYPE_BRIGHTNESS_UP
        case 3: direction = -1      // NX_KEYTYPE_BRIGHTNESS_DOWN
        default: return nil
        }
        isDown = (data1 & 0xFF00) >> 8 == 0x0A
    }
}
