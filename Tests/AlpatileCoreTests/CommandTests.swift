import Testing
@testable import AlpatileCore

struct CommandTests {
    @Test func parseWindowWarp() {
        #expect(Command.parse(["window", "--warp", "west"]) == .success(.windowWarp(.west)))
        #expect(Command.parse(["window", "--warp", "south"]) == .success(.windowWarp(.south)))
        #expect(Command.parse(["window", "--warp", "north"]) == .success(.windowWarp(.north)))
        #expect(Command.parse(["window", "--warp", "east"]) == .success(.windowWarp(.east)))
    }

    @Test func parseWindowDisplay() {
        #expect(Command.parse(["window", "--display", "next"]) == .success(.windowDisplay(.next)))
        #expect(Command.parse(["window", "--display", "prev"]) == .success(.windowDisplay(.prev)))
        #expect(Command.parse(["window", "--display", "NEXT"]) == .success(.windowDisplay(.next)))
        #expect(Command.parse(["window", "--display", "PREV"]) == .success(.windowDisplay(.prev)))
    }

    @Test func parseWindowToggle() {
        #expect(Command.parse(["window", "--toggle", "split"]) == .success(.windowToggleSplit))
    }

    @Test func parseWindowMaximize() {
        #expect(Command.parse(["window", "--maximize"]) == .success(.windowMaximize))
    }

    @Test func parseSpaceRotate() {
        #expect(Command.parse(["space", "--rotate", "90"]) == .success(.spaceRotate(90)))
        #expect(Command.parse(["space", "--rotate", "270"]) == .success(.spaceRotate(270)))
    }

    @Test func parseSpaceBalance() {
        #expect(Command.parse(["space", "--balance"]) == .success(.spaceBalance))
    }

    @Test func parseSpaceLayout() {
        #expect(Command.parse(["space", "--layout", "bsp"]) == .success(.spaceLayout(.bsp)))
        #expect(Command.parse(["space", "--layout", "float"]) == .success(.spaceLayout(.float)))
    }

    @Test func parseQueryAndSystemCommands() {
        #expect(Command.parse(["query", "windows"]) == .success(.queryWindows))
        #expect(Command.parse(["query", "status"]) == .success(.queryStatus))
        #expect(Command.parse(["reload"]) == .success(.reloadConfig))
        #expect(Command.parse(["ping"]) == .success(.ping))
    }

    @Test func parseInvalid() {
        if case .failure = Command.parse(["window", "--unknown"]) {
            #expect(Bool(true))
        } else {
            #expect(Bool(false))
        }

        if case .failure = Command.parse(["window", "--display"]) {
            #expect(Bool(true))
        } else {
            #expect(Bool(false))
        }

        if case .failure = Command.parse(["window", "--display", "invalid"]) {
            #expect(Bool(true))
        } else {
            #expect(Bool(false))
        }

        if case .failure = Command.parse(["space", "--rotate", "45"]) {
            #expect(Bool(true))
        } else {
            #expect(Bool(false))
        }

        if case .success(.help) = Command.parse([]) {
            #expect(Bool(true))
        } else {
            #expect(Bool(false))
        }

        if case .success(.help) = Command.parse(["--help"]) {
            #expect(Bool(true))
        } else {
            #expect(Bool(false))
        }
    }

    @Test func serialization() {
        #expect(Command.windowWarp(.west).serialize() == "window --warp west")
        #expect(Command.windowDisplay(.next).serialize() == "window --display next")
        #expect(Command.windowDisplay(.prev).serialize() == "window --display prev")
        #expect(Command.windowToggleSplit.serialize() == "window --toggle split")
        #expect(Command.windowMaximize.serialize() == "window --maximize")
        #expect(Command.spaceRotate(90).serialize() == "space --rotate 90")
        #expect(Command.spaceBalance.serialize() == "space --balance")
        #expect(Command.spaceLayout(.bsp).serialize() == "space --layout bsp")
        #expect(Command.queryWindows.serialize() == "query windows")
        #expect(Command.queryStatus.serialize() == "query status")
        #expect(Command.reloadConfig.serialize() == "reload")
        #expect(Command.ping.serialize() == "ping")
    }

    /// `serialize()` (client) and `parse()` (daemon) are the contract between the two binaries.
    @Test func serializeParseRoundTrip() {
        var commands: [Command] = []
        commands += Direction.allCases.map { Command.windowWarp($0) }
        commands += DisplayTarget.allCases.map { Command.windowDisplay($0) }
        commands += [.windowToggleSplit, .windowMaximize]
        commands += [.spaceRotate(90), .spaceRotate(270), .spaceBalance]
        commands += LayoutMode.allCases.map { Command.spaceLayout($0) }
        commands += [.queryWindows, .queryStatus, .reloadConfig, .ping]
        commands += [.help(Command.helpText)]

        for command in commands {
            let args = command.serialize().split(separator: " ").map(String.init)
            #expect(Command.parse(args) == .success(command), "round trip failed for \(command)")
        }
    }
}
