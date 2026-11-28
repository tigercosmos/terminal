//
//  TestIsolationTests.swift
//  TerminalLinux
//

import Foundation
import TestScratch
import Testing

/// `TestIsolation.prepare`, which this target's `TestEnvironment` is: the
/// home and XDG directories, Git's configuration and askpass, all in one
/// scratch directory made once a process.
@Suite struct TestIsolationTests {
    @Test func everyDirectoryIsInOneBaseMadeOnce() {
        TestEnvironment.prepare()
        let base = TestIsolation.prepare(prefix: "another-prefix")
        #expect(base == TestIsolation.prepare(prefix: "shell-toolbar-home"), "the first call's base, whatever the prefix")
        #expect(base.hasPrefix("/tmp/shell-toolbar-home-"))
        let environment = ProcessInfo.processInfo.environment
        for (variable, name) in [("HOME", "home"), ("XDG_CONFIG_HOME", "config"), ("XDG_CACHE_HOME", "cache"),
                                 ("XDG_DATA_HOME", "data"), ("XDG_STATE_HOME", "state")] {
            #expect(environment[variable] == base + "/" + name)
            var isDirectory: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: base + "/" + name, isDirectory: &isDirectory) && isDirectory.boolValue)
        }
        #expect(environment["GIT_CONFIG_GLOBAL"] == "/dev/null" && environment["GIT_CONFIG_NOSYSTEM"] == "1")
        #expect(environment["GIT_CONFIG_KEY_1"] == "core.excludesFile")
        #expect(environment["SSH_ASKPASS"] == nil && environment["GIT_ASKPASS"] == nil)
        #expect(TestIsolation.trashFiles(in: base) == base + "/data/Trash/files")
    }
}
