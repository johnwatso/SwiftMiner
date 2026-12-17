import CryptoKit
import Foundation
import OSLog
import SwiftMinerCore

private let webLogger = Logger(subsystem: "com.swiftminer", category: "web")

/// Routes for the optional self-service web dashboard.
///
/// Identity is established once, server-side, via Discord **or** Twitch OAuth and
/// stored as an opaque session carrying a principal (`discord:<id>` or
/// `twitch:<id>`). Every `/me/*` route derives the acting principal **only** from
/// that session — there is no user identifier in any path a browser can reach —
/// so a signed-in user can only ever see and control their own miner.
///
/// Discord and Twitch are independent front doors. Discord DMs/linking are
/// untouched; a Twitch-only user simply gets the dashboard without DMs.
public actor WebDashboardRoutes {
    private let config: WebDashboardConfig
    private let localCredentialsProvider: (@Sendable () async -> WebLocalCredentials?)?
    private var loginLimiter = WebLoginRateLimiter()
    private var passwordVerifications = 0
    private let manager: SQLiteManager
    private let apiRoutes: DiscordAPIRoutes
    private let urlSession: URLSession
    /// Resolves SwiftBot SSO availability live, so pairing/tunnel info gathered
    /// after server start (e.g. SwiftBot launched later) still lights up the
    /// Discord button without a relaunch. Falls back to `config.swiftBotSSO`.
    private let swiftBotSSOProvider: (@Sendable () async -> WebSwiftBotSSO?)?
    /// Resolves Twitch sign-in live for the same reason: the operator's
    /// "Allow Twitch OAuth sign-in" switch must take effect immediately rather
    /// than at the next launch. Falls back to `config.twitch`.
    private let twitchCredentialsProvider: (@Sendable () async -> WebProviderCredentials?)?
    /// Login-page logo PNGs, served at /app/logo-dark.png and
    /// /app/logo-light.png; the page picks per color scheme. When nil the page
    /// falls back to a drawn gem mark.
    private let logoDarkPNG: Data?
    private let logoLightPNG: Data?
    /// Receives human-readable audit sentences ("Gabe signed in …") for the
    /// app's Activity Log. Optional; auditing is best-effort.
    private let audit: (@Sendable (String) async -> Void)?

    public init(
        config: WebDashboardConfig,
        manager: SQLiteManager,
        apiRoutes: DiscordAPIRoutes,
        swiftBotSSOProvider: (@Sendable () async -> WebSwiftBotSSO?)? = nil,
        twitchCredentialsProvider: (@Sendable () async -> WebProviderCredentials?)? = nil,
        logoDarkPNG: Data? = nil,
        logoLightPNG: Data? = nil,
        audit: (@Sendable (String) async -> Void)? = nil,
        localCredentialsProvider: (@Sendable () async -> WebLocalCredentials?)? = nil,
        oauthSession: URLSession? = nil
    ) {
        self.config = config
        self.localCredentialsProvider = localCredentialsProvider
        self.manager = manager
        self.apiRoutes = apiRoutes
        self.swiftBotSSOProvider = swiftBotSSOProvider
        self.twitchCredentialsProvider = twitchCredentialsProvider
        self.logoDarkPNG = logoDarkPNG
        self.logoLightPNG = logoLightPNG
        self.audit = audit
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        self.urlSession = oauthSession ?? URLSession(configuration: cfg)
    }

    /// Current SwiftBot SSO config, or nil when unavailable. Requires a public
    /// base URL (the assertion returns to our https callback) and a secret.
    private func currentSwiftBotSSO() async -> WebSwiftBotSSO? {
        guard config.baseURLSupportsSignIn else { return nil }
        // A live provider is authoritative: returning nil means SwiftBot is
        // offline or no longer paired, so don't fall back to stale settings
        // and advertise a Discord sign-in that cannot complete.
        let sso: WebSwiftBotSSO?
        if let swiftBotSSOProvider {
            sso = await swiftBotSSOProvider()
        } else {
            sso = config.swiftBotSSO
        }
        guard let sso, !sso.hmacSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return sso
    }

    /// Current Twitch OAuth credentials, or nil when Twitch sign-in is off.
    /// Requires a public base URL (Twitch redirects back to our https callback).
    private func currentTwitchCredentials() async -> WebProviderCredentials? {
        guard config.baseURLSupportsSignIn else { return nil }
        // As with SwiftBot SSO, a live provider is authoritative: nil means the
        // operator switched Twitch sign-in off, so don't fall back to the
        // credentials captured at start-up and keep advertising the button.
        let creds: WebProviderCredentials?
        if let twitchCredentialsProvider {
            creds = await twitchCredentialsProvider()
        } else {
            creds = config.twitch
        }
        guard let creds,
              !creds.clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !creds.clientSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return creds
    }

    private func currentLocalCredentials() async -> WebLocalCredentials? {
        if let localCredentialsProvider { return await localCredentialsProvider() }
        return config.local
    }

    /// Credentials for `provider`, resolved live where a provider closure exists.
    private func currentCredentials(for provider: WebProvider) async -> WebProviderCredentials? {
        switch provider {
        case .twitch: return await currentTwitchCredentials()
        case .discord: return config.credentials(for: .discord)
        }
    }

    // MARK: - Registration

    public func configure(_ router: HTTPRouter) async {
        let me = self

        await router.register(HTTPRoute(method: "GET", pattern: "/") { req, _ in
            await me.handleRoot(req)
        })
        await router.register(HTTPRoute(method: "GET", pattern: WebDashboardConfig.invitePath) { req, _ in
            await me.handleInvitation(req)
        })
        await router.register(HTTPRoute(method: "GET", pattern: WebDashboardConfig.loginPath) { req, _ in
            await me.handleLoginChooser(req)
        })
        await router.register(HTTPRoute(method: "GET", pattern: "/login/swiftbot") { req, _ in
            await me.handleSwiftBotLogin(req)
        })
        await router.register(HTTPRoute(method: "GET", pattern: "/login/:provider") { req, params in
            await me.handleProviderLogin(req, providerRaw: params["provider"])
        })
        await router.register(HTTPRoute(method: "POST", pattern: "/login/local") { req, _ in
            await me.handleLocalLogin(req)
        })
        await router.register(HTTPRoute(method: "GET", pattern: WebDashboardConfig.callbackPath) { req, _ in
            await me.handleCallback(req)
        })
        await router.register(HTTPRoute(method: "GET", pattern: "/oauth/swiftbot/callback") { req, _ in
            await me.handleSwiftBotSSOCallback(req)
        })
        await router.register(HTTPRoute(method: "GET", pattern: WebDashboardConfig.appPath) { req, _ in
            await me.handleApp(req)
        })
        await router.register(HTTPRoute(method: "GET", pattern: "/app/app.js") { _, _ in
            var script = WebDashboardAssets.appJS
#if DEBUG
            // Declares the one same-origin portrait the avatar guard will accept.
            // Absent from every build that is not taking marketing captures.
            if MarketingDashboardFixture.isEnabled {
                script = MarketingDashboardFixture.scriptPrelude + script
            }
#endif
            return HTTPResponse(statusCode: 200,
                                headers: ["Content-Type": "application/javascript; charset=utf-8",
                                          "X-Content-Type-Options": "nosniff",
                                          "Cache-Control": "no-store, no-cache, must-revalidate, max-age=0"],
                                body: Data(script.utf8))
        })
        await router.register(HTTPRoute(method: "GET", pattern: "/app/login.js") { _, _ in
            HTTPResponse(statusCode: 200,
                         headers: ["Content-Type": "application/javascript; charset=utf-8",
                                   "X-Content-Type-Options": "nosniff",
                                   "Cache-Control": "no-store, no-cache, must-revalidate, max-age=0"],
                         body: Data(WebDashboardAssets.loginJS.utf8))
        })
        // Browsers request /favicon.ico unprompted; modern ones accept PNG
        // bytes there. The <link rel="icon"> tags on each page make the format
        // explicit anyway.
        if let favicon = logoDarkPNG {
            await router.register(HTTPRoute(method: "GET", pattern: "/favicon.ico") { _, _ in
                HTTPResponse(statusCode: 200,
                             headers: ["Content-Type": "image/png",
                                       "Cache-Control": "public, max-age=86400",
                                       "Content-Length": "\(favicon.count)"],
                             body: favicon)
            })
        }
#if DEBUG
        // Debug-only portrait for marketing captures. The bytes live in the app
        // bundle, so this is registered only when they are actually there.
        if MarketingDashboardFixture.isEnabled, let portrait = MarketingDashboardFixture.avatarPNG {
            await router.register(HTTPRoute(method: "GET", pattern: MarketingDashboardFixture.avatarPath) { _, _ in
                HTTPResponse(statusCode: 200,
                             headers: ["Content-Type": "image/png",
                                       "Cache-Control": "no-store",
                                       "Content-Length": "\(portrait.count)"],
                             body: portrait)
            })
        }
#endif
        var images = WebDashboardAssets.loadingLayers
        images["/app/logo-dark.png"] = logoDarkPNG
        images["/app/logo-light.png"] = logoLightPNG
        for (path, data) in images {
            let contentType = path.hasSuffix(".webp") ? "image/webp" : "image/png"
            await router.register(HTTPRoute(method: "GET", pattern: path) { _, _ in
                HTTPResponse(statusCode: 200,
                             headers: ["Content-Type": contentType,
                                       "Cache-Control": "public, max-age=86400",
                                       "Content-Length": "\(data.count)"],
                             body: data)
            })
        }

        // Session-scoped API. Each resolves the principal from the cookie.
        await router.register(HTTPRoute(method: "GET", pattern: "/me/session") { req, _ in
            await me.withSession(req, allowSetup: true) { s in await me.handleSessionInfo(s) }
        })
        await router.register(HTTPRoute(method: "GET", pattern: "/me/projection") { req, _ in
            await me.withSession(req) { s in await me.projection(for: s) }
        })
        await router.register(HTTPRoute(method: "GET", pattern: "/me/games") { req, _ in
            await me.withSession(req) { _ in await me.apiRoutes.webKnownGames() }
        })
        await router.register(HTTPRoute(method: "GET", pattern: "/me/campaigns") { req, _ in
            await me.withSession(req) { s in await me.campaigns(for: s) }
        })
        await router.register(HTTPRoute(method: "POST", pattern: WebDashboardConfig.logoutPath) { req, _ in
            await me.handleLogout(req)
        })
        await router.register(HTTPRoute(method: "POST", pattern: "/me/account/remove") { req, _ in
            await me.withSession(req, requireCSRF: true) { s in
                await me.removeAccount(for: s, body: req.body)
            }
        })
        await router.register(HTTPRoute(method: "POST", pattern: "/me/campaigns/:campaignId/:action") { req, params in
            await me.withSession(req, requireCSRF: true) { s in
                guard let campaignId = params["campaignId"], let action = params["action"] else { return .badRequest }
                return await me.campaignAction(for: s, campaignId: campaignId, action: action, body: req.body)
            }
        })
        await router.register(HTTPRoute(method: "PUT", pattern: "/me/miners/:accountId/priorities") { req, params in
            await me.withSession(req, requireCSRF: true) { s in
                guard let accountId = params["accountId"] else { return .badRequest }
                return await me.setPriorities(for: s, accountId: accountId, body: req.body)
            }
        })
        await router.register(HTTPRoute(method: "PUT", pattern: "/me/miners/:accountId/exclusions") { req, params in
            await me.withSession(req, requireCSRF: true) { s in
                guard let accountId = params["accountId"] else { return .badRequest }
                return await me.setExclusions(for: s, accountId: accountId, body: req.body)
            }
        })
        // Notification preferences.
        await router.register(HTTPRoute(method: "GET", pattern: "/me/miners/:accountId/notifications") { req, params in
            await me.withSession(req) { s in
                guard let accountId = params["accountId"] else { return .badRequest }
                return await me.withNotificationProvider(s, accountId: accountId) { provider async throws(WebNotificationError) in
                    .json(try await provider.notificationSettings(accountId: accountId))
                }
            }
        })
        await router.register(HTTPRoute(method: "PUT", pattern: "/me/miners/:accountId/notifications") { req, params in
            await me.withSession(req, requireCSRF: true) { s in
                guard let accountId = params["accountId"],
                      let update = try? JSONDecoder().decode(WebNotificationSettingsUpdate.self, from: req.body) else {
                    return .badRequest
                }
                return await me.withNotificationProvider(s, accountId: accountId) { provider async throws(WebNotificationError) in
                    .json(try await provider.updateNotificationSettings(accountId: accountId, update))
                }
            }
        })
        // Account-link warnings: what the banner shows, and each miner's
        // choices to hide them. Display-only; mining is untouched.
        await router.register(HTTPRoute(method: "GET", pattern: "/me/miners/:accountId/link-warnings") { req, params in
            await me.withSession(req) { s in
                guard let accountId = params["accountId"] else { return .badRequest }
                return await me.withNotificationProvider(s, accountId: accountId) { provider async throws(WebNotificationError) in
                    .json(try await provider.linkWarnings(accountId: accountId))
                }
            }
        })
        await router.register(HTTPRoute(method: "POST", pattern: "/me/miners/:accountId/link-warnings/suppress") { req, params in
            await me.withSession(req, requireCSRF: true) { s in
                guard let accountId = params["accountId"] else { return .badRequest }
                return await me.withNotificationProvider(s, accountId: accountId) { provider async throws(WebNotificationError) in
                    guard let body = try? JSONDecoder().decode(WebLinkWarningSuppressRequest.self, from: req.body) else {
                        return .badRequest
                    }
                    return .json(try await provider.suppressLinkWarning(accountId: accountId, body))
                }
            }
        })
        await router.register(HTTPRoute(method: "POST", pattern: "/me/miners/:accountId/link-warnings/restore") { req, params in
            await me.withSession(req, requireCSRF: true) { s in
                guard let accountId = params["accountId"] else { return .badRequest }
                return await me.withNotificationProvider(s, accountId: accountId) { provider async throws(WebNotificationError) in
                    guard let body = try? JSONDecoder().decode(WebLinkWarningRestoreRequest.self, from: req.body.isEmpty ? Data("{}".utf8) : req.body) else {
                        return .badRequest
                    }
                    return .json(try await provider.restoreLinkWarnings(accountId: accountId, gameKey: body.gameKey))
                }
            }
        })
        await router.register(HTTPRoute(method: "POST", pattern: "/me/miners/:accountId/control/:action") { req, params in
            await me.withSession(req, requireCSRF: true) { s in
                guard let accountId = params["accountId"], let actionStr = params["action"],
                      let action = MinerControlAction(rawValue: actionStr) else { return .badRequest }
                return await me.controlMiner(for: s, accountId: accountId, action: action)
            }
        })
        await router.register(HTTPRoute(method: "POST", pattern: "/me/invites") { req, _ in
            await me.withSession(req, requireCSRF: true) { session in
                await me.createInvitation(for: session)
            }
        })
        await router.register(HTTPRoute(method: "POST", pattern: "/me/access") { req, _ in
            await me.withSession(req, requireCSRF: true, allowSetup: true) { session in
                await me.accessAction(session, id: "", action: "request")
            }
        })
        await router.register(HTTPRoute(method: "POST", pattern: "/me/access/:id/:action") { req, params in
            await me.withSession(req, requireCSRF: true, allowSetup: true) { session in
                guard let id = params["id"], let action = params["action"], action != "request" else { return .badRequest }
                return await me.accessAction(session, id: id, action: action)
            }
        })

        webLogger.info("Web dashboard routes registered (base=\(self.config.normalisedBase ?? "local-only", privacy: .public) discord=\(self.config.discordEnabled, privacy: .public) twitch=\(self.config.twitchEnabled, privacy: .public) local=\(self.config.localEnabled, privacy: .public))")
    }

    // MARK: - Principal-aware dispatch

    private func projection(for s: WebSessionRecord) async -> HTTPResponse {
#if DEBUG
        // Deliberately ahead of the operator checks: the capture wants the
        // member view, and the fixture session would otherwise be resolved
        // against accounts that do not exist.
        if MarketingDashboardFixture.isEnabled {
            let shared = await apiRoutes.marketingSharedPriorities()
            return .json(MarketingDashboardFixture.projection(shared: shared))
        }
#endif
        if s.principalType == WebProvider.twitch.rawValue {
            if await apiRoutes.isOperatorTwitch(twitchId: s.principalId) {
                return await apiRoutes.webOverview()
            }
            return await apiRoutes.webProjectionTwitch(twitchId: s.principalId)
        } else if s.principalType == WebProvider.discord.rawValue {
            if await apiRoutes.isOperatorDiscord(discordId: s.principalId) {
                return await apiRoutes.webOverview()
            }
            return await apiRoutes.webProjection(discordId: s.principalId)
        } else {
            return await apiRoutes.webOverview()
        }
    }

    private func setPriorities(for s: WebSessionRecord, accountId: String, body: Data) async -> HTTPResponse {
        switch s.principalType {
        case Self.localPrincipal:
            // The operator may manage any mined account.
            return await apiRoutes.webSetPrioritiesTwitch(twitchId: accountId, body: body)
        case WebProvider.twitch.rawValue:
            let isOperator = await apiRoutes.isOperatorTwitch(twitchId: s.principalId)
            guard accountId == s.principalId || isOperator else {
                return .error(code: "forbidden", message: "You can only manage your own miner.", statusCode: 403)
            }
            return await apiRoutes.webSetPrioritiesTwitch(twitchId: accountId, body: body)
        default:
            let isOperator = await apiRoutes.isOperatorDiscord(discordId: s.principalId)
            let owns = await apiRoutes.webVerifiesDiscordOwnership(discordId: s.principalId, accountId: accountId)
            guard owns || isOperator else {
                return .error(code: "forbidden", message: "You can only manage your own miner.", statusCode: 403)
            }
            return await apiRoutes.webSetPrioritiesTwitch(twitchId: accountId, body: body)
        }
    }

    private func setExclusions(for s: WebSessionRecord, accountId: String, body: Data) async -> HTTPResponse {
        switch s.principalType {
        case Self.localPrincipal:
            return await apiRoutes.webSetExcludedGamesTwitch(twitchId: accountId, body: body)
        case WebProvider.twitch.rawValue:
            guard accountId == s.principalId else {
                return .error(code: "forbidden", message: "You can only manage your own miner.", statusCode: 403)
            }
        default:
            guard await apiRoutes.webVerifiesDiscordOwnership(discordId: s.principalId, accountId: accountId) else {
                return .error(code: "forbidden", message: "You can only manage your own miner.", statusCode: 403)
            }
        }
        return await apiRoutes.webSetExcludedGamesTwitch(twitchId: accountId, body: body)
    }

    private func controlMiner(for s: WebSessionRecord, accountId: String, action: MinerControlAction) async -> HTTPResponse {
        let isAllowed: Bool
        switch s.principalType {
        case Self.localPrincipal:
            isAllowed = true
        case WebProvider.twitch.rawValue:
            let isOperator = await apiRoutes.isOperatorTwitch(twitchId: s.principalId)
            isAllowed = (s.principalId == accountId) || isOperator
        default:
            let isOperator = await apiRoutes.isOperatorDiscord(discordId: s.principalId)
            let owns = await apiRoutes.webVerifiesDiscordOwnership(discordId: s.principalId, accountId: accountId)
            isAllowed = owns || isOperator
        }

        guard isAllowed else {
            return .error(code: "forbidden", message: "You cannot control this miner.", statusCode: 403)
        }

        guard await apiRoutes.hasMinerControlByAccount() else {
            return .error(code: "control_unavailable", message: "Miner controls are not available.", statusCode: 503)
        }

        let response = await apiRoutes.executeMinerControlByAccount(accountId: accountId, action: action)
        return HTTPResponse.json(response, statusCode: response.ok ? 200 : 409)
    }

    /// Removes the explicitly selected miner after checking the session's permission.
    /// Never substitute the signed-in account for the account shown in the confirmation.
    private func removeAccount(for s: WebSessionRecord, body: Data) async -> HTTPResponse {
        struct Confirmation: Decodable {
            let confirmation: String
            let accountId: String?

            enum CodingKeys: String, CodingKey {
                case confirmation
                case accountId = "account_id"
            }
        }
        guard let request = try? JSONDecoder().decode(Confirmation.self, from: body),
              request.confirmation == "swiftminer" else {
            return .error(code: "confirmation_required", message: "Type swiftminer exactly to disconnect the selected Twitch account.", statusCode: 400)
        }

        guard let accountId = request.accountId, !accountId.isEmpty else {
            return .error(code: "account_required", message: "Choose a Twitch account to disconnect.", statusCode: 400)
        }
        switch s.principalType {
        case WebProvider.twitch.rawValue, WebProvider.discord.rawValue:
            guard await canManageMiner(s, accountId: accountId) else {
                return .error(code: "forbidden", message: "You cannot disconnect this Twitch account.", statusCode: 403)
            }
        case Self.localPrincipal:
            #if DEBUG
            break
            #else
            return .error(code: "not_supported", message: "Account removal is not available from the local host dashboard.", statusCode: 409)
            #endif
        default:
            return .error(code: "not_supported", message: "Account removal is not available for this session.", statusCode: 409)
        }

        guard let account = await manager.twitchAccount(twitchId: accountId) else {
            return .error(code: "account_not_found", message: "This Twitch account is no longer managed by SwiftMiner.", statusCode: 404)
        }
        let signedInAccountRemoved = s.principalType == WebProvider.twitch.rawValue
            ? accountId == s.principalId
            : s.principalType == WebProvider.discord.rawValue && account.ownerDiscordId == s.principalId
        guard await apiRoutes.removeMinerByAccount(accountId: accountId) else {
            return .error(code: "removal_failed", message: "SwiftMiner could not remove this account. Please try again.", statusCode: 409)
        }

        await audit?("Disconnected \(account.username) from SwiftMiner and requested Twitch authorization revocation")
        struct RemovalResult: Encodable {
            let ok = true
            let accountId: String
            let username: String
            let signedInAccountRemoved: Bool

            enum CodingKeys: String, CodingKey {
                case ok, username
                case accountId = "account_id"
                case signedInAccountRemoved = "signed_in_account_removed"
            }
        }
        return .json(RemovalResult(accountId: accountId, username: account.username, signedInAccountRemoved: signedInAccountRemoved))
    }

    private func campaignAction(for s: WebSessionRecord, campaignId: String, action: String, body: Data) async -> HTTPResponse {
        // Campaign ignore/prioritise decisions are Discord-keyed.
        let discordId: String
        switch s.principalType {
        case Self.localPrincipal:
            return .error(code: "not_supported", message: "Campaign decisions aren't available for the local host view.", statusCode: 409)
        case WebProvider.twitch.rawValue:
            guard let owner = await manager.ownerDiscordId(forTwitchAccount: s.principalId) else {
                return .error(code: "link_required", message: "Link a Discord account to manage campaign decisions.", statusCode: 409)
            }
            discordId = owner
        default:
            discordId = s.principalId
        }
        return await apiRoutes.webCampaignAction(discordId: discordId, campaignId: campaignId, action: action, body: body)
    }

    private func campaigns(for s: WebSessionRecord) async -> HTTPResponse {
        struct Campaigns: Encodable { let campaigns: [WebCampaignSummary] }
        switch s.principalType {
        case WebProvider.twitch.rawValue:
            return await apiRoutes.webCampaigns(accountId: s.principalId)
        case WebProvider.discord.rawValue:
            guard let accountId = await manager.firstTwitchAccountId(ownerDiscordId: s.principalId) else {
                return HTTPResponse.json(Campaigns(campaigns: []))
            }
            return await apiRoutes.webCampaigns(accountId: accountId)
        default:
            return HTTPResponse.json(Campaigns(campaigns: []))
        }
    }

    /// Principal type stored for local username/password sessions.
    private static let localPrincipal = "local"

    // MARK: - Session gate

    private func withSession(
        _ req: HTTPRequest,
        requireCSRF: Bool = false,
        allowSetup: Bool = false,
        _ body: (WebSessionRecord) async -> HTTPResponse
    ) async -> HTTPResponse {
#if DEBUG
        if MarketingDashboardFixture.isEnabled {
            return await body(MarketingDashboardFixture.session())
        }
#endif
        guard let session = await currentSession(req) else { return .unauthorized }
        if session.principalType == "setup" && !allowSetup {
            return .error(code: "setup_only", message: "Finish account setup first.", statusCode: 403)
        }
        if requireCSRF {
            guard let presented = req.header(WebDashboardConfig.csrfHeaderName),
                  WebSecurity.constantTimeEquals(presented, session.csrfToken) else {
                let actor = await actorName(session)
                await audit?("Blocked a request from \(actor) — missing or invalid CSRF token")
                return .error(code: "csrf_failed", message: "Missing or invalid CSRF token.", statusCode: 403)
            }
        }
        return await body(session)
    }

    static func sessionStorageID(for rawSessionID: String) -> String {
        let digest = SHA256.hash(data: Data(rawSessionID.utf8))
        return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    private func currentSession(_ req: HTTPRequest) async -> WebSessionRecord? {
#if DEBUG
        if MarketingDashboardFixture.isEnabled { return MarketingDashboardFixture.session() }
#endif
        let cookies = WebCookie.parse(req.header("cookie"))
        let sid = cookies[config.sessionCookieName]
            ?? (isLocalRequest(req) ? cookies[WebDashboardConfig.localSessionCookieName] : nil)
        guard let sid else { return nil }
        let hashedID = Self.sessionStorageID(for: sid)
        let now = Date().timeIntervalSince1970
        let fetched = await manager.fetchWebSession(id: hashedID, now: now)
        guard let session = fetched else { return nil }
        if session.principalType == Self.localPrincipal {
            guard isLocalRequest(req), let creds = await currentLocalCredentials(),
                  let fingerprint = session.localCredentialFingerprint,
                  WebSecurity.constantTimeEquals(fingerprint, creds.sessionFingerprint) else {
                await manager.deleteWebSession(id: hashedID)
                return nil
            }
        }
        return session
    }

    // MARK: - Page handlers

    private func handleRoot(_ req: HTTPRequest) async -> HTTPResponse {
        if await currentSession(req) != nil { return .redirect(to: WebDashboardConfig.appPath) }
        return .redirect(to: WebDashboardConfig.loginPath)
    }

    private var unavailableInvitation: HTTPResponse {
        .html(WebDashboardAssets.statusMessage(title: "Invitation unavailable",
            text: "This link is invalid, expired or already used. Ask your host for a new invitation.",
            linkText: "Already connected? Sign in"), statusCode: 410)
    }

    private func handleInvitation(_ req: HTTPRequest) async -> HTTPResponse {
        guard await currentTwitchCredentials() != nil, let access = await apiRoutes.webAccess else {
            return .redirect(to: WebDashboardConfig.loginPath)
        }
        guard let code = req.queryParams["code"], await access.validInvitation(code) != nil else {
            return unavailableInvitation
        }
        if let session = await currentSession(req) {
            if let identity = SetupIdentity(session: session) {
                let status = await access.current(session.id, identity: identity).status
                if status.open || status == .ready || status == .connected { return .redirect(to: WebDashboardConfig.appPath) }
            } else if session.principalType != "discord" {
                return .redirect(to: WebDashboardConfig.appPath)
            } else if await manager.firstTwitchAccountId(ownerDiscordId: session.principalId) != nil {
                return .redirect(to: WebDashboardConfig.appPath)
            }
        }
        return .html(WebDashboardAssets.invitePage(code: code))
    }

    private func handleLoginChooser(_ req: HTTPRequest) async -> HTTPResponse {
        if await currentSession(req) != nil { return .redirect(to: WebDashboardConfig.appPath) }
        let accountWasRemoved = req.queryParams["account_removed"] == "1"
        // Only offer the local form when this request is local (not the public
        // domain), so the password box never appears over the tunnel.
        let localAvailable = await currentLocalCredentials() != nil && isLocalRequest(req)
        if localAvailable {
            return .html(WebDashboardAssets.loginPage(
                discordSSOURL: nil,
                twitch: false,
                local: true,
                appIcon: logoDarkPNG != nil && logoLightPNG != nil,
                accountRemoved: accountWasRemoved
            ))
        }
        return .html(WebDashboardAssets.loginPage(
            discordSSOURL: await currentSwiftBotSSO() != nil ? "/login/swiftbot" : nil,
            twitch: await currentTwitchCredentials() != nil,
            local: false,
            appIcon: logoDarkPNG != nil && logoLightPNG != nil,
            accountRemoved: accountWasRemoved
        ))
    }

    private func handleSwiftBotLogin(_ req: HTTPRequest) async -> HTTPResponse {
        guard !isLocalRequest(req), let sso = await currentSwiftBotSSO(),
              let base = config.normalisedBase else { return .notFound }
        guard let transaction = await startLoginTransaction(provider: "swiftbot-sso") else { return .badRequest }
        var callback = URLComponents(string: base + "/oauth/swiftbot/callback")
        callback?.queryItems = [URLQueryItem(name: "state", value: transaction.state)]
        var destination = URLComponents(string: sso.origin + "/auth/companion/discord")
        destination?.queryItems = [URLQueryItem(name: "return_to", value: callback?.url?.absoluteString)]
        guard let url = destination?.url else { return .badRequest }
        return .redirect(to: url.absoluteString, setCookie: transaction.cookie)
    }

    private func startLoginTransaction(provider: String) async -> (state: String, cookie: String)? {
        let now = Date().timeIntervalSince1970
        await manager.purgeExpiredOAuthStates(now: now)
        let state = WebSecurity.randomToken()
        do {
            try await manager.createOAuthState(state, provider: provider, createdAt: now,
                                               expiresAt: now + WebDashboardConfig.oauthStateTTL)
        } catch { return nil }
        return (state, WebCookie.sessionCookie(name: config.loginCookieName, value: state,
                                               maxAge: WebDashboardConfig.oauthStateTTL, secure: config.useSecureCookies))
    }

    private func hasBrowserBinding(_ req: HTTPRequest) -> Bool {
        guard let state = req.queryParams["state"], state.count == 64,
              let cookie = WebCookie.parse(req.header("cookie"))[config.loginCookieName] else { return false }
        return WebSecurity.constantTimeEquals(state, cookie)
    }

    /// Both the socket peer and request authority must be local. Proxy metadata
    /// never grants local access: a loopback tunnel is still a public request.
    private func isLocalRequest(_ req: HTTPRequest) -> Bool {
        let proxyHeaders = ["forwarded", "x-forwarded-for", "x-forwarded-host", "x-forwarded-proto",
                            "x-real-ip", "cf-connecting-ip", "cf-ray", "true-client-ip"]
        guard !proxyHeaders.contains(where: { req.header($0) != nil }),
              let peer = req.remoteAddress,
              Self.isLocalPeer(peer),
              let rawHost = req.header("host"), !rawHost.isEmpty,
              let authority = URLComponents(string: "http://" + rawHost),
              authority.user == nil, authority.password == nil,
              authority.path.isEmpty, authority.query == nil, authority.fragment == nil,
              let host = authority.host?.lowercased(),
              (host != config.publicHost || WebDashboardConfig.isLocalHostname(config.publicHost)),
              WebDashboardConfig.isLocalHostname(host) else { return false }
        return true
    }

    private static func isLocalPeer(_ raw: String) -> Bool {
        var address = raw.lowercased()
        if address.hasPrefix("::ffff:") { address = String(address.dropFirst(7)) }
        // Peer addresses come from NWConnection, never DNS names or forwarding headers.
        guard address.contains(":") || address.split(separator: ".").count == 4 else { return false }
        return WebDashboardConfig.isLocalHostname(address)
    }

    private func handleLocalLogin(_ req: HTTPRequest) async -> HTTPResponse {
        guard let creds = await currentLocalCredentials() else {
            return .error(code: "not_available", message: "Local sign-in is disabled.", statusCode: 404)
        }
        guard isLocalRequest(req) else {
            // Local credentials must never be accepted over the public domain.
            await audit?("Blocked a local sign-in attempt over the public domain")
            return .error(code: "forbidden", message: "Local sign-in is only available on the local network.", statusCode: 403)
        }
        guard passwordVerifications < 2,
              loginLimiter.admit(peer: req.remoteAddress ?? "unknown", now: Date().timeIntervalSince1970) else {
            return HTTPResponse(statusCode: 429, headers: ["Retry-After": "300", "Cache-Control": "no-store"])
        }
        let form = WebForm.parse(req.body)
        let username = form["username"] ?? ""
        let password = form["password"] ?? ""
        guard username.utf8.count <= 256, password.utf8.count <= 4096 else { return .badRequest }
        passwordVerifications += 1
        defer { passwordVerifications -= 1 }
        let valid = await Task.detached(priority: .utility) {
            // Always perform password work, including for an unknown username.
            let passwordOK = WebSecurity.verifyLocalPassword(password, encoded: creds.passwordHash)
            let usernameOK = WebSecurity.constantTimeEquals(username, creds.username)
            return passwordOK && usernameOK
        }.value
        guard valid else {
            let attempted = String(username.prefix(32))
            await audit?("Failed local sign-in attempt\(attempted.isEmpty ? "" : " (username “\(attempted)”)")")
            return .html(WebDashboardAssets.message("Incorrect username or password.", linkToLogin: true), statusCode: 401)
        }
        // Settings may have changed while the password worker was running.
        guard let current = await currentLocalCredentials(),
              current.sessionFingerprint == creds.sessionFingerprint else { return .unauthorized }
        await audit?("\(creds.username) signed in to the web dashboard (local)")
        return await issueSession(principalType: Self.localPrincipal, principalId: creds.username, secureCookie: false, localCredentialFingerprint: creds.sessionFingerprint)
    }

    private func handleProviderLogin(_ req: HTTPRequest, providerRaw: String?) async -> HTTPResponse {
        guard let raw = providerRaw, let provider = WebProvider(rawValue: raw),
              let creds = await currentCredentials(for: provider) else {
            return .html(WebDashboardAssets.message("That sign-in method isn't available.", linkToLogin: true), statusCode: 404)
        }
        if isLocalRequest(req) {
            return .html(WebDashboardAssets.message("Use local sign-in from this address.", linkToLogin: true), statusCode: 403)
        }
        guard provider != .discord else {
            return .html(WebDashboardAssets.message("Discord sign-in is handled through SwiftBot so server membership can be verified.", linkToLogin: true), statusCode: 403)
        }
        var transactionType = provider.rawValue
        if let token = req.queryParams["invite"] {
            guard let key = await apiRoutes.webAccess?.validInvitation(token) else { return unavailableInvitation }
            transactionType = "invite:" + key
            if let session = await currentSession(req), session.principalType == "discord" {
                guard await manager.firstTwitchAccountId(ownerDiscordId: session.principalId) == nil else { return .badRequest }
                transactionType += ":" + session.id
            }
        }
        guard let transaction = await startLoginTransaction(provider: transactionType) else {
            return .error(code: "internal_error", message: "Could not start login.", statusCode: 500)
        }
        return .redirect(to: authorizeURL(provider: provider, creds: creds, state: transaction.state), setCookie: transaction.cookie)
    }

    private func handleCallback(_ req: HTTPRequest) async -> HTTPResponse {
        if let err = req.queryParams["error"] {
            webLogger.notice("OAuth callback error: \(err, privacy: .public)")
            return .html(WebDashboardAssets.message("Login was cancelled.", linkToLogin: true))
        }
        guard hasBrowserBinding(req),
              let code = req.queryParams["code"], let state = req.queryParams["state"] else {
            return .html(WebDashboardAssets.message("Invalid login response.", linkToLogin: true), statusCode: 400)
        }
        // One-time state consumption returns the provider it was minted for.
        guard let providerRaw = await manager.consumeOAuthState(state, now: Date().timeIntervalSince1970),
              let provider = WebProvider(rawValue: providerRaw.hasPrefix("invite:") ? "twitch" : providerRaw),
              let creds = await currentCredentials(for: provider) else {
            return .html(WebDashboardAssets.message("Login session expired. Please try again.", linkToLogin: true), statusCode: 400)
        }

        let principal: (type: WebProvider, id: String)
        switch provider {
        case .discord:
            guard let token = await exchangeCode(code, provider: .discord, creds: creds),
                  let id = await fetchDiscordUserId(accessToken: token), isValidSnowflake(id) else {
                return .html(WebDashboardAssets.message("Could not complete Discord login.", linkToLogin: true), statusCode: 400)
            }
            // Web-first onboarding: ensure the Discord user row exists.
            guard await apiRoutes.webSelfRegister(discordId: id) else {
                return .html(WebDashboardAssets.message("Could not set up your account.", linkToLogin: true), statusCode: 500)
            }
            principal = (.discord, id)

        case .twitch:
            guard let token = await exchangeCode(code, provider: .twitch, creds: creds),
                  let twitchUser = await fetchTwitchUser(accessToken: token, clientID: creds.clientID) else {
                return .html(WebDashboardAssets.message("Could not complete Twitch login.", linkToLogin: true), statusCode: 400)
            }
            let id = twitchUser.id
            let invitation = providerRaw.split(separator: ":", maxSplits: 2)
            var discordID: String?
            if invitation.first == "invite", invitation.count == 3 {
                guard let session = await currentSession(req), session.principalType == "discord",
                      invitation[2] == session.id,
                      await manager.firstTwitchAccountId(ownerDiscordId: session.principalId) == nil else { return .badRequest }
                discordID = session.principalId
            }
            guard let account = await manager.twitchAccount(twitchId: id) else {
                guard invitation.first == "invite", invitation.count >= 2 else {
                    return .html(WebDashboardAssets.statusMessage(title: "Invitation required",
                        text: "Ask your host for a one-time invitation, then open it to connect your Twitch account."), statusCode: 403)
                }
                let identity = SetupIdentity(twitchID: id, login: twitchUser.login, discordID: discordID)
                guard let encoded = try? JSONEncoder().encode(identity) else { return .badRequest }
                return await issueSession(principalType: "setup", principalId: String(decoding: encoded, as: UTF8.self),
                                          invitation: (String(invitation[1]), identity))
            }
            if discordID != nil {
                return .html(WebDashboardAssets.message("This miner already exists. Ask the host to link your Discord account.", linkToLogin: true), statusCode: 409)
            }
            await audit?("\(account.username) signed in to the web dashboard (Twitch)")
            principal = (.twitch, id)
        }

        return await issueSession(principalType: principal.type.rawValue, principalId: principal.id)
    }

    /// Completes Discord sign-in brokered by SwiftBot. Verifies the assertion's
    /// HMAC (pairing secret, constant-time), expiry, and single-use nonce, then
    /// issues a normal Discord-principal session.
    private func handleSwiftBotSSOCallback(_ req: HTTPRequest) async -> HTTPResponse {
        guard let sso = await currentSwiftBotSSO() else {
            return .html(WebDashboardAssets.message("Discord sign-in isn't available.", linkToLogin: true), statusCode: 404)
        }
        guard let payload = req.queryParams["sso"], !payload.isEmpty,
              let signature = req.queryParams["sig"], !signature.isEmpty else {
            return .html(WebDashboardAssets.message("Invalid sign-in response.", linkToLogin: true), statusCode: 400)
        }

        let key = SymmetricKey(data: Data(sso.hmacSecret.utf8))
        let expected = HMAC<SHA256>.authenticationCode(for: Data(payload.utf8), using: key)
            .map { String(format: "%02x", $0) }
            .joined()
        guard WebSecurity.constantTimeEquals(expected, signature.lowercased()) else {
            webLogger.notice("SwiftBot SSO rejected: bad signature")
            // Unverified payload — its claims can't be trusted, so no identity here.
            await audit?("Blocked a Discord sign-in with an invalid SwiftBot signature")
            return .html(WebDashboardAssets.message("Sign-in could not be verified.", linkToLogin: true), statusCode: 403)
        }

        let now = Date().timeIntervalSince1970
        guard let data = Self.base64URLDecode(payload),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let discordId = object["discordUserId"] as? String, isValidSnowflake(discordId),
              let exp = object["exp"] as? Int, Double(exp) >= now,
              let nonce = object["nonce"] as? String, !nonce.isEmpty else {
            await audit?("Rejected an expired or malformed Discord sign-in assertion")
            return .html(WebDashboardAssets.message("Sign-in expired. Please try again.", linkToLogin: true), statusCode: 400)
        }
        // Signature verified above, so the payload's claims are trustworthy.
        let displayName = (object["username"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Discord user"
        guard Self.swiftBotSSOConfirmsGuildMembership(object) else {
            webLogger.notice("SwiftBot SSO rejected: user is not a member of the attached server")
            await audit?("\(displayName) tried to sign in with Discord but isn't in the server")
            return .html(WebDashboardAssets.statusMessage(
                title: "Not in this server",
                text: "Your Discord account is not part of the server attached to this SwiftMiner. Ask the person who runs the miner to invite you, then try signing in again.",
                linkText: "Back to sign in"
            ), statusCode: 403)
        }

        guard hasBrowserBinding(req), let state = req.queryParams["state"],
              await manager.consumeOAuthState(state, now: now) == "swiftbot-sso" else {
            return .html(WebDashboardAssets.message("Login session expired. Please sign in again in this browser.", linkToLogin: true), statusCode: 400)
        }

        // Single-use: recording the nonce fails on replay (primary-key insert).
        do {
            try await manager.createOAuthState("sso-nonce:\(nonce)", provider: "swiftbot-sso", createdAt: now, expiresAt: Double(exp))
        } catch {
            webLogger.notice("SwiftBot SSO rejected: replayed nonce")
            await audit?("Rejected a replayed Discord sign-in for \(displayName)")
            return .html(WebDashboardAssets.message("Sign-in expired. Please try again.", linkToLogin: true), statusCode: 400)
        }

        guard await apiRoutes.webSelfRegister(discordId: discordId) else {
            return .html(WebDashboardAssets.message("Could not set up your account.", linkToLogin: true), statusCode: 500)
        }
        await audit?("\(displayName) signed in to the web dashboard (Discord)")
        return await issueSession(principalType: WebProvider.discord.rawValue, principalId: discordId)
    }

    private static func swiftBotSSOConfirmsGuildMembership(_ object: [String: Any]) -> Bool {
        for key in ["isGuildMember", "guildMember", "isServerMember", "serverMember", "memberOfAttachedServer"] {
            guard let rawValue = object[key] else { continue }
            if let value = rawValue as? Bool {
                return value
            }
            if let value = rawValue as? NSNumber {
                return value.boolValue
            }
            if let value = rawValue as? String {
                switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "true", "1", "yes":
                    return true
                case "false", "0", "no":
                    return false
                default:
                    continue
                }
            }
        }
        return false
    }

    private static func base64URLDecode(_ value: String) -> Data? {
        var s = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }

    private func issueSession(principalType: String, principalId: String, secureCookie: Bool? = nil,
                              localCredentialFingerprint: String? = nil,
                              invitation: (key: String, identity: SetupIdentity)? = nil) async -> HTTPResponse {
        let now = Date().timeIntervalSince1970
        await manager.purgeExpiredWebSessions(now: now)
        let sessionId = WebSecurity.randomToken()
        let storedSessionId = Self.sessionStorageID(for: sessionId)
        let csrf = WebSecurity.randomToken()
        let ttl: TimeInterval = principalType == "setup" ? 3600 : WebDashboardConfig.sessionTTL
        do {
            try await manager.createWebSession(
                id: storedSessionId,
                principalType: principalType,
                principalId: principalId,
                csrfToken: csrf,
                createdAt: now,
                expiresAt: now + ttl,
                localCredentialFingerprint: localCredentialFingerprint
            )
        } catch {
            return .html(WebDashboardAssets.message("Could not create your session.", linkToLogin: true), statusCode: 500)
        }
        if principalType == "setup" {
            guard let invitation, let access = await apiRoutes.webAccess,
                  await access.claimInvitation(invitation.key, session: storedSessionId, identity: invitation.identity) else {
                await manager.deleteWebSession(id: storedSessionId)
                return unavailableInvitation
            }
        }
        let cookie = WebCookie.sessionCookie(
            name: (secureCookie ?? config.useSecureCookies) ? WebDashboardConfig.sessionCookieName : WebDashboardConfig.localSessionCookieName,
            value: sessionId,
            maxAge: ttl,
            secure: secureCookie ?? config.useSecureCookies
        )
        webLogger.info("Web session issued (\(principalType, privacy: .public))")
        return .redirect(to: WebDashboardConfig.appPath, setCookie: cookie)
    }

    private func handleApp(_ req: HTTPRequest) async -> HTTPResponse {
        guard await currentSession(req) != nil else { return .redirect(to: WebDashboardConfig.loginPath) }
        return .html(WebDashboardAssets.appHTML)
    }

    private func isOperatorSession(_ s: WebSessionRecord) async -> Bool {
        switch s.principalType {
        case Self.localPrincipal:
            return true
        case WebProvider.twitch.rawValue:
            return await apiRoutes.isOperatorTwitch(twitchId: s.principalId)
        case WebProvider.discord.rawValue:
            return await apiRoutes.isOperatorDiscord(discordId: s.principalId)
        default:
            return false
        }
    }

    private func accessAction(_ session: WebSessionRecord, id: String, action: String) async -> HTTPResponse {
        guard let access = await apiRoutes.webAccess else { return .notFound }
        let accepted: Bool
        if action == "approve" || action == "decline" {
            guard await isOperatorSession(session) else {
                return .error(code: "host_only", message: "Only the host can review requests.", statusCode: 403)
            }
            accepted = await access.decide(id, approve: action == "approve")
            if accepted { await audit?("\(await actorName(session)) chose to \(action) a remote account request") }
        } else {
            guard let identity = SetupIdentity(session: session) else { return .badRequest }
            switch action {
            case "request":
                guard await currentTwitchCredentials() != nil else { return .notFound }
                accepted = await access.request(session.id, identity: identity, deadline: Date(timeIntervalSince1970: session.expiresAt))
            case "activate":
                guard await currentTwitchCredentials() != nil else { return .notFound }
                accepted = await access.activate(session.id, id: id)
            case "cancel":
                accepted = await access.cancel(session.id, id: id)
            case "finish":
                let view = await access.current(session.id, identity: identity)
                guard view.id == id, view.status == .connected,
                      let account = await manager.twitchAccount(twitchId: identity.twitchID),
                      identity.discordID == nil || account.ownerDiscordId == identity.discordID,
                      await access.consume(session.id, id: id) else { return .badRequest }
                await manager.deleteWebSession(id: session.id)
                return await issueSession(principalType: identity.discordID == nil ? "twitch" : "discord",
                                          principalId: identity.discordID ?? identity.twitchID)
            default: return .badRequest
            }
        }
        guard accepted else {
            return .error(code: "request_changed", message: "Request unavailable. Check for an existing request or ask the host for help.", statusCode: 409)
        }
        return .json(["ok": true])
    }

    /// Whether this session may manage `accountId`: its own miner, a miner its
    /// Discord user owns, or any miner for the operator.
    private func canManageMiner(_ s: WebSessionRecord, accountId: String) async -> Bool {
        switch s.principalType {
        case Self.localPrincipal:
            return true
        case WebProvider.twitch.rawValue:
            if accountId == s.principalId { return true }
            return await apiRoutes.isOperatorTwitch(twitchId: s.principalId)
        case WebProvider.discord.rawValue:
            if await apiRoutes.webVerifiesDiscordOwnership(discordId: s.principalId, accountId: accountId) { return true }
            return await apiRoutes.isOperatorDiscord(discordId: s.principalId)
        default:
            return false
        }
    }

    private func withNotificationProvider(
        _ s: WebSessionRecord,
        accountId: String,
        _ body: (any WebNotificationProvider) async throws(WebNotificationError) -> HTTPResponse
    ) async -> HTTPResponse {
#if DEBUG
        if MarketingDashboardFixture.isEnabled {
            do { return try await body(MarketingDashboardFixture.notifications) } catch { return error.response }
        }
#endif
        guard await canManageMiner(s, accountId: accountId) else {
            return .error(code: "forbidden", message: "You can only manage your own miner.", statusCode: 403)
        }
        guard let provider = await apiRoutes.notificationProvider else {
            return WebNotificationError.unavailable.response
        }
        do {
            return try await body(provider)
        } catch {
            return error.response
        }
    }

    private func createInvitation(for session: WebSessionRecord) async -> HTTPResponse {
        guard await isOperatorSession(session) else {
            return .error(code: "host_only", message: "Only the host can create invitations.", statusCode: 403)
        }
        guard let base = config.baseURL else { return .notFound }
        do {
            let url = try await createHostInvitation(for: base)
            return .json(["inviteURL": url.absoluteString])
        } catch {
            guard error == .limitReached else { return .notFound }
            return .error(code: "invite_limit", message: "Too many unused invitations. Try again later.", statusCode: 429)
        }
    }

    public enum InvitationError: Error { case unavailable, limitReached }

    /// Used by the host Mac and the authenticated operator route above. The address
    /// shown in Settings must still match the dashboard running on this Mac.
    public func createHostInvitation(for address: URL) async throws(InvitationError) -> URL {
        guard config.useSecureCookies, let base = config.baseURL, base == address,
              let host = base.host, !host.isEmpty, await currentTwitchCredentials() != nil,
              let access = await apiRoutes.webAccess else { throw .unavailable }
        guard let code = await access.createInvitation() else { throw .limitReached }
        var origin = URLComponents()
        origin.scheme = "https"
        origin.host = host
        origin.port = base.port
        origin.path = WebDashboardConfig.invitePath
        origin.queryItems = [URLQueryItem(name: "code", value: code)]
        guard let url = origin.url else { throw .unavailable }
        return url
    }

    private func handleSessionInfo(_ s: WebSessionRecord) async -> HTTPResponse {
        struct Info: Encodable {
            let provider: String
            let csrfToken: String
            let allowsOperatorAccountRemoval: Bool
            let appVersion: String?
            let engineVersion: String
            let setup: WebAccessRequests.View?
            let requests: [WebAccessRequests.View]?
            let twitchSetup: Bool
            let editableExclusions: [String]?
            let host: String?
            let canInvite: Bool

            enum CodingKeys: String, CodingKey {
                case provider
                case csrfToken
                case allowsOperatorAccountRemoval = "allows_operator_account_removal"
                case appVersion = "app_version"
                case engineVersion = "engine_version"
                case setup, requests, twitchSetup, editableExclusions, host, canInvite
            }
        }
        #if DEBUG
        let allowsOperatorAccountRemoval = s.principalType == Self.localPrincipal
        #else
        let allowsOperatorAccountRemoval = false
        #endif
        let access = await apiRoutes.webAccess
        let enabled = await currentTwitchCredentials() != nil && access != nil
        var setup: WebAccessRequests.View?
        if let identity = SetupIdentity(session: s) { setup = await access?.current(s.id, identity: identity) }
        let hostSession = await isOperatorSession(s)
        var editable: [String]?
        if s.principalType == "twitch" {
            editable = [s.principalId]
        } else if s.principalType == "discord" {
            editable = []
            for id in await manager.allTwitchAccountIds() where await apiRoutes.webVerifiesDiscordOwnership(discordId: s.principalId, accountId: id) {
                editable?.append(id)
            }
        }
        return .json(Info(
            provider: s.principalType,
            csrfToken: s.csrfToken,
            allowsOperatorAccountRemoval: allowsOperatorAccountRemoval,
            appVersion: Self.runningAppVersion,
            engineVersion: MinerEngineVersion.current,
            setup: setup,
            requests: hostSession ? await access?.queue() : nil,
            twitchSetup: enabled,
            editableExclusions: editable,
            host: setup == nil ? nil : await manager.operatorAccount()?.username,
            canInvite: hostSession && enabled && config.useSecureCookies
        ))
    }

    /// The marketing version of whatever process is serving the dashboard. In
    /// the app this is SwiftMiner's own version; running the service standalone
    /// there is no Info.plist to read, so the footer simply omits it rather
    /// than inventing a number.
    static let runningAppVersion: String? = {
        let value = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }()

    /// Human-readable name for a session's principal, for audit entries.
    private func actorName(_ s: WebSessionRecord) async -> String {
        switch s.principalType {
        case WebProvider.twitch.rawValue:
            return await manager.twitchAccount(twitchId: s.principalId)?.username ?? "Twitch user"
        case Self.localPrincipal:
            return s.principalId
        case WebProvider.discord.rawValue:
            if let accountId = await manager.firstTwitchAccountId(ownerDiscordId: s.principalId),
               let account = await manager.twitchAccount(twitchId: accountId) {
                return account.username
            }
            return "Discord user"
        default:
            return "Web user"
        }
    }

    private func handleLogout(_ req: HTTPRequest) async -> HTTPResponse {
        if let s = await currentSession(req) {
            guard let presented = req.header(WebDashboardConfig.csrfHeaderName),
                  WebSecurity.constantTimeEquals(presented, s.csrfToken) else {
                let actor = await actorName(s)
                await audit?("Blocked a logout request from \(actor) — missing or invalid CSRF token")
                return .error(code: "csrf_failed", message: "Missing or invalid CSRF token.", statusCode: 403)
            }
            if s.principalType == "setup" { _ = await apiRoutes.webAccess?.cancel(s.id) }
            await manager.deleteWebSession(id: s.id)
            let actor = await actorName(s)
            await audit?("\(actor) signed out of the web dashboard")
        }
        let localCookie = isLocalRequest(req)
            && WebCookie.parse(req.header("cookie"))[WebDashboardConfig.localSessionCookieName] != nil
        let cookieName = localCookie ? WebDashboardConfig.localSessionCookieName : config.sessionCookieName
        let cleared = WebCookie.expiredCookie(name: cookieName, secure: cookieName.hasPrefix("__Host-"))
        return .redirect(to: WebDashboardConfig.loginPath, setCookie: cleared)
    }

    // MARK: - Provider OAuth

    private func authorizeURL(provider: WebProvider, creds: WebProviderCredentials, state: String) -> String {
        var comps: URLComponents
        var items = [
            URLQueryItem(name: "client_id", value: creds.clientID),
            URLQueryItem(name: "redirect_uri", value: config.redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "state", value: state)
        ]
        switch provider {
        case .discord:
            comps = URLComponents(string: "https://discord.com/oauth2/authorize")!
            items.append(URLQueryItem(name: "scope", value: "identify"))
            items.append(URLQueryItem(name: "prompt", value: "none"))
        case .twitch:
            comps = URLComponents(string: "https://id.twitch.tv/oauth2/authorize")!
            // No scopes needed: helix/users returns the caller's own record.
            items.append(URLQueryItem(name: "scope", value: ""))
        }
        comps.queryItems = items
        return comps.url!.absoluteString
    }

    private func tokenURL(for provider: WebProvider) -> URL {
        switch provider {
        case .discord: return URL(string: "https://discord.com/api/oauth2/token")!
        case .twitch:  return URL(string: "https://id.twitch.tv/oauth2/token")!
        }
    }

    private func exchangeCode(_ code: String, provider: WebProvider, creds: WebProviderCredentials) async -> String? {
        var req = URLRequest(url: tokenURL(for: provider))
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var body = URLComponents()
        body.queryItems = [
            URLQueryItem(name: "client_id", value: creds.clientID),
            URLQueryItem(name: "client_secret", value: creds.clientSecret),
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "redirect_uri", value: config.redirectURI)
        ]
        req.httpBody = body.percentEncodedQuery.map { Data($0.utf8) }
        do {
            let (data, resp) = try await urlSession.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
                let bodyString = String(data: data, encoding: .utf8) ?? "non-utf8"
                let errorMsg = "\(provider.rawValue) token exchange failed: status=\(status) body=\(bodyString)"
                webLogger.error("\(errorMsg, privacy: .public)")
                await audit?(errorMsg)
                return nil
            }
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return json?["access_token"] as? String
        } catch {
            let errorMsg = "\(provider.rawValue) token exchange error: \(error.localizedDescription)"
            webLogger.error("\(errorMsg, privacy: .public)")
            await audit?(errorMsg)
            return nil
        }
    }

    private func fetchDiscordUserId(accessToken: String) async -> String? {
        var req = URLRequest(url: URL(string: "https://discord.com/api/users/@me")!)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        return await getJSONString(req, key: "id")
    }

    private func fetchTwitchUser(accessToken: String, clientID: String) async -> (id: String, login: String)? {
        var req = URLRequest(url: URL(string: "https://api.twitch.tv/helix/users")!)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue(clientID, forHTTPHeaderField: "Client-Id")
        do {
            let (data, resp) = try await urlSession.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
                let bodyString = String(data: data, encoding: .utf8) ?? "non-utf8"
                let errorMsg = "Twitch fetch user failed: status=\(status) body=\(bodyString)"
                webLogger.error("\(errorMsg, privacy: .public)")
                await audit?(errorMsg)
                return nil
            }
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard let user = (json?["data"] as? [[String: Any]])?.first,
                  let id = user["id"] as? String else {
                let bodyString = String(data: data, encoding: .utf8) ?? "non-utf8"
                let errorMsg = "Twitch fetch user parsed invalid structure: body=\(bodyString)"
                webLogger.error("\(errorMsg, privacy: .public)")
                await audit?(errorMsg)
                return nil
            }
            guard let login = user["login"] as? String, !login.isEmpty, !id.isEmpty else { return nil }
            return (id, login)
        } catch {
            let errorMsg = "Twitch fetch user connection error: \(error.localizedDescription)"
            webLogger.error("\(errorMsg, privacy: .public)")
            await audit?(errorMsg)
            return nil
        }
    }

    private func getJSONString(_ req: URLRequest, key: String) async -> String? {
        do {
            let (data, resp) = try await urlSession.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
                let bodyString = String(data: data, encoding: .utf8) ?? "non-utf8"
                let errorMsg = "getJSONString failed: status=\(status) body=\(bodyString)"
                webLogger.error("\(errorMsg, privacy: .public)")
                await audit?(errorMsg)
                return nil
            }
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return json?[key] as? String
        } catch {
            let errorMsg = "getJSONString error: \(error.localizedDescription)"
            webLogger.error("\(errorMsg, privacy: .public)")
            await audit?(errorMsg)
            return nil
        }
    }

    private func isValidSnowflake(_ id: String) -> Bool {
        id.count >= 17 && id.count <= 19 && id.allSatisfy { $0.isNumber }
    }
}
