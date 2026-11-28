//
//  TestHelpersTests.swift
//  TerminalLinux
//

import Foundation
import TestScratch
import Testing
import WorkspaceFakes

@testable import WorkspaceModel

/// The helpers every test target shares — `poll`, `TestGit` and
/// `ScratchRepository` in `TestScratch`, the fakes in `WorkspaceFakes` —
/// do what the suites built on them take for granted.
struct TestHelpersTests {
    @Test func pollReturnsOnceTheConditionHoldsAndFalseWhenTimeRunsOut() async {
        var looks = 0
        var steps = 0
        #expect(await poll(timeout: 5, every: .milliseconds(1), step: { steps += 1 }) {
            looks += 1
            return looks == 3
        })
        #expect(looks == 3 && steps == 2, "a step before each look but the first")
        // Not timed: the main actor is shared with every other suite here,
        // so a sleep may come back late.
        #expect(await poll(timeout: 0.05) { false } == false)
    }

    /// A repository on `main` with its own identity, and the scratch
    /// directory's marker outside it: nothing for Git to see but what the
    /// test wrote.
    @Test func aScratchRepositoryIsCleanAndItsOwn() throws {
        let repository = try ScratchRepository.make(prefix: "test-helpers", initialCommit: true)
        #expect(try repository.git("status", "--porcelain").isEmpty)
        #expect(try repository.git("rev-parse", "--abbrev-ref", "HEAD") == "main")
        #expect(try repository.git("log", "-1", "--format=%an <%ae>") == "Test Author <author@example.invalid>")
        #expect(!repository.exists(ScratchDirectory.markerName))
        #expect(ProcessInfo.processInfo.environment["GIT_CONFIG_GLOBAL"] == "/dev/null", "and the models' Git isolated too")
    }

    @Test func aFailingGitThrowsWhatItSaid() throws {
        let repository = try ScratchRepository.make(prefix: "test-helpers")
        do {
            try repository.git("rev-parse", "no-such-revision")
            Issue.record("git did not fail")
        } catch let failure as TestGitFailure {
            #expect(failure.status != 0 && failure.arguments == ["rev-parse", "no-such-revision"])
            #expect(!failure.errorOutput.isEmpty)
        }
        #expect(try repository.git(["rev-parse", "no-such-revision"], allowFailure: true).contains("no-such-revision"))
    }

    @Test func theFakesRecordWhatTheModelAsks() throws {
        let (workspace, factory) = makeWorkspace(projects: 2)
        #expect(workspace.projects.count == 2 && factory.surfaces.count == 2)
        let session = try #require(workspace.selectedSession)
        let surface = try #require(factory.surface(for: session))
        surface.sendText("typed")
        surface.sendPaste("pasted")
        #expect(surface.sentText == ["typed"] && surface.pastes == ["pasted"])
        factory.cd(session, to: "/usr")
        #expect(session.workingDirectory == "/usr")
        factory.setTitle("vim", of: session)
        #expect(session.title == "vim")

        let numbered = FakeSurfaceFactory(firstShellPID: 10_000)
        let shells = Workspace()
        shells.surfaceFactory = numbered
        shells.newProject()
        shells.newProject()
        #expect(numbered.surfaces.values.compactMap(\.childPID).sorted() == [10_000, 10_100])
    }
}
