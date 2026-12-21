import Foundation
import SQLite3
import XCTest
@testable import SwiftMinerService
import SwiftMinerCore

final class DiscordAPIRoutesTests: XCTestCase {
    private let discordUserId = "123456789012345678"

    func testConflictingActivationStopsBeforeSavingOrCallingHost() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        let tokens = TestTokenStore()
        defer {
            session.invalidateAndCancel()
            MockURLProtocol.requestHandler = nil
            MockURLProtocol.lastRequest = nil
        }
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let body: String
            switch request.url?.path {
            case "/oauth2/device":
                body = #"{"device_code":"test-device","user_code":"ABCD-EFGH","verification_uri":"https://www.twitch.tv/activate","expires_in":1800,"interval":0}"#
            case "/oauth2/token":
                body = #"{"access_token":"fixture","refresh_token":"fixture","expires_in":3600,"scope":[],"token_type":"bearer"}"#
            case "/oauth2/validate":
                body = #"{"client_id":"test","login":"first","user_id":"123","scopes":[]}"#
            default:
                throw URLError(.badURL)
            }
            return (response, Data(body.utf8))
        }
        let auth = TwitchAuthService(clientId: "test", tokenStore: tokens, urlSession: session)
        let harness = try await RouteHarness(authService: auth)
        try await harness.registerUser(discordUserId)
        let owner = "223456789012345678"
        let service = SQLiteAdminLinkingService(manager: harness.manager)
        let assignment = AdminAccountAssignment(twitchAccountId: "123", discordId: owner,
                                                operatorIdentity: .localAdmin, activationUsername: "first")
        guard case .linked = await service.assignAccount(assignment, policy: .rejectIfOwned) else {
            return XCTFail("Fixture account could not be created")
        }
        await harness.routes.setOnAccountActivated { _, _ in XCTFail("Rejected account reached the host") }
        let response = await harness.routes.webStartActivation(discordId: discordUserId)
        let id = try XCTUnwrap(decodeJSON(response.body)["sessionId"] as? String)
        var status = "pending"
        for _ in 0..<200 where status == "pending" {
            try await Task.sleep(for: .milliseconds(10))
            let result = await harness.routes.webActivationStatus(discordId: discordUserId, sessionId: id)
            status = try XCTUnwrap(decodeJSON(result.body)["status"] as? String)
        }
        XCTAssertEqual(status, "failed")
        let saved = try await tokens.loadAccount(twitchUserId: "123")
        XCTAssertNil(saved)
        let current = await harness.manager.ownerDiscordId(forTwitchAccount: "123")
        XCTAssertEqual(current, owner)
    }

    func testActivationPreservesExistingOwnerAndHost() async throws {
        let harness = try await RouteHarness()
        let service = SQLiteAdminLinkingService(manager: harness.manager)
        let other = "223456789012345678"
        let first = AdminAccountAssignment(twitchAccountId: "123", discordId: discordUserId,
                                           operatorIdentity: .bot(apiKeyId: "test"), activationUsername: "first")
        let next = AdminAccountAssignment(twitchAccountId: "123", discordId: other,
                                          operatorIdentity: .bot(apiKeyId: "test"), activationUsername: "second")
        let wake = expectation(forNotification: EventOutboxService.eventEnqueued, object: harness.manager)
        let initial = await service.assignAccount(first, policy: .rejectIfOwned)
        await fulfillment(of: [wake], timeout: 1)
        guard case .linked = initial else { return XCTFail("New activation failed") }
        let rejected = await service.assignAccount(next, policy: .rejectIfOwned)
        XCTAssertEqual(rejected, .alreadyLinked(currentDiscordId: discordUserId))
        await service.upsertAccountIdentity(twitchId: "123", username: "host", isOperator: true)
        let host = await service.assignAccount(next, policy: .rejectIfOwned)
        XCTAssertEqual(host, .alreadyLinked(currentDiscordId: discordUserId))
        let preserved = try await harness.manager.query { db -> Bool in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = "SELECT 1 FROM twitch_accounts WHERE twitch_id = '123' AND username = 'host' AND is_operator = 1 AND owner_discord_id = '123456789012345678'"
            return sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW
        }
        XCTAssertTrue(preserved)
    }

    func testProjectionDescribesWildcardTokensForWebClients() throws {
        let token = GameFamily.callOfDuty.priorityToken
        let projection = DiscordUserProjection(
            discordUserId: discordUserId,
            state: .active,
            priorityGames: ["Fortnite", token],
            personalPriorityGames: []
        )

        let family = try XCTUnwrap(projection.priorityFamilies?[token])
        XCTAssertEqual(family.name, "Call of Duty")
        XCTAssertEqual(family.matchPrefix, "call of duty")
        XCTAssertNil(projection.priorityFamilies?["Fortnite"])

        let plain = DiscordUserProjection(discordUserId: discordUserId, state: .active, priorityGames: ["Fortnite"])
        XCTAssertNil(plain.priorityFamilies)
    }

    func testRegisterUserIsIdempotentAndReturnsDMState() async throws {
        let harness = try await RouteHarness()

        let first = await harness.router.handle(HTTPRequest(
            method: "POST",
            path: "/v1/users",
            headers: [:],
            body: #"{"discordUserId":"123456789012345678"}"#.data(using: .utf8)!
        ))
        XCTAssertEqual(first.statusCode, 201)

        let firstPayload = try decodeJSON(first.body)
        XCTAssertEqual(firstPayload["status"] as? String, "registered")
        XCTAssertEqual(firstPayload["discord_user_id"] as? String, discordUserId)

        let second = await harness.router.handle(HTTPRequest(
            method: "POST",
            path: "/v1/users",
            headers: [:],
            body: #"{"discordUserId":"123456789012345678"}"#.data(using: .utf8)!
        ))
        XCTAssertEqual(second.statusCode, 200)

        let secondPayload = try decodeJSON(second.body)
        XCTAssertEqual(secondPayload["status"] as? String, "already_registered")
        let dmState = try XCTUnwrap(secondPayload["dm_state"] as? [String: Any])
        XCTAssertEqual(dmState["has_received_welcome_message"] as? Bool, false)
        XCTAssertEqual(dmState["has_completed_initial_dm_flow"] as? Bool, false)
    }

    func testUpdateDMStatePreservesUnspecifiedFields() async throws {
        let harness = try await RouteHarness()
        try await harness.registerUser(discordUserId)

        let response = await harness.router.handle(HTTPRequest(
            method: "PATCH",
            path: "/v1/users/\(discordUserId)/dm-state",
            headers: [:],
            body: #"{"has_received_welcome_message":true}"#.data(using: .utf8)!
        ))
        XCTAssertEqual(response.statusCode, 200)

        let payload = try decodeJSON(response.body)
        let dmState = try XCTUnwrap(payload["dm_state"] as? [String: Any])
        XCTAssertEqual(dmState["has_received_welcome_message"] as? Bool, true)
        XCTAssertEqual(dmState["has_completed_initial_dm_flow"] as? Bool, false)
    }

    func testMinerControlRequiresRegisteredUserAndDelegatesValidActions() async throws {
        let harness = try await RouteHarness()
        let recorder = MinerControlRecorder()
        await harness.routes.setOnMinerControl { discordUserId, action in
            await recorder.record(discordUserId: discordUserId, action: action)
            return MinerControlResponse(
                ok: true,
                action: action.rawValue,
                state: "WATCHING",
                twitchUsername: "miner",
                message: "Watching THE FINALS"
            )
        }

        let missingUser = await harness.router.handle(HTTPRequest(
            method: "POST",
            path: "/v1/users/\(discordUserId)/miner/status",
            headers: [:],
            body: Data()
        ))
        XCTAssertEqual(missingUser.statusCode, 404)
        let initialCallCount = await recorder.callCount()
        XCTAssertEqual(initialCallCount, 0)

        try await harness.registerUser(discordUserId)

        let response = await harness.router.handle(HTTPRequest(
            method: "POST",
            path: "/v1/users/\(discordUserId)/miner/status",
            headers: [:],
            body: Data()
        ))
        XCTAssertEqual(response.statusCode, 200)
        let recordedActions = await recorder.actions()
        XCTAssertEqual(recordedActions, [.status])

        let payload = try decodeJSON(response.body)
        XCTAssertEqual(payload["ok"] as? Bool, true)
        XCTAssertEqual(payload["state"] as? String, "WATCHING")
        XCTAssertEqual(payload["twitchUsername"] as? String, "miner")
    }

    func testMinerControlReturnsConflictWhenDelegateRejectsAction() async throws {
        let harness = try await RouteHarness()
        try await harness.registerUser(discordUserId)
        await harness.routes.setOnMinerControl { _, action in
            MinerControlResponse(
                ok: false,
                action: action.rawValue,
                state: "not_linked",
                twitchUsername: nil,
                message: "No linked Twitch account was found."
            )
        }

        let response = await harness.router.handle(HTTPRequest(
            method: "POST",
            path: "/v1/users/\(discordUserId)/miner/resume",
            headers: [:],
            body: Data()
        ))
        XCTAssertEqual(response.statusCode, 409)

        let payload = try decodeJSON(response.body)
        XCTAssertEqual(payload["ok"] as? Bool, false)
        XCTAssertEqual(payload["state"] as? String, "not_linked")
    }

    func testPauseLinkWarningRequiresRegisteredUserAndDelegates() async throws {
        let harness = try await RouteHarness()
        let recorder = LinkWarningPauseRecorder()
        await harness.routes.setOnPauseLinkWarning { discordUserId, gameName, expiresAt in
            await recorder.record(discordUserId: discordUserId, gameName: gameName, expiresAt: expiresAt)
            return true
        }

        let missingUser = await harness.router.handle(HTTPRequest(
            method: "POST",
            path: "/v1/users/\(discordUserId)/link-warnings/Black%20Ops%207/pause",
            headers: [:],
            body: #"{"days":7}"#.data(using: .utf8)!
        ))
        XCTAssertEqual(missingUser.statusCode, 404)
        let missingCallCount = await recorder.callCount()
        XCTAssertEqual(missingCallCount, 0)

        try await harness.registerUser(discordUserId)

        let response = await harness.router.handle(HTTPRequest(
            method: "POST",
            path: "/v1/users/\(discordUserId)/link-warnings/Black%20Ops%207/pause",
            headers: [:],
            body: #"{"days":7}"#.data(using: .utf8)!
        ))
        XCTAssertEqual(response.statusCode, 200)
        let callCount = await recorder.callCount()
        let pausedGames = await recorder.games()
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(pausedGames, ["Black Ops 7"])

        let payload = try decodeJSON(response.body)
        XCTAssertEqual(payload["paused"] as? Bool, true)
        XCTAssertEqual(payload["game"] as? String, "Black Ops 7")
        XCTAssertNotNil(payload["expiresAt"] as? String)
    }

    func testPrioritisingAGameIsRetired() async throws {
        let harness = try await RouteHarness()
        let request = HTTPRequest(
            method: "POST",
            path: "/v1/users/\(discordUserId)/miners/account-1/priorities",
            headers: [:],
            body: #"{"game_name":"Black Ops 7","placement":"top"}"#.data(using: .utf8)!
        )

        let unregistered = await harness.router.handle(request)
        XCTAssertEqual(unregistered.statusCode, 404)

        try await harness.registerUser(discordUserId)
        let response = await harness.router.handle(request)
        XCTAssertEqual(response.statusCode, 409)
        let payload = try decodeJSON(response.body)
        XCTAssertEqual(payload["error"] as? String, "personal_priorities_disabled")
    }

    func testGameSearchReturnsTwitchGamesAndRejectsShortQueries() async throws {
        let harness = try await RouteHarness()
        let search = { (query: String) in
            await harness.router.handle(HTTPRequest(
                method: "GET", path: "/v1/games/search", headers: [:], body: Data(), queryParams: ["q": query]
            ))
        }

        let unavailable = await search("the finals")
        XCTAssertEqual(unavailable.statusCode, 503)

        await harness.routes.setOnSearchGames { query in
            XCTAssertEqual(query, "the finals")
            return [Game(id: "1234", name: "THE FINALS", boxArtURL: URL(string: "https://cdn.example.com/finals.jpg"))]
        }
        let found = await search("  the finals ")
        XCTAssertEqual(found.statusCode, 200)
        let games = try XCTUnwrap(try decodeJSON(found.body)["games"] as? [[String: Any]])
        XCTAssertEqual(games.first?["id"] as? String, "1234")
        XCTAssertEqual(games.first?["name"] as? String, "THE FINALS")
        XCTAssertEqual(games.first?["boxArtURL"] as? String, "https://cdn.example.com/finals.jpg")

        let tooShort = await search("t")
        XCTAssertEqual(tooShort.statusCode, 400)
    }

    func testWebCampaignsReturnsConfiguredCampaignSummaries() async throws {
        let harness = try await RouteHarness()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let end = Date(timeIntervalSince1970: 1_800_086_400)
        await harness.routes.setOnCampaignSummaries { accountId in
            XCTAssertEqual(accountId, "account-1")
            return [
                WebCampaignSummary(
                    campaignId: "campaign-1",
                    campaignName: "Launch Drops",
                    game: "Black Ops 7",
                    status: "upcoming",
                    startsAt: start,
                    endsAt: end,
                    dropCount: 4,
                    claimedDrops: 1,
                    subscriptionRequiredDropCount: 3,
                    requiresSubscription: true,
                    boxArtURL: "https://example.com/box.jpg",
                    rewards: [WebCampaignReward(id: "reward-1", name: "Launch Reward",
                                                imageURL: "https://example.com/reward.png",
                                                isClaimed: true, isClaimable: false)]
                )
            ]
        }

        let response = await harness.routes.webCampaigns(accountId: "account-1")
        XCTAssertEqual(response.statusCode, 200)

        let payload = try decodeJSON(response.body)
        let campaigns = try XCTUnwrap(payload["campaigns"] as? [[String: Any]])
        XCTAssertEqual(campaigns.count, 1)
        XCTAssertEqual(campaigns.first?["campaignId"] as? String, "campaign-1")
        XCTAssertEqual(campaigns.first?["game"] as? String, "Black Ops 7")
        XCTAssertEqual(campaigns.first?["status"] as? String, "upcoming")
        XCTAssertEqual(campaigns.first?["dropCount"] as? Int, 4)
        XCTAssertEqual(campaigns.first?["claimedDrops"] as? Int, 1)
        XCTAssertEqual(campaigns.first?["subscriptionRequiredDropCount"] as? Int, 3)
        XCTAssertEqual(campaigns.first?["requiresSubscription"] as? Bool, true)
        XCTAssertEqual(campaigns.first?["boxArtURL"] as? String, "https://example.com/box.jpg")
        let rewards = try XCTUnwrap(campaigns.first?["rewards"] as? [[String: Any]])
        XCTAssertEqual(rewards.first?["id"] as? String, "reward-1")
        XCTAssertEqual(rewards.first?["name"] as? String, "Launch Reward")
        XCTAssertEqual(rewards.first?["imageURL"] as? String, "https://example.com/reward.png")
        XCTAssertEqual(rewards.first?["isClaimed"] as? Bool, true)
        XCTAssertEqual(rewards.first?["isClaimable"] as? Bool, false)

    }

    func testWebOverviewKeepsCampaignsWithTheSelectedAccount() async throws {
        let harness = try await RouteHarness()
        try await harness.manager.execute("""
            INSERT INTO twitch_accounts (twitch_id, username, access_token, token_expiry, link_state)
            VALUES ('first', 'First', 'token', '2099-01-01', 'unowned'),
                   ('second', 'Second', 'token', '2099-01-01', 'unowned');
            """)
        await harness.routes.setOnCampaignSummaries { accountId in
            [WebCampaignSummary(
                campaignId: "arc", campaignName: "Rewards", game: "ARC Raiders", status: "available",
                startsAt: Date(), endsAt: Date().addingTimeInterval(3600), dropCount: 2,
                claimedDrops: accountId == "first" ? 1 : 0, subscriptionRequiredDropCount: 1,
                requiresSubscription: accountId == "first",
                earnableDropIDs: accountId == "first" ? [] : ["watch"], boxArtURL: nil
            )]
        }
        let overview = await harness.routes.webOverview()
        let miners = try XCTUnwrap(decodeJSON(overview.body)["miners"] as? [[String: Any]])
        XCTAssertEqual(miners.count, 2)
        for miner in miners {
            let account = try XCTUnwrap(miner["account"] as? [String: Any])
            let id = try XCTUnwrap(account["twitchAccountId"] as? String)
            let campaigns = try XCTUnwrap(miner["campaigns"] as? [[String: Any]])
            XCTAssertEqual(campaigns.first?["earnableDropIDs"] as? [String], id == "first" ? [] : ["watch"])
        }
        let member = await harness.routes.webProjectionTwitch(twitchId: "second")
        let campaigns = try XCTUnwrap(decodeJSON(member.body)["campaigns"] as? [[String: Any]])
        XCTAssertEqual(campaigns.first?["earnableDropIDs"] as? [String], ["watch"])
    }

    func testDiscordProjectionUsesLinkedTwitchRuntimeState() async throws {
        let harness = try await RouteHarness()
        let twitchAccountId = "twitch-1"
        try await harness.manager.execute { db in
            let sql = """
            INSERT INTO miner_users (discord_id, status) VALUES ('123456789012345678', 'registered');
            INSERT INTO twitch_accounts (
                twitch_id, owner_discord_id, username, access_token, refresh_token, token_expiry, scopes, link_state
            ) VALUES (
                'twitch-1', '123456789012345678', 'linkedminer', 'access', 'refresh', '2099-01-01T00:00:00Z', '', 'linked'
            );
            """
            var error: UnsafeMutablePointer<CChar>?
            guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
                let message = error.map { String(cString: $0) } ?? "unknown SQLite error"
                sqlite3_free(error)
                throw NSError(domain: "DiscordAPIRoutesTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
            }
        }

        let expectedDiscordId = discordUserId
        let builder = DiscordProjectionBuilder(
            manager: harness.manager,
            stateProvider: LinkedTwitchProjectionStateProvider(),
            twitchProfileImageURL: { accountId in
                accountId == twitchAccountId ? URL(string: "https://example.com/twitch-avatar.png") : nil
            },
            discordProfileImageURL: { discordId in
                discordId == expectedDiscordId ? URL(string: "https://cdn.discordapp.com/avatars/123/avatar.png") : nil
            }
        )

        let maybeDiscordProjection = await builder.buildProjection(discordUserId: discordUserId)
        let maybeTwitchProjection = await builder.buildProjection(twitchId: twitchAccountId)
        let discordProjection = try XCTUnwrap(maybeDiscordProjection)
        let twitchProjection = try XCTUnwrap(maybeTwitchProjection)

        XCTAssertEqual(discordProjection.account?.twitchAccountId, twitchAccountId)
        XCTAssertEqual(discordProjection.account?.profileImageURL, URL(string: "https://example.com/twitch-avatar.png"))
        XCTAssertEqual(twitchProjection.account?.profileImageURL, URL(string: "https://example.com/twitch-avatar.png"))
        XCTAssertEqual(discordProjection.account?.discordProfileImageURL, URL(string: "https://cdn.discordapp.com/avatars/123/avatar.png"))
        XCTAssertEqual(twitchProjection.account?.discordProfileImageURL, URL(string: "https://cdn.discordapp.com/avatars/123/avatar.png"))
        XCTAssertEqual(discordProjection.state, twitchProjection.state)
        XCTAssertEqual(discordProjection.activeCampaign?.campaignId, twitchProjection.activeCampaign?.campaignId)
        XCTAssertEqual(discordProjection.activeCampaign?.game, "Linked Twitch Game")
        XCTAssertEqual(discordProjection.recentCompletedCampaigns.map(\.campaignId), twitchProjection.recentCompletedCampaigns.map(\.campaignId))
        XCTAssertEqual(discordProjection.priorityGames, twitchProjection.priorityGames)
        XCTAssertEqual(discordProjection.personalPriorityGames, twitchProjection.personalPriorityGames)
        XCTAssertEqual(discordProjection.configuredMinerCount, 1)
        XCTAssertEqual(twitchProjection.configuredMinerCount, 1)

        // Without the app supplying a choice — a standalone service — clients
        // keep the Twitch-first order.
        XCTAssertEqual(discordProjection.account?.prefersDiscordProfileImage, false)
        XCTAssertEqual(twitchProjection.account?.prefersDiscordProfileImage, false)

        // With it, both projection paths carry the account's choice so the
        // dashboard resolves the same picture the app does.
        let discordPreferringBuilder = DiscordProjectionBuilder(
            manager: harness.manager,
            stateProvider: LinkedTwitchProjectionStateProvider(),
            twitchProfileImageURL: { _ in URL(string: "https://example.com/twitch-avatar.png") },
            discordProfileImageURL: { _ in URL(string: "https://cdn.discordapp.com/avatars/123/avatar.png") },
            prefersDiscordProfileImage: { $0 == twitchAccountId }
        )
        let preferredByDiscordId = await discordPreferringBuilder.buildProjection(discordUserId: discordUserId)
        let preferredByTwitchId = await discordPreferringBuilder.buildProjection(twitchId: twitchAccountId)
        XCTAssertEqual(preferredByDiscordId?.account?.prefersDiscordProfileImage, true)
        XCTAssertEqual(preferredByTwitchId?.account?.prefersDiscordProfileImage, true)

        // Nicknames live with the account in the app, so a standalone service
        // has none to offer and the dashboard shows Twitch usernames.
        XCTAssertNil(discordProjection.account?.nickname)
        XCTAssertNil(twitchProjection.account?.nickname)

        // With the app supplying them, both projection paths carry the nickname
        // so the dashboard can lead with the same name the app's miner list does.
        let nicknamingBuilder = DiscordProjectionBuilder(
            manager: harness.manager,
            stateProvider: LinkedTwitchProjectionStateProvider(),
            accountNickname: { $0 == twitchAccountId ? "Living Room Mac" : nil }
        )
        let nicknamedByDiscordId = await nicknamingBuilder.buildProjection(discordUserId: discordUserId)
        let nicknamedByTwitchId = await nicknamingBuilder.buildProjection(twitchId: twitchAccountId)
        XCTAssertEqual(nicknamedByDiscordId?.account?.nickname, "Living Room Mac")
        XCTAssertEqual(nicknamedByTwitchId?.account?.nickname, "Living Room Mac")
        // The Twitch identity stays alongside it — the dashboard shows both.
        XCTAssertEqual(nicknamedByTwitchId?.account?.username, "linkedminer")

        // A standalone service has no issuing-client record, so it never warns.
        XCTAssertEqual(twitchProjection.account?.usesLegacyAndroidSignIn, false)

        // With the app supplying it, both projection paths flag an Android-app session
        // so the dashboard can warn before removing an account that cannot be re-added as-is.
        let legacyBuilder = DiscordProjectionBuilder(
            manager: harness.manager,
            stateProvider: LinkedTwitchProjectionStateProvider(),
            usesLegacyAndroidSignIn: { $0 == twitchAccountId }
        )
        let legacyByDiscordId = await legacyBuilder.buildProjection(discordUserId: discordUserId)
        let legacyByTwitchId = await legacyBuilder.buildProjection(twitchId: twitchAccountId)
        XCTAssertEqual(legacyByDiscordId?.account?.usesLegacyAndroidSignIn, true)
        XCTAssertEqual(legacyByTwitchId?.account?.usesLegacyAndroidSignIn, true)
    }

    func testCampaignAndWarningActionsRequireRegisteredDiscordIdentity() async throws {
        let harness = try await RouteHarness()
        try await harness.registerUser(discordUserId)
        await harness.routes.setOnIgnoreLinkWarning { _, _ in true }
        for suffix in ["campaigns/campaign/ignore", "link-warnings/game/ignore"] {
            for (id, status) in [("invalid", 400), ("987654321098765432", 404), (discordUserId, 200)] {
                let response = await harness.router.handle(HTTPRequest(
                    method: "POST", path: "/v1/users/\(id)/\(suffix)", headers: [:], body: Data()
                ))
                XCTAssertEqual(response.statusCode, status, "\(id)/\(suffix)")
            }
        }
    }

    /// The activation row is what lets an in-flight link survive a service restart. Writing it
    /// used to be wrapped in an empty `catch`, so a database that refused the insert produced a
    /// perfectly successful 201 and a link that quietly evaporated on the next restart.
    func testStartingActivationPersistsTheSessionRow() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            // A long poll interval keeps the background poll task asleep for the whole test.
            let body = """
            {"device_code":"device-abc","user_code":"WXYZ-1234","verification_uri":"https://www.twitch.tv/activate","expires_in":1800,"interval":900}
            """
            return (response, Data(body.utf8))
        }
        defer {
            MockURLProtocol.requestHandler = nil
            MockURLProtocol.stubResponseData = nil
            MockURLProtocol.stubError = nil
            MockURLProtocol.lastRequest = nil
        }

        let harness = try await RouteHarness(authService: TwitchAuthService(
            clientId: "test_client_id",
            tokenStore: TestTokenStore(),
            urlSession: session
        ))
        try await harness.registerUser(discordUserId)

        let response = await harness.router.handle(HTTPRequest(
            method: "POST",
            path: "/v1/users/\(discordUserId)/activation",
            headers: [:],
            body: Data()
        ))
        XCTAssertEqual(response.statusCode, 201)

        let payload = try decodeJSON(response.body)
        let sessionId = try XCTUnwrap(payload["sessionId"] as? String)

        let storedDiscordId: String? = try await harness.manager.query { db in
            var stmt: OpaquePointer?
            let sql = "SELECT discord_id FROM oauth_link_sessions WHERE id = ?;"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, sessionId, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return String(cString: sqlite3_column_text(stmt, 0))
        }
        XCTAssertEqual(
            storedDiscordId, discordUserId,
            "A 201 has to mean the activation session actually reached the database."
        )

        let otherUser = "987654321098765432"
        try await harness.registerUser(otherUser)
        for method in ["GET", "DELETE"] {
            let response = await harness.router.handle(HTTPRequest(
                method: method, path: "/v1/users/\(otherUser)/activation/\(sessionId)", headers: [:], body: Data()
            ))
            XCTAssertEqual(response.statusCode, 404)
        }
        let owned = await harness.routes.webActivationStatus(discordId: discordUserId, sessionId: sessionId)
        XCTAssertEqual(owned.statusCode, 200)

        // Stop the background poll task before the harness goes away.
        let cancelled = await harness.router.handle(HTTPRequest(
            method: "DELETE",
            path: "/v1/users/\(discordUserId)/activation/\(sessionId)",
            headers: [:],
            body: Data()
        ))
        XCTAssertEqual(cancelled.statusCode, 204)
    }
}

