import BenchCore
import Foundation
import Testing
@testable import BenchServer

/// Pickers Claude Code shows before its hooks run, read off the screen.
struct StartupPickerTests {
    /// Claude Code 2.1.332's trust question as tmux captures it in a 200-column
    /// tab (the path is an example), with the shell's greeting above it.
    static let trustScreen = """
        Welcome to buildbox

        ────────────────────────────────────────────────────────────────────────────────
         Accessing workspace:

         /home/me/projects/recipes

         Quick safety check: Is this a project you created or one you trust? (Like your own code, a well-known open source project, or work from your team). If not, take a moment to review what's in this
         folder first.

         Claude Code'll be able to read, edit, and execute files here.

         Security guide

         ❯ No, exit
           Yes, I trust this folder

         Enter to confirm · Esc to cancel

        """

    /// The same in Claude Code 2.1.341, which writes its hint in lowercase.
    static let lowercaseTrustScreen = trustScreen.replacingOccurrences(
        of: "Enter to confirm · Esc to cancel", with: "enter to confirm · esc to cancel")

    @Test func readsALowercaseHint() throws {
        let prompt = try #require(StartupPicker.prompt(in: Self.lowercaseTrustScreen))
        #expect(prompt.question.options.map(\.label) == ["No, exit", "Yes, I trust this folder"])
        let driver = ClaudeTerminalDriver()
        #expect(driver.trustFolder(in: Self.lowercaseTrustScreen) == "/home/me/projects/recipes")
    }

    @Test func readsTheTrustQuestionAsAPlainPicker() throws {
        let prompt = try #require(StartupPicker.prompt(in: Self.trustScreen))
        #expect(prompt.question.options.map(\.label) == ["No, exit", "Yes, I trust this folder"])
        #expect(prompt.question.question.hasPrefix("Accessing workspace:\n\n/home/me/projects/recipes\n\nQuick safety check:"))
        #expect(prompt.question.question.contains("review what's in this folder first."))
        #expect(prompt.answers[0].moves.isEmpty)
        #expect(prompt.answers[1].moves == [.downArrow])
        #expect(prompt.answers[1].picked == "Yes, I trust this folder")
    }

    @Test func theDriverStillKnowsTheTrustQuestion() {
        let driver = ClaudeTerminalDriver()
        #expect(driver.trustFolder(in: Self.trustScreen) == "/home/me/projects/recipes")
        #expect(driver.startupPrompt(in: Self.trustScreen)?.question.question == "Do you trust the files in /home/me/projects/recipes?")
    }

    @Test func numberedOptionsWithDescriptionsAndTheCursorPartWay() throws {
        let screen = """
            ──────────
             Something new

             Pick one.

               1. Keep it
                  As it is
             ❯ 2. Change it
               3. Ask later

             Enter to confirm · Esc to cancel
            """
        let prompt = try #require(StartupPicker.prompt(in: screen))
        #expect(prompt.question.question == "Something new\n\nPick one.")
        #expect(prompt.question.options.map(\.label) == ["Keep it", "Change it", "Ask later"])
        #expect(prompt.question.options.map(\.description) == ["As it is", nil, nil])
        #expect(prompt.answers.map(\.moves) == [[.upArrow], [], [.downArrow]])
        #expect(prompt.answers.map(\.picked) == ["1. Keep it", "2. Change it", "3. Ask later"])
    }

    @Test func notAPicker() {
        // Claude Code running: its message box and mode line.
        #expect(StartupPicker.prompt(in: "───\n❯ \n───\n  ⏵⏵ auto mode on (shift+tab to cycle)") == nil)
        // Left on screen after Claude Code quit.
        #expect(StartupPicker.prompt(in: " ❯ No, exit\n   Yes\n\n Enter to confirm\nme@buildbox:~$") == nil)
        // One option is no choice.
        #expect(StartupPicker.prompt(in: " ❯ Continue\n\n Enter to confirm") == nil)
        #expect(StartupPicker.prompt(in: "") == nil)
    }

    @Test func sameFolderHoweverWritten() {
        #expect(Sessions.isSameFolder("/tmp/a/b/", "/tmp/a/b"))
        #expect(Sessions.isSameFolder("~/x", Paths.home + "/x"))
        #expect(!Sessions.isSameFolder("/tmp/a", "/tmp/a/b"))
        #expect(!Sessions.isSameFolder("", "/tmp/a"))
    }
}
