//
//  CheckEnvironment.swift
//  TerminalLinux
//

#if canImport(Glibc)
import Glibc
#endif
import Foundation
import TerminalCore

/// What a check takes out of its own environment before it starts anything.
/// Every check program calls these first thing in its `main.swift`.
///
/// A check runs real shells, and some a real ssh, and everything it starts
/// inherits this process's environment. Started from the user's desktop
/// session, that names the user's ssh agent and keyring: a pane's ssh would
/// offer the user's keys, and Terminal's own connections — which repeat the
/// pane's `SSH_AUTH_SOCK` — would carry its path. A check reaches only its
/// own throwaway server, with the key it generated itself.
package enum CheckEnvironment {
    package static let agentVariables = ["SSH_AUTH_SOCK", "SSH_AGENT_PID", "SSH_ASKPASS", "GNOME_KEYRING_CONTROL"]

    /// Removes `agentVariables` from this process's environment.
    package static func dropAgents() {
        for name in agentVariables { unsetenv(name) }
    }

    /// Turns Mesa's shader cache off for this process and what it starts.
    /// Mesa keeps it under `$XDG_CACHE_HOME`, or else under the home the
    /// password database names — not `$HOME` — so a check run without its
    /// own cache folder wrote into the user's real
    /// `~/.cache/mesa_shader_cache`. `MESA_SHADER_CACHE_DISABLE` is the
    /// switch Mesa 23 reads; with it set, no cache file is opened at all.
    package static func dropShaderCache() {
        setenv(shaderCacheVariable, "true", 1)
    }

    package static let shaderCacheVariable = "MESA_SHADER_CACHE_DISABLE"

    /// The language the checks' expected text is written in.
    package static let language = "en"

    /// Makes every lookup of the app's text in this process answer in
    /// `language`, whatever the caller's locale: a check compares prompts,
    /// titles and menus with English text, and the display gate passes the
    /// caller's `LANG` through, so under `ja_JP.UTF-8` a prompt came up in
    /// Japanese and the check failed. The process's own locale — GTK's, and
    /// the shells' it starts — is left as it is (`StringLocalization`'s
    /// override reaches no other program). The shell check sets other
    /// languages for a moment and comes back to this one.
    package static func useCheckLanguage() {
        StringLocalization.preferredLanguagesOverride = [language]
    }

    /// Forgets the session bus, for a check that needs none: the desktop's
    /// input method daemon and everything else on it stay out (an IBus or
    /// fcitx5 module would send injected keys to the user's daemon, and its
    /// candidate window to the desktop).
    package static func dropSessionBus() {
        unsetenv("DBUS_SESSION_BUS_ADDRESS")
    }
}