private final class RouteHarness {
    let manager: SQLiteManager
    let router: HTTPRouter
    let routes: DiscordAPIRoutes
    private let databaseURL: URL

    init(authService: TwitchAuthService? = nil) async throws {
        databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftMiner-DiscordAPIRoutesTests-\(UUID().uuidString).sqlite")
        manager = SQLiteManager(databaseURL: databaseURL)
        try await manager.open()
        router = HTTPRouter()
        routes = DiscordAPIRoutes(
            manager: manager,
            projectionBuilder: DiscordProjectionBuilder(manager: manager),
            apiKey: "test-api-key",
            authService: authService
        )
        await routes.configure(router)
    }

    deinit {
        Task { [manager, databaseURL] in
            await manager.close()
            try? FileManager.default.removeItem(at: databaseURL)
        }
    }

    func registerUser(_ discordUserId: String) async throws {
        let response = await router.handle(HTTPRequest(
            method: "POST",
            path: "/v1/users",
            headers: [:],
            body: #"{"discordUserId":"\#(discordUserId)"}"#.data(using: .utf8)!
        ))
        XCTAssertTrue([200, 201].contains(response.statusCode))
    }
}

private actor MinerControlRecorder {
    private var calls: [(discordUserId: String, action: MinerControlAction)] = []

    func record(discordUserId: String, action: MinerControlAction) {
        calls.append((discordUserId, action))
    }

    func callCount() -> Int {
        calls.count
    }

    func actions() -> [MinerControlAction] {
        calls.map(\.action)
    }
}

