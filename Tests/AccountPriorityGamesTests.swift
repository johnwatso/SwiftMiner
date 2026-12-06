import XCTest
@testable import SwiftMiner
@testable import SwiftMinerCore

@MainActor
final class AccountPriorityGamesTests: XCTestCase {
    private var settings: Settings!
    private let account = "account-1"

    override func setUp() async throws {
        try await super.setUp()
        settings = Settings.shared
        settings.resetToDefaults()
    }

    override func tearDown() async throws {
        settings.resetToDefaults()
        settings = nil
        try await super.tearDown()
    }

    func testFollowingSharedPrioritiesUsesTheSharedList() {
        settings.addGamePreference(Game(id: "g-global", name: "Global Game"), state: .preferred)

        XCTAssertEqual(settings.prioritySource(forAccountId: account), .global)
        XCTAssertTrue(settings.includesGlobalPriorityGames(forAccountId: account))
        XCTAssertEqual(settings.priorityGames(forAccountId: account), ["Global Game"])
    }

    func testSwitchingOffMinesWithoutPriorities() {
        settings.addGamePreference(Game(id: "g-global", name: "Global Game"), state: .preferred)

        settings.setPrioritySource(.personal, forAccountId: account)

        XCTAssertFalse(settings.includesGlobalPriorityGames(forAccountId: account))
        XCTAssertEqual(settings.priorityGames(forAccountId: account), [])

        settings.setIncludesGlobalPriorityGames(true, forAccountId: account)
        XCTAssertEqual(settings.priorityGames(forAccountId: account), ["Global Game"])
    }

    func testRetiredHybridModeReadsAsFollowingSharedPriorities() {
        settings.addGamePreference(Game(id: "g-global", name: "Global Game"), state: .preferred)
        // As saved by an older version, alongside a personal list.
        settings.accountPrioritySources = [account: .globalAndPersonal]
        settings.accountPriorityGames = [account: ["Personal Game"]]

        XCTAssertEqual(settings.prioritySource(forAccountId: account), .global)
        XCTAssertEqual(settings.priorityGames(forAccountId: account), ["Global Game"])

        settings.setPrioritySource(.globalAndPersonal, forAccountId: account)
        XCTAssertEqual(settings.accountPrioritySources[account], .global, "Hybrid is never written again")
    }

    func testOldPersonalListsAreInert() {
        settings.addGamePreference(Game(id: "g-global", name: "Global Game"), state: .preferred)
        settings.accountPriorityGames = [account: ["Personal Game"]]

        // A list saved without an explicit source used to imply Hybrid.
        XCTAssertEqual(settings.prioritySource(forAccountId: account), .global)
        XCTAssertEqual(settings.priorityGames(forAccountId: account), ["Global Game"])
        XCTAssertEqual(settings.personalPriorityGames(forAccountId: account), [])

        // Turning priorities off must not fall back to the old list either.
        settings.setPrioritySource(.personal, forAccountId: account)
        XCTAssertEqual(settings.priorityGames(forAccountId: account), [])
        XCTAssertEqual(settings.accountPriorityGames[account], ["Personal Game"], "Stored lists are kept, just unused")
    }

    func testPrioritySourcePresentationIsASwitch() {
        XCTAssertEqual(Settings.AccountPrioritySource.global.displayName, "Shared")
        XCTAssertEqual(Settings.AccountPrioritySource.personal.displayName, "Off")
        XCTAssertEqual(Settings.AccountPrioritySource.globalAndPersonal.displayName, "Shared")
        XCTAssertEqual(Settings.AccountPrioritySource(rawValue: "globalAndPersonal")?.normalized, .global)
    }

    func testPriorityAuditIncludesModeChanges() {
        let messages = NavigationModel.priorityAuditMessages(
            actor: "sorbertman",
            old: ["Old Game"],
            new: ["New Game"],
            oldSource: .global,
            newSource: .personal
        )

        XCTAssertEqual(messages, [
            "sorbertman changed priority mode from Shared to Off",
            "sorbertman added New Game to their priority list",
            "sorbertman removed Old Game from their priority list"
        ])
    }

    func testGameFailoverStreamerPersistsByGame() {
        let game = Game(id: "g-finals", name: "THE FINALS")
        settings.addGamePreference(game, state: .preferred)

        let preference = try! XCTUnwrap(settings.gamePreferences.first)
        settings.setFailoverStreamer("https://www.twitch.tv/Ronin", for: preference)

        let failover = settings.failoverStreamer(for: preference)
        XCTAssertEqual(failover?.gameId, "g-finals")
        XCTAssertEqual(failover?.gameName, "THE FINALS")
        XCTAssertEqual(failover?.streamerLogin, "ronin")

        settings.clearFailoverStreamer(for: preference)
        XCTAssertNil(settings.failoverStreamer(for: preference))
    }
}


@MainActor
final class GameSearchErrorPresentationTests: XCTestCase {
    func testExpiredAndRejectedSignInsExplainReconnectionInsteadOfDropAvailability() {
        for error in [TwitchMinerError.tokenExpired, .authenticationFailed("Forbidden")] {
            let presentation = GameSearchField.mapSearchError(error)
            XCTAssertTrue(presentation.requiresReauth)
            XCTAssertTrue(presentation.message.contains("Reconnect Twitch"))
            XCTAssertFalse(presentation.message.contains("No drops"))
        }
    }

    func testMissingSearchEndpointDoesNotImplyMissingDropsOrRejectedSignIn() {
        let presentation = GameSearchField.mapSearchError(TwitchMinerError.apiError(statusCode: 404, message: "Not Found"))
        XCTAssertFalse(presentation.requiresReauth)
        XCTAssertTrue(presentation.message.contains("HTTP 404"))
        XCTAssertTrue(presentation.message.contains("endpoint is unavailable"))
        XCTAssertTrue(presentation.message.contains("does not mean the game has no Drops"))
        XCTAssertTrue(presentation.message.contains("wildcard rule"))
    }

    func testServerFailureReportsStatusWithoutBlamingTheConnection() {
        let presentation = GameSearchField.mapSearchError(TwitchMinerError.apiError(statusCode: 503, message: "Unavailable"))
        XCTAssertFalse(presentation.requiresReauth)
        XCTAssertTrue(presentation.message.contains("HTTP 503"))
        XCTAssertFalse(presentation.message.contains("Check your connection"))
    }

    func testNetworkFailureOffersRetryWithoutImplyingWildcardIsATwitchResult() {
        let presentation = GameSearchField.mapSearchError(URLError(.notConnectedToInternet))
        XCTAssertFalse(presentation.requiresReauth)
        XCTAssertTrue(presentation.message.contains("retry"))
        XCTAssertTrue(presentation.message.contains("created locally"))
    }
}
