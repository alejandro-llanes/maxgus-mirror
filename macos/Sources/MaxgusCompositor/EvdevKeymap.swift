import AppKit
import Foundation

/// Translates macOS `NSEvent` virtual keycodes, modifier flags, and mouse buttons
/// into Linux `evdev` scancodes and XKB modifier bitmasks for Wayland (`wl_keyboard`, `wl_pointer`).
public enum EvdevKeymap {
    // Linux evdev mouse buttons (<linux/input-event-codes.h>)
    public static let btnLeft: UInt32 = 0x110
    public static let btnRight: UInt32 = 0x111
    public static let btnMiddle: UInt32 = 0x112

    public static func evdevButton(for mouseButtonNumber: Int) -> UInt32 {
        switch mouseButtonNumber {
        case 0: btnLeft
        case 1: btnRight
        case 2: btnMiddle
        default: btnLeft + UInt32(max(0, mouseButtonNumber))
        }
    }

    /// Converts macOS `NSEvent.ModifierFlags` to standard XKB `depressed` modifier mask:
    /// Shift=1, CapsLock=2, Control=4, Mod1(Alt)=8, Mod4(Super)=64.
    /// When `mapCommandToControl` is true, macOS Command maps to XKB Control (4)
    /// so Cmd+C/V/A/Z/F work naturally inside Linux applications.
    public static func xkbModifiers(
        from flags: NSEvent.ModifierFlags,
        mapCommandToControl: Bool = true
    ) -> (depressed: UInt32, locked: UInt32) {
        var depressed: UInt32 = 0
        var locked: UInt32 = 0
        if flags.contains(.shift) { depressed |= 1 }
        if flags.contains(.capsLock) { locked |= 2 }
        if flags.contains(.control) { depressed |= 4 }
        if flags.contains(.option) { depressed |= 8 }
        if flags.contains(.command) {
            depressed |= mapCommandToControl ? 4 : 64
        }
        return (depressed, locked)
    }

    /// Returns true for macOS-native app/window shortcuts (`Cmd+Q`, `Cmd+H`, `Cmd+M`)
    /// that should remain handled by macOS rather than forwarded to Linux.
    public static func isMacSystemShortcut(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard modifiers.contains(.command) else { return false }
        switch keyCode {
        case 0x0C, // Q (Quit)
             0x04, // H (Hide)
             0x2E: // M (Minimize)
            return true
        default:
            return false
        }
    }

    /// Maps macOS Carbon/AppKit virtual keycodes (`NSEvent.keyCode`) to Linux `evdev` keycodes.
    public static func evdevKeycode(
        for macKeyCode: UInt16,
        mapCommandToControl: Bool = true
    ) -> UInt32? {
        if mapCommandToControl {
            if macKeyCode == 0x37 { return 29 }  // LeftCommand -> KEY_LEFTCTRL
            if macKeyCode == 0x36 { return 97 }  // RightCommand -> KEY_RIGHTCTRL
        }
        return macToEvdev[macKeyCode]
    }

