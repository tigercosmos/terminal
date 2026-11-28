//
//  main.swift
//  TerminalLinux
//

// The `terminal` command: opens projects in the running app and drives its
// panes over the automation socket. A binary of its own on Linux — macOS
// runs the app's binary in a CLI mode — so agent hooks, which run it often
// under a short timeout, never load GTK. Each pane finds it on `PATH` as
// `terminal` (`AutomationService`); see `TerminalCommandLine`.

TerminalCommandLine.main()
