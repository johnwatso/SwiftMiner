import Foundation
import SwiftMinerCore
import SwiftMinerService

extension NavigationModel {
    func webAccessRequests(database: SQLiteManager) -> WebAccessRequests {
        WebAccessRequests(
            available: { [weak self] id in
                guard let self, await database.twitchAccount(twitchId: id) == nil else { return false }
                return await MainActor.run {
                    let miners = self.minerManager.miners
                    return !miners.isEmpty && !miners.contains { $0.accountId == id }
                }
            },
            start: { [minerManager] in
                let auth = await MainActor.run {
                    TwitchAuthService(clientId: Settings.shared.resolvedSignInClientId, tokenStore: minerManager.tokenStore)
                }
                let flow = try await auth.initiateDeviceFlow()
                return WebAccessRequests.Device(code: flow.userCode, lifetime: TimeInterval(flow.expiresIn)) { validate in
                    try await auth.pollForToken(deviceCode: flow.deviceCode, interval: flow.interval,
                        validateSignIn: validate, saveSignIn: { try await minerManager.saveSignIn($0) })
                }
            },
            attach: { [weak self] account, discordID in
                guard let self else { throw CancellationError() }
                if let discordID {
                    let assignment = AdminAccountAssignment(twitchAccountId: account.id, discordId: discordID,
                        operatorIdentity: .web(discordId: discordID), activationUsername: account.username)
                    guard case .linked(let owner, _, _, _) = await self.adminLinkingService.assignAccount(
                        assignment, policy: .rejectIfOwned
                    ), owner == discordID else { throw CancellationError() }
                }
                try await MainActor.run {
                    try self.addAndStartAccount(account)
                    if let discordID { self.minerManager.setOwnerDiscordId(forAccountId: account.id, to: discordID) }
                }
                await self.adminLinkingService.upsertAccountIdentity(
                    twitchId: account.id, username: account.username, isOperator: false)
            }
        )
    }

    @discardableResult
    func addAndStartAccount(_ account: Account) throws -> String {
        // The engine must use the client ID that issued the token, which may come from Settings.
        minerManager.updateClientId(Settings.shared.resolvedClientId)
        let minerId = try minerManager.addAccount(account)
        Task {
            let settings = Settings.shared
            try? await minerManager.startMiner(
                minerId: minerId,
                priorityGames: settings.priorityGames(forAccountId: account.id),
                excludedGames: settings.excludedGames(forAccountId: account.id),
                strategy: settings.miningStrategy,
                enableBadgesEmotes: settings.enableBadgesEmotes,
                showClaimNotifications: settings.showClaimNotifications && settings.allowsOperatorNotifications(),
                avoidDuplicateStreams: settings.avoidDuplicateStreams,
                antiStallRecoveryEnabled: settings.antiStallRecoveryEnabled,
                prioritiseFollowedStreamers: settings.prioritiseFollowedStreamers,
                failoverStreamers: settings.gameFailoverStreamers
            )
        }
        return minerId
    }
}
