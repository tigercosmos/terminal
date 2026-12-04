//
//  XTestInput.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import CGtk

/// Real input for the opt-in input tests: pointer motion, buttons and keys
/// injected with XTest into an isolated X server, which GTK reads exactly as
/// a hand on a mouse and keyboard. Its own connection to that display, and
/// nothing else.
///
/// Through `dlopen`, as `CheckSupport`'s `NestedInput` does: the
/// XTest headers are not installed, and Xlib's names stay out of `CGtk`.
/// Refuses any display that is not one of this user's own Xvfb or Xephyr
/// servers (`GtkTestDisplay.privateDisplayRefusal`) — display 0 however
/// spelled, a desktop on another number, a name with a host; a test also
/// checks the name is the one `DISPLAY` names, so input goes only where its
/// own windows are.
public final class XTestInput {
    /// The keysyms the tests press.
    public enum Keysym {
        public static let shiftL: UInt = 0xffe1
        public static let controlL: UInt = 0xffe3
        public static let altL: UInt = 0xffe9
        public static let returnKey: UInt = 0xff0d
        public static let escape: UInt = 0xff1b
        public static let left: UInt = 0xff51
        public static let up: UInt = 0xff52
        public static let right: UInt = 0xff53
        public static let f2: UInt = 0xffbf
        public static let f10: UInt = 0xffc7
        public static let c: UInt = 0x63
    }

    private typealias OpenDisplay = @convention(c) (UnsafePointer<CChar>?) -> OpaquePointer?
    private typealias CloseDisplay = @convention(c) (OpaquePointer?) -> Int32
    private typealias Sync = @convention(c) (OpaquePointer?, Int32) -> Int32
    private typealias KeysymToKeycode = @convention(c) (OpaquePointer?, UInt) -> UInt8
    private typealias StringToKeysym = @convention(c) (UnsafePointer<CChar>?) -> UInt
    private typealias SetInputFocus = @convention(c) (OpaquePointer?, UInt, Int32, UInt) -> Int32
    private typealias TranslateCoordinates = @convention(c) (
        OpaquePointer?, UInt, UInt, Int32, Int32,
        UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<Int32>?, UnsafeMutablePointer<UInt>?
    ) -> Int32
    private typealias DefaultRootWindow = @convention(c) (OpaquePointer?) -> UInt
    private typealias FakeMotion = @convention(c) (OpaquePointer?, Int32, Int32, Int32, UInt) -> Int32
    private typealias FakeButton = @convention(c) (OpaquePointer?, UInt32, Int32, UInt) -> Int32
    private typealias FakeKey = @convention(c) (OpaquePointer?, UInt32, Int32, UInt) -> Int32

    private let display: OpaquePointer
    private let closeDisplay: CloseDisplay
    private let sync: Sync
    private let keysymToKeycode: KeysymToKeycode
    private let stringToKeysym: StringToKeysym
    private let setInputFocus: SetInputFocus
    private let translateCoordinates: TranslateCoordinates
    private let defaultRootWindow: DefaultRootWindow
    private let fakeMotion: FakeMotion
    private let fakeButton: FakeButton
    private let fakeKey: FakeKey

    /// A connection to the display `name`, or nil when it is not one of this
    /// user's private servers (`GtkTestDisplay.privateDisplayRefusal`), or
    /// Xlib, XTest or the display is missing.
    public init?(display name: String) {
        guard GtkTestDisplay.privateDisplayRefusal(name) == nil,
              let xlib = dlopen("libX11.so.6", RTLD_NOW), let xtest = dlopen("libXtst.so.6", RTLD_NOW),
              let open = dlsym(xlib, "XOpenDisplay"), let close = dlsym(xlib, "XCloseDisplay"),
              let sync = dlsym(xlib, "XSync"), let keycode = dlsym(xlib, "XKeysymToKeycode"),
              let keysym = dlsym(xlib, "XStringToKeysym"), let focus = dlsym(xlib, "XSetInputFocus"),
              let translate = dlsym(xlib, "XTranslateCoordinates"), let root = dlsym(xlib, "XDefaultRootWindow"),
              let motion = dlsym(xtest, "XTestFakeMotionEvent"), let button = dlsym(xtest, "XTestFakeButtonEvent"),
              let key = dlsym(xtest, "XTestFakeKeyEvent"),
              let display = name.withCString({ unsafeBitCast(open, to: OpenDisplay.self)($0) })
        else { return nil }
        self.display = display
        closeDisplay = unsafeBitCast(close, to: CloseDisplay.self)
        self.sync = unsafeBitCast(sync, to: Sync.self)
        keysymToKeycode = unsafeBitCast(keycode, to: KeysymToKeycode.self)
        stringToKeysym = unsafeBitCast(keysym, to: StringToKeysym.self)
        setInputFocus = unsafeBitCast(focus, to: SetInputFocus.self)
        translateCoordinates = unsafeBitCast(translate, to: TranslateCoordinates.self)
        defaultRootWindow = unsafeBitCast(root, to: DefaultRootWindow.self)
        fakeMotion = unsafeBitCast(motion, to: FakeMotion.self)
        fakeButton = unsafeBitCast(button, to: FakeButton.self)
        fakeKey = unsafeBitCast(key, to: FakeKey.self)
    }