private actor LinkWarningPauseRecorder {
    private var calls: [(discordUserId: String, gameName: String, expiresAt: Date)] = []

    func record(discordUserId: String, gameName: String, expiresAt: Date) {
        calls.append((discordUserId, gameName, expiresAt))
    }

    func callCount() -> Int {
        calls.count
    }

    func games() -> [String] {
        calls.map(\.gameName)
    }
}

private struct LinkedTwitchProjectionStateProvider: ProjectionStateProvider {
    func activeCampaign(for discordUserId: String) async -> DiscordUserProjection.ActiveCampaign? {
        DiscordUserProjection.ActiveCampaign(
            campaignId: "discord-stale",
            game: "Discord Stale Game",
            progress: DiscordUserProjection.Progress(current: 1, required: 10, unit: "minutes", pct: 10),
            endsAt: Date(timeIntervalSince1970: 1_800_086_400)
        )
    }

    func recentCompletedCampaigns(for discordUserId: String, limit: Int) async -> [DiscordUserProjection.RecentCampaign] {
        [
            DiscordUserProjection.RecentCampaign(
                campaignId: "discord-history",
                campaignName: "Discord History",
                game: "Discord Stale Game",
                claimedDrops: 1,
                totalDrops: 1
            )
        ]
    }

    func projectionState(for discordUserId: String) async -> DiscordUserProjection.ProjectionState? {
        .blocked
    }