    private static let macToEvdev: [UInt16: UInt32] = [
        // Letters (ANSI US layout positions -> evdev)
        0x00: 30, // A -> KEY_A
        0x0B: 48, // B -> KEY_B
        0x08: 46, // C -> KEY_C
        0x02: 32, // D -> KEY_D
        0x0E: 18, // E -> KEY_E
        0x03: 33, // F -> KEY_F
        0x05: 34, // G -> KEY_G
        0x04: 35, // H -> KEY_H
        0x22: 23, // I -> KEY_I
        0x26: 36, // J -> KEY_J
        0x28: 37, // K -> KEY_K
        0x25: 38, // L -> KEY_L
        0x2E: 50, // M -> KEY_M
        0x2D: 49, // N -> KEY_N
        0x1F: 24, // O -> KEY_O
        0x23: 25, // P -> KEY_P
        0x0C: 16, // Q -> KEY_Q
        0x0F: 19, // R -> KEY_R
        0x01: 31, // S -> KEY_S
        0x11: 20, // T -> KEY_T
        0x20: 22, // U -> KEY_U
        0x09: 47, // V -> KEY_V
        0x0D: 17, // W -> KEY_W
        0x07: 45, // X -> KEY_X
        0x10: 21, // Y -> KEY_Y
        0x06: 44, // Z -> KEY_Z

        // Number row
        0x12: 2,  // 1 -> KEY_1
        0x13: 3,  // 2 -> KEY_2
        0x14: 4,  // 3 -> KEY_3
        0x15: 5,  // 4 -> KEY_4
        0x17: 6,  // 5 -> KEY_5
        0x16: 7,  // 6 -> KEY_6
        0x1A: 8,  // 7 -> KEY_7
        0x1C: 9,  // 8 -> KEY_8
        0x19: 10, // 9 -> KEY_9
        0x1D: 11, // 0 -> KEY_0

        // Punctuation & Editing
        0x24: 28, // Return -> KEY_ENTER
        0x30: 15, // Tab -> KEY_TAB
        0x31: 57, // Space -> KEY_SPACE
        0x33: 14, // Delete (Backspace) -> KEY_BACKSPACE
        0x35: 1,  // Escape -> KEY_ESC
        0x75: 111,// Forward Delete -> KEY_DELETE
        0x1B: 12, // Minus -> KEY_MINUS
        0x18: 13, // Equal -> KEY_EQUAL
        0x21: 26, // LeftBracket -> KEY_LEFTBRACE
        0x1E: 27, // RightBracket -> KEY_RIGHTBRACE
        0x2A: 43, // Backslash -> KEY_BACKSLASH
        0x29: 39, // Semicolon -> KEY_SEMICOLON
        0x27: 40, // Quote -> KEY_APOSTROPHE
        0x32: 41, // Grave -> KEY_GRAVE
        0x2B: 51, // Comma -> KEY_COMMA
        0x2F: 52, // Period -> KEY_DOT
        0x2C: 53, // Slash -> KEY_SLASH

        // Modifiers
        0x38: 42, // LeftShift -> KEY_LEFTSHIFT
        0x3C: 54, // RightShift -> KEY_RIGHTSHIFT
        0x3B: 29, // LeftControl -> KEY_LEFTCTRL
        0x3E: 97, // RightControl -> KEY_RIGHTCTRL
        0x3A: 56, // LeftOption -> KEY_LEFTALT
        0x3D: 100,// RightOption -> KEY_RIGHTALT
        0x37: 125,// LeftCommand -> KEY_LEFTMETA
        0x36: 126,// RightCommand -> KEY_RIGHTMETA
        0x39: 58, // CapsLock -> KEY_CAPSLOCK

        // Navigation & Arrows
        0x7E: 103,// UpArrow -> KEY_UP
        0x7D: 108,// DownArrow -> KEY_DOWN
        0x7B: 105,// LeftArrow -> KEY_LEFT
        0x7C: 106,// RightArrow -> KEY_RIGHT
        0x73: 102,// Home -> KEY_HOME
        0x77: 107,// End -> KEY_END
        0x74: 104,// PageUp -> KEY_PAGEUP
        0x79: 109,// PageDown -> KEY_PAGEDOWN

        // Function keys
        0x7A: 59, // F1
        0x78: 60, // F2
        0x63: 61, // F3
        0x76: 62, // F4
        0x60: 63, // F5
        0x61: 64, // F6
        0x62: 65, // F7
        0x64: 66, // F8
        0x65: 67, // F9
        0x6D: 68, // F10
        0x67: 87, // F11
        0x6F: 88, // F12

        // Numpad
        0x52: 82, // KP0
        0x53: 79, // KP1
        0x54: 80, // KP2
        0x55: 81, // KP3
        0x56: 75, // KP4
        0x57: 76, // KP5
        0x58: 77, // KP6
        0x59: 71, // KP7
        0x5B: 72, // KP8
        0x5C: 73, // KP9
        0x45: 78, // KPPlus
        0x4E: 74, // KPMinus
        0x43: 55, // KPMultiply
        0x4B: 98, // KPDivide
        0x41: 83, // KPDot
        0x4C: 96, // KPEnter
    ]
}