    deinit {
        _ = closeDisplay(display)
    }

    // MARK: - On the root window

    /// The pointer to `point` on the root window, in X pixels.
    public func move(to point: (x: Int, y: Int)) {
        _ = fakeMotion(display, -1, Int32(point.x), Int32(point.y), 0)
        _ = sync(display, 0)
    }

    /// Button `number` (1 primary, 3 secondary) down or up where the pointer is.
    public func button(_ number: UInt32, down: Bool) {
        _ = fakeButton(display, number, down ? 1 : 0, 0)
        _ = sync(display, 0)
    }

    /// The key `keysym` down or up; nothing for a keysym the server's
    /// keymap has no key for.
    public func key(_ keysym: UInt, down: Bool) {
        let code = keysymToKeycode(display, keysym)
        guard code != 0 else { return }
        _ = fakeKey(display, UInt32(code), down ? 1 : 0, 0)
        _ = sync(display, 0)
    }

    /// Presses and releases `keysym` with `modifiers` held around it.
    public func tap(_ keysym: UInt, holding modifiers: [UInt] = []) {
        modifiers.forEach { key($0, down: true) }
        key(keysym, down: true)
        key(keysym, down: false)
        modifiers.reversed().forEach { key($0, down: false) }
    }

    /// Presses and releases the key named `name` ("Return", "a", "Menu"),
    /// with Control or Alt held when asked.
    public func key(_ name: String, control: Bool = false, alt: Bool = false) {
        let held = (control ? [Keysym.controlL] : []) + (alt ? [Keysym.altL] : [])
        tap(name.withCString { stringToKeysym($0) }, holding: held)
    }

    /// Gives the X window `window` the input focus: with no window manager
    /// on the server, nobody else does.
    public func focus(window: UInt) {
        _ = setInputFocus(display, window, 2 /* RevertToParent */, 0 /* CurrentTime */)
        _ = sync(display, 0)
    }

    // MARK: - On GTK's widgets

    /// Gives `window`'s X window the input focus.
    public func focus(_ window: UnsafeMutablePointer<GtkWidget>) {
        guard let xid = xid(of: window) else { return }
        focus(window: xid)
    }

    /// The pointer to `widget`'s centre.
    public func move(to widget: UnsafeMutablePointer<GtkWidget>) {
        guard let point = rootCenter(of: widget) else { return }
        move(to: point)
    }

    /// The pointer to the root window's far corner, outside every window.
    public func moveAway() {
        move(to: (x: 1790, y: 1190))
    }

    /// A click of `button` (1 primary, 3 secondary) on `widget`'s centre.
    public func click(_ widget: UnsafeMutablePointer<GtkWidget>, button: UInt32 = 1) {
        move(to: widget)
        _ = fakeButton(display, button, 1, 0)
        _ = fakeButton(display, button, 0, 0)
        _ = sync(display, 0)
    }

    private func xid(of window: UnsafeMutablePointer<GtkWidget>) -> UInt? {
        guard let native = gtk_widget_get_native(window), let surface = gtk_native_get_surface(native),
              terminal_gdk_surface_is_x11(surface) != 0 else { return nil }
        return gdk_x11_surface_get_xid(surface)
    }

    /// The widget's centre on the root window, in X pixels.
    private func rootCenter(of widget: UnsafeMutablePointer<GtkWidget>) -> (x: Int, y: Int)? {
        guard let native = gtk_widget_get_native(widget),
              let nativeWidget = terminal_gtk_widget(UnsafeMutableRawPointer(native)) else { return nil }
        var x = 0.0
        var y = 0.0
        guard gtk_widget_translate_coordinates(
            widget, nativeWidget, Double(gtk_widget_get_width(widget)) / 2, Double(gtk_widget_get_height(widget)) / 2, &x, &y
        ) != 0, let xid = xid(of: nativeWidget) else { return nil }
        var offsetX = 0.0
        var offsetY = 0.0
        gtk_native_get_surface_transform(native, &offsetX, &offsetY)
        var rootX: Int32 = 0
        var rootY: Int32 = 0
        var child: UInt = 0
        _ = translateCoordinates(display, xid, defaultRootWindow(display), Int32(x + offsetX), Int32(y + offsetY), &rootX, &rootY, &child)
        return (Int(rootX), Int(rootY))
    }
}