    func priorityGames(for discordUserId: String) async -> [String] {
        ["Discord Stale Game"]
    }

    func activeCampaign(forTwitchAccount accountId: String) async -> DiscordUserProjection.ActiveCampaign? {
        DiscordUserProjection.ActiveCampaign(
            campaignId: "twitch-current",
            game: "Linked Twitch Game",
            progress: DiscordUserProjection.Progress(current: 7, required: 10, unit: "minutes", pct: 70),
            endsAt: Date(timeIntervalSince1970: 1_800_086_400)
        )
    }

    func recentCompletedCampaigns(forTwitchAccount accountId: String, limit: Int) async -> [DiscordUserProjection.RecentCampaign] {
        [
            DiscordUserProjection.RecentCampaign(
                campaignId: "twitch-history",
                campaignName: "Twitch History",
                game: "Linked Twitch Game",
                claimedDrops: 2,
                totalDrops: 2
            )
        ]
    }

    func projectionState(forTwitchAccount accountId: String) async -> DiscordUserProjection.ProjectionState? {
        .active
    }

    func priorityGames(forTwitchAccount accountId: String) async -> [String] {
        ["Linked Twitch Game"]
    }

    func personalPriorityGames(forTwitchAccount accountId: String) async -> [String] {
        ["Linked Twitch Game"]
    }
}

private func decodeJSON(_ data: Data) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
}
