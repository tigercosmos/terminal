//
//  NestedInput.swift
//  TerminalLinux
//

import Foundation

/// Real input events, injected through XTest into a nested X server and
/// nowhere else.
///
/// XTest events are indistinguishable from a person's: they go through the
/// server's input queue, reach GDK over the wire as ordinary XInput 2 events
/// and travel GTK's controllers exactly as a hand on a mouse would. That is
/// what makes them worth having, and also what makes them dangerous — sent to
/// the user's desktop they would type and click into whatever is open there.
/// So the injector refuses any display it cannot prove is a nested server
/// this check was explicitly pointed at; see `NestedDisplay`.
///
/// Xlib and libXtst are loaded with `dlopen`: their headers are not installed
/// here, and `CGtk` deliberately keeps Xlib's names out of every module.
package final class NestedInput {
    package let displayName: String
    private let display: OpaquePointer
    private let x: XLibrary

    /// Opens its own connection to `displayName` once the guard accepts it.
    package init(displayName: String, expected: String) throws {
        try NestedDisplay.validate(displayName, expected: expected)
        let library = try XLibrary()
        guard let display = displayName.withCString({ library.openDisplay($0) }) else {
            throw CheckFailure("could not open display \(displayName)")
        }
        self.displayName = displayName
        self.display = display
        x = library
    }

    deinit {
        _ = x.closeDisplay(display)
    }

    // MARK: - Pointer

    /// Moves the pointer to a point on the root window, in device pixels.
    package func move(toRootX rootX: Int, y rootY: Int) {
        _ = x.fakeMotion(display, -1, Int32(rootX), Int32(rootY), 0)
        sync()
    }

    /// Button 1 primary, 2 middle, 3 secondary, 4 and 5 the wheel.
    package func button(_ number: UInt32, down: Bool) {
        _ = x.fakeButton(display, number, down ? 1 : 0, 0)
        sync()
    }

    package func click(_ number: UInt32, count: Int = 1) {
        for _ in 0..<count {
            button(number, down: true)
            button(number, down: false)
        }
    }

    // MARK: - Keys

    package func key(_ keysym: UInt, down: Bool) {
        let code = keycode(keysym)
        guard code != 0 else { return }
        _ = x.fakeKey(display, UInt32(code), down ? 1 : 0, 0)
        sync()
    }

    package func tap(_ keysym: UInt, holding modifiers: [UInt] = []) {
        modifiers.forEach { key($0, down: true) }
        key(keysym, down: true)
        key(keysym, down: false)
        modifiers.reversed().forEach { key($0, down: false) }
    }

    /// Types ASCII text key by key, holding Shift for the characters that
    /// need it in the server's keymap.
    package func type(_ text: String) {
        for scalar in text.unicodeScalars {
            let keysym = UInt(scalar.value)
            let code = keycode(keysym)
            let shifted = code != 0 && x.keycodeToKeysym(display, code, 0, 0) != keysym
            tap(keysym, holding: shifted ? [Keysym.shiftL] : [])
        }
    }

    package func keycode(_ keysym: UInt) -> UInt8 {
        x.keysymToKeycode(display, keysym)
    }

    /// The keysyms on each of the eight modifiers, for the report: which
    /// real keys GDK will read as Alt, Meta and Super.
    package func modifierMap() -> [String] {
        guard let map = x.getModifierMapping(display) else { return [] }
        defer { _ = x.freeModifierMapping(map) }
        let perModifier = Int(map.load(as: Int32.self))
        guard let codes = map.load(fromByteOffset: 8, as: UnsafeMutablePointer<UInt8>?.self) else { return [] }
        let names = ["Shift", "Lock", "Control", "Mod1", "Mod2", "Mod3", "Mod4", "Mod5"]
        return names.enumerated().map { index, name in
            let keys = (0..<perModifier).compactMap { slot -> String? in
                let code = codes[index * perModifier + slot]
                guard code != 0 else { return nil }
                let keysym = x.keycodeToKeysym(display, code, 0, 0)
                return x.keysymToString(keysym).map { String(cString: $0) } ?? "0x\(String(keysym, radix: 16))"
            }
            return "\(name): \(keys.joined(separator: " "))"
        }
    }

    // MARK: - Windows

    /// Where an X window's origin is on the root window.
    package func rootPosition(of window: UInt) -> (x: Int, y: Int) {
        var rootX: Int32 = 0
        var rootY: Int32 = 0
        var child: UInt = 0
        _ = x.translateCoordinates(display, window, x.defaultRootWindow(display), 0, 0, &rootX, &rootY, &child)
        return (Int(rootX), Int(rootY))
    }

    /// With no window manager in the nested server, a toplevel maps at the
    /// origin and stays wherever it is put.
    package func moveWindow(_ window: UInt, toX left: Int, y top: Int) {
        _ = x.moveWindow(display, window, Int32(left), Int32(top))
        sync()
    }

    /// Resizes a toplevel as a window manager does when the user drags its
    /// edge: the server applies it and sends GDK a `ConfigureNotify`, which
    /// is all GTK hears of a resize on X11.
    package func resizeWindow(_ window: UInt, width: Int, height: Int) {
        _ = x.resizeWindow(display, window, UInt32(width), UInt32(height))
        sync()
    }

    /// With no window manager, nobody gives a window the keyboard.
    package func focus(_ window: UInt) {
        _ = x.setInputFocus(display, window, 2 /* RevertToParent */, 0 /* CurrentTime */)
        sync()
    }

    private func sync() {
        _ = x.sync(display, 0)
    }
}

