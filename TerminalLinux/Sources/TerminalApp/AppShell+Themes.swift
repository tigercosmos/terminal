//
//  AppShell+Themes.swift
//  TerminalLinux
//
//  The app's side of terminal/TerminalCLIService.swift's theme catalog
//  (`writeState`) and previews at c8401e4.
//

import AutomationService
import ShellSettings

extension AppShell {
    /// What `terminal +themes` lists and previews: the settings piece's
    /// catalog and `Appearance`'s unsaved preview, handed to the automation
    /// service, which neither of them imports.
    func installThemeAutomation() {
        guard let automation else { return }
        automation.themeCatalog = { [weak self] in
            let themes = ThemeCatalog.listing().map {
                AutomationThemeCatalog.Theme(
                    name: $0.name, isDark: $0.isDark, background: $0.background, foreground: $0.foreground
                )
            }
            guard let self else {
                return AutomationThemeCatalog(isDark: true, selectedDark: "", selectedLight: "", themes: themes)
            }
            return AutomationThemeCatalog(
                isDark: appearance.isDark, selectedDark: settings.themeDark, selectedLight: settings.themeLight,
                themes: themes
            )
        }
        automation.router.themePreviews.control = AutomationThemeControl(
            preview: { [weak self] name, dark in self?.appearance.beginPreview(theme: name, dark: dark) ?? false },
            save: { [weak self] name, dark in self?.appearance.save(theme: name, dark: dark) ?? false },
            restore: { [weak self] in self?.appearance.endPreview() }
        )
    }
}
