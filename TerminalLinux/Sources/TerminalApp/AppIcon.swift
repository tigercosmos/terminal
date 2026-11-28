//
//  AppIcon.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import CGtk
import Foundation
import TerminalResources
import WorkspaceModel

/// The icon every window of the app carries, so the dock, the task switcher
/// and the window list show Terminal's own icon whether or not its desktop
/// entry is installed.
///
/// A desktop takes an app's icon from its `.desktop` file, which only
/// `make install` writes (`DesktopEntry`). A build run from the checkout
/// (`make run`) has none, and then the desktop falls back to the icon the
/// window itself carries — which was nothing, so it drew a generic one.
///
/// GTK 4 takes a window's icon by name alone and reads it from the icon
/// theme. Installed, the name resolves: the desktop entry's icons are in the
/// user's data directory, where the theme looks. Otherwise the theme is
/// pointed at a directory of the app's own, laid out as a theme and holding
/// nothing but links to the icon set the build already has (`AppResources`):
/// no icon is copied, and nothing is written outside the app's cache
/// directory.
package enum AppIcon {
    /// The icon's name in the theme: the application ID, as the desktop
    /// entry's `Icon=` names it.
    package static let name = AppPaths.applicationID

    /// Names the icon for every window made after it, and makes the name
    /// resolve. Once per process, after the display exists.
    ///
    /// Nothing here can fail the launch: with no icon set, or a cache
    /// directory that cannot be written, windows keep the generic icon they
    /// had.
    @MainActor
    package static func install(cacheDirectory: URL, iconSet: URL? = AppResources.iconSetDirectory) {
        gtk_window_set_default_icon_name(name)
        guard let display = gdk_display_get_default(),
              let theme = gtk_icon_theme_get_for_display(display),
              gtk_icon_theme_has_icon(theme, name) == 0,
              let iconSet, let directory = themeDirectory(in: cacheDirectory, iconSet: iconSet)
        else { return }
        gtk_icon_theme_add_search_path(theme, directory.path)
    }

    /// A directory GTK reads as part of the `hicolor` theme —
    /// `hicolor/<n>x<n>/apps/<name>.png` for each size `iconSet` has — made
    /// under `cache`, each file a link to the icon set's own. Nil when
    /// `iconSet` has no size at all or the directory cannot be made.
    ///
    /// A link that already names the right file is left alone; any other is
    /// replaced by renaming a new link over it, so a reader never finds the
    /// name missing and nothing is deleted.
    static func themeDirectory(in cache: URL, iconSet: URL) -> URL? {
        let root = cache.appendingPathComponent("icon-theme", isDirectory: true)
        var linked = 0
        for size in DesktopEntry.iconSizes {
            let source = DesktopEntry.iconSource(size: size, in: iconSet).path
            guard access(source, R_OK) == 0 else { continue }
            let directory = root.appendingPathComponent("hicolor/\(size)x\(size)/apps", isDirectory: true)
            let link = directory.appendingPathComponent("\(name).png").path
            if (try? FileManager.default.destinationOfSymbolicLink(atPath: link)) == source {
                linked += 1
                continue
            }
            guard (try? AppPaths.createDirectory(at: directory)) != nil else { continue }
            // Its own name first: `symlink` refuses a name that is taken.
            let fresh = directory.appendingPathComponent(".\(name).\(UUID().uuidString)").path
            guard symlink(source, fresh) == 0 else { continue }
            if rename(fresh, link) == 0 { linked += 1 }
        }
        return linked > 0 ? root : nil
    }
}