/// The X11 keysyms the checks press by name.
package enum Keysym {
    package static let shiftL: UInt = 0xffe1
    package static let controlL: UInt = 0xffe3
    package static let altL: UInt = 0xffe9
    package static let superL: UInt = 0xffeb
    package static let returnKey: UInt = 0xff0d
    package static let left: UInt = 0xff51
    package static let up: UInt = 0xff52
    package static let pageUp: UInt = 0xff55
    package static let pageDown: UInt = 0xff56
    package static let right: UInt = 0xff53
    package static let down: UInt = 0xff54
    package static let tab: UInt = 0xff09
    package static let backspace: UInt = 0xff08
    package static let escape: UInt = 0xff1b
    package static let f10: UInt = 0xffc7
}

/// The Xlib and XTest entry points the injector uses, resolved once.
private struct XLibrary {
    typealias OpenDisplay = @convention(c) (UnsafePointer<CChar>?) -> OpaquePointer?
    typealias CloseDisplay = @convention(c) (OpaquePointer?) -> Int32
    typealias Sync = @convention(c) (OpaquePointer?, Int32) -> Int32
    typealias KeysymToKeycode = @convention(c) (OpaquePointer?, UInt) -> UInt8
    typealias KeycodeToKeysym = @convention(c) (OpaquePointer?, UInt8, Int32, Int32) -> UInt
    typealias KeysymToString = @convention(c) (UInt) -> UnsafePointer<CChar>?
    typealias FakeMotion = @convention(c) (OpaquePointer?, Int32, Int32, Int32, UInt) -> Int32
    typealias FakeButton = @convention(c) (OpaquePointer?, UInt32, Int32, UInt) -> Int32
    typealias FakeKey = @convention(c) (OpaquePointer?, UInt32, Int32, UInt) -> Int32
    typealias TranslateCoordinates = @convention(c) (
        OpaquePointer?, UInt, UInt, Int32, Int32,
        UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<UInt>?
    ) -> Int32
    typealias DefaultRootWindow = @convention(c) (OpaquePointer?) -> UInt
    typealias MoveWindow = @convention(c) (OpaquePointer?, UInt, Int32, Int32) -> Int32
    typealias ResizeWindow = @convention(c) (OpaquePointer?, UInt, UInt32, UInt32) -> Int32
    typealias SetInputFocus = @convention(c) (OpaquePointer?, UInt, Int32, UInt) -> Int32
    typealias GetModifierMapping = @convention(c) (OpaquePointer?) -> UnsafeMutableRawPointer?
    typealias FreeModifierMapping = @convention(c) (UnsafeMutableRawPointer?) -> Int32

    let openDisplay: OpenDisplay
    let closeDisplay: CloseDisplay
    let sync: Sync
    let keysymToKeycode: KeysymToKeycode
    let keycodeToKeysym: KeycodeToKeysym
    let keysymToString: KeysymToString
    let fakeMotion: FakeMotion
    let fakeButton: FakeButton
    let fakeKey: FakeKey
    let translateCoordinates: TranslateCoordinates
    let defaultRootWindow: DefaultRootWindow
    let moveWindow: MoveWindow
    let resizeWindow: ResizeWindow
    let setInputFocus: SetInputFocus
    let getModifierMapping: GetModifierMapping
    let freeModifierMapping: FreeModifierMapping

    init() throws {
        guard let xlib = dlopen("libX11.so.6", RTLD_NOW), let xtest = dlopen("libXtst.so.6", RTLD_NOW) else {
            throw CheckFailure("could not load libX11.so.6 and libXtst.so.6")
        }
        func symbol<Function>(_ library: UnsafeMutableRawPointer, _ name: String, as _: Function.Type) throws -> Function {
            guard let address = dlsym(library, name) else { throw CheckFailure("missing \(name)") }
            return unsafeBitCast(address, to: Function.self)
        }
        openDisplay = try symbol(xlib, "XOpenDisplay", as: OpenDisplay.self)
        closeDisplay = try symbol(xlib, "XCloseDisplay", as: CloseDisplay.self)
        sync = try symbol(xlib, "XSync", as: Sync.self)
        keysymToKeycode = try symbol(xlib, "XKeysymToKeycode", as: KeysymToKeycode.self)
        keycodeToKeysym = try symbol(xlib, "XkbKeycodeToKeysym", as: KeycodeToKeysym.self)
        keysymToString = try symbol(xlib, "XKeysymToString", as: KeysymToString.self)
        translateCoordinates = try symbol(xlib, "XTranslateCoordinates", as: TranslateCoordinates.self)
        defaultRootWindow = try symbol(xlib, "XDefaultRootWindow", as: DefaultRootWindow.self)
        moveWindow = try symbol(xlib, "XMoveWindow", as: MoveWindow.self)
        resizeWindow = try symbol(xlib, "XResizeWindow", as: ResizeWindow.self)
        setInputFocus = try symbol(xlib, "XSetInputFocus", as: SetInputFocus.self)
        getModifierMapping = try symbol(xlib, "XGetModifierMapping", as: GetModifierMapping.self)
        freeModifierMapping = try symbol(xlib, "XFreeModifiermap", as: FreeModifierMapping.self)
        fakeMotion = try symbol(xtest, "XTestFakeMotionEvent", as: FakeMotion.self)
        fakeButton = try symbol(xtest, "XTestFakeButtonEvent", as: FakeButton.self)
        fakeKey = try symbol(xtest, "XTestFakeKeyEvent", as: FakeKey.self)
    }
}
