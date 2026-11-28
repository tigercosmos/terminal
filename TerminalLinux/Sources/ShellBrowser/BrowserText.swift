//
//  BrowserText.swift
//  TerminalLinux
//

import Foundation
import TerminalResources

/// Every string the browser pane shows a user, in one place.
///
/// Through `AppLocalization`, under the exact English of
/// `terminal/Localizable.xcstrings` wherever terminal/BrowserView.swift shows
/// the same text, so that catalog's translations carry over. The few the
/// Linux pane adds are listed in `newKeys`.
enum BrowserText {
    /// Keys the macOS catalog has no entry for yet. Each needs a Japanese and
    /// a Simplified Chinese translation when it is added.
    static let newKeys: Set<String> = [
        "Stop Dialogs from This Page",
        "This file can’t be shown here, and Terminal’s browser doesn’t download files.",
        "The website’s certificate is not trusted, so the connection is not private.",
        "Web pages are not shown: WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS turns off the browser’s sandbox in Terminal’s environment.",
    ]

    // MARK: The toolbar, worded as `BrowserView.toolbar`

    static var back: String { AppLocalization.string("Back") }
    static var forward: String { AppLocalization.string("Forward") }
    static var reloadPage: String { AppLocalization.string("Reload Page") }
    static var stop: String { AppLocalization.string("Stop") }
    static var share: String { AppLocalization.string("Share") }
    static var copyAddress: String { AppLocalization.string("Copy Address") }
    static var openInDefaultBrowser: String { AppLocalization.string("Open in Default Browser") }
    static var addressPlaceholder: String { AppLocalization.string("Search or enter website name") }

    // MARK: The error state, worded as `BrowserView.errorState`

    static var couldNotLoad: String { AppLocalization.string("This webpage couldn’t be loaded.") }
    static var tryAgain: String { AppLocalization.string("Try Again") }
    static var stoppedResponding: String { AppLocalization.string("The webpage stopped responding.") }

    static var untrustedCertificate: String {
        AppLocalization.string(
            "The website’s certificate is not trusted, so the connection is not private.",
            comment: "Browser pane error for a page whose TLS certificate failed verification. There is no way past it."
        )
    }

    static var sandboxDisabled: String {
        AppLocalization.string(
            "Web pages are not shown: WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS turns off the browser’s sandbox in Terminal’s environment.",
            comment: "Browser pane message when the environment disables WebKit's sandbox. Keep the variable name as is."
        )
    }

    static var downloadRefused: String {
        AppLocalization.string(
            "This file can’t be shown here, and Terminal’s browser doesn’t download files.",
            comment: "Browser pane notice after a page served a file instead of a page, or started a download."
        )
    }

    static var close: String { AppLocalization.string("Close") }

    // MARK: JavaScript dialogs, worded as `BrowserTab`'s alert panels

    static var webpage: String { AppLocalization.string("Webpage") }
    static var ok: String { AppLocalization.string("OK") }
    static var cancel: String { AppLocalization.string("Cancel") }

    static var stopDialogs: String {
        AppLocalization.string(
            "Stop Dialogs from This Page",
            comment: "Button on a web page's alert, confirm or prompt that answers every further one from the same site without showing it."
        )
    }

    // MARK: The link menu, worded as `BrowserWebView.willOpenMenu`

    static var openLinkInNewTab: String { AppLocalization.string("Open Link in New Tab") }
    static var openLinkInNewPane: String { AppLocalization.string("Open Link in New Pane") }
    static var openLinkInNewWindow: String { AppLocalization.string("Open Link in New Window") }
}
