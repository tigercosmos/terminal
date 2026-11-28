//
//  GtkTestSupport.swift
//  TerminalLinux
//

import GtkTestSupport

/// Whether GTK could open a display for this test process: GTK alone, no
/// libadwaita (`GtkTestDisplay`, which says how to run these on a display).
/// The main-loop drain, `owned`, `Log` and `FinalizationWatch` are the
/// shared ones in `Tests/GtkTestSupport`.
enum TestDisplay {
    static let isAvailable: Bool = GtkTestDisplay.open(adwaita: false)

    static func check() -> Bool { isAvailable }
}

/// A Swift object whose release the tests watch through `weak` references.
final class Tracked {
    let name: String

    init(_ name: String) {
        self.name = name
    }
}
