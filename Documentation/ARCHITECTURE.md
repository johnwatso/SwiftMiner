# SwiftMiner Architecture

SwiftMiner is a native macOS app built with SwiftUI on top of two static libraries. The app owns presentation, settings, account onboarding, update controls, and notifications. `SwiftMinerCore` owns Twitch authentication, campaign data, watch sessions, claiming, and multi-account mining state. `SwiftMinerService` owns the optional outward-facing surfaces: the embedded web dashboard and the Discord/SwiftBot integration.

For how the engine itself is put together, see [EngineArchitecture.md](EngineArchitecture.md); for what changed in it and when, [EngineChangelog.md](EngineChangelog.md).

## Runtime Shape

```text
MinerApp
  -> NavigationModel
     -> SQLiteManager
     -> MinerManager
        -> MinerEngine per account
           -> TwitchAuthService
           -> TwitchAPIClient
           -> DropsService
              -> CampaignService / InventoryService
           -> WatchSessionManager
              -> HLS checks / Spade fallback
              -> CommunityPointsService
           -> PubSubClient / DropEventsService
           -> ClaimService
```

## App Layer

The SwiftUI app is centered around three long-lived objects:

- `MinerApp` creates shared app state, configures windows and the menu bar extra, requests notification permission, and starts background update checks.
- `NavigationModel` opens the local SQLite database, loads saved accounts, wires service/admin integrations, and owns navigation state.
- `AppModel` coordinates user actions such as starting/stopping miners, refreshing progress, claiming drops, and applying settings.

Settings are stored through `Settings.shared`. The Twitch client ID resolves from `TWITCH_CLIENT_ID` when present, then app settings where supported, then the built-in Twitch Android client ID used by the reference miner.

The app delegate owns quit handling even when the main window has closed. It cancels background work and flushes buffered watch time before stopping services and miners, then drains health and campaign writes and flushes earnings again. AppKit gets one reply after completion or five seconds. The timeout bounds normal asynchronous waits and cannot rescue a blocked main thread.

## Multi-Account Mining

`MinerManager` is the main multi-account coordinator. It is `@MainActor` and keeps UI-facing miner state in `ManagedMiner` values while owning the underlying `MinerEngine` actors.

Each Twitch account gets its own `MinerEngine`, API client, auth service, drops service, watch session manager, PubSub client, and claim service. This keeps account state isolated while still allowing the UI to aggregate progress across accounts.

The manager also coordinates cross-account behavior such as:

- starting and stopping one miner or all miners. Launch, Start All and Overview
  restart each own a batch ID. Stop All invalidates that ID before stopping active
  workers so a later credential response or stagger timer cannot start another miner
- avoiding duplicate streams when possible
- applying priority and excluded game settings
- mapping engine `SessionStatus` values into user-facing `MinerStatus`
- maintaining per-account `AccountStateStore` data for the dashboard

## Service Layer

`SwiftMinerService` is a separate static library, depending on `SwiftMinerCore` but not on
the app target. It is disabled by default and only comes to life once the operator
configures it.

- `HTTPAPIServer` is the embedded server; `WebDashboardRoutes`, `WebDashboardConfig`, and
  the `WebDashboard*Assets` files serve the self-service dashboard, whose per-session
  security model is described in [SECURITY.md](../SECURITY.md).
- `SwiftBotConnectionService`, `SwiftMinerDMEventService`, and `DiscordAPIRoutes` carry
  the Discord integration. The DM payload SwiftMiner sends and what SwiftBot renders from
  it are specified in [SwiftBotDMContract.md](SwiftBotDMContract.md).
- `EventEmitterService` and `EventOutboxService` queue outbound events through the
  SQLite outbox. Direct event DMs use session deduplication and depend on a later
  event to retry a failed send. A recipient can retry once immediately. Consecutive
  failures impose a 30-second delay that doubles up to five minutes. Success starts
  the normal cooldown. There is no background retry queue for these DMs.
- `AdminLinkingService` and `SwiftMinerPortalLink` link a mined Twitch account to a
  Discord identity and build the deep links that DMs point at.

`main.swift` is excluded from the library and builds separately as the
`SwiftMinerServiceTool` command-line target.

## Persistence

The service database lives under `~/Library/Application Support/SwiftMiner/`. Campaign and inventory caches also use `~/Library/Application Support/com.swiftminer/`. Keep both locations when diagnosing a migration.

- `SQLiteManager` stores app/service data such as linked admin metadata and event outbox records.
- `TokenStore` abstracts account token persistence.
- Release uses the macOS Keychain through KeychainAccountStore. Debug uses the encrypted legacy file through KeychainTokenStore. Hosted tests default to memory.
- Account loading distinguishes pending, loading, ready and failed states. Concurrent
  callers share one read. Retry repeats account setup without reopening the database
  or registering duplicate observers.
- A sign-in applies Twitch login fields to the latest account inside the store actor
  or SQLite transaction. Reconnect requires an existing record. Only the local
  editing paths change the nickname, Discord owner or Host during a reconnect.
- Account management, sign-in and mining share a store. Disconnect removes credentials and the dashboard identity. The reward ledger retains historical claims by Twitch account ID so reconnecting restores dates and counts.
- If the initial outbox write fails, the app keeps the original notification envelope
  in memory and writes a fallback file named `miner.db.pending-events.json` next to
  the database. It contains the pending event payloads, which can include Discord and
  Twitch IDs. One retry loop backs off from one second to one minute. Startup replays
  the file after database migration. An insert or a matching idempotency key clears
  the pending entry. If both writes fail, only the in-memory retry survives.
- Webhook delivery requires a successful SQLite claim. A per-attempt identifier protects the final write, while the event ID stays stable across retries.
- `SQLiteTokenStore` exists for services that need token persistence through the local database.

### Storage and access boundaries

Each SQLite connection requests WAL, waits up to five seconds for contention and enables foreign keys before migration. Explicit write transactions use an immediate reservation. Historical orphan records are preserved. Creating a missing owner automatically could grant access. OAuth state is returned only after a single deletion completes successfully.

Ordinary backups omit Keychain values, tokens, credential-bearing URLs and webhook endpoints. Restoring older data preserves settings absent from the file where possible. Paired services keep their endpoints and host access remains an explicit local choice. The inventory in `scripts/tests/test_settings_coverage.py` requires new keys to be classified.

Signed Safari updates use a nonce file in the App Group, serialized with a separate advisory lock shared by the app and extension. A missing group fails closed. Ad hoc Debug builds retain the notification bridge. The content script permits only the operations for which it has a safe navigation route. Native validation has a broader list.

## Campaign Data

Campaign data starts with Twitch GraphQL/API responses and is normalized into SwiftMinerCore models.

- `TwitchAPIClient` performs GraphQL and Helix-style requests.
- `DropsService` exposes campaign, inventory, progress, and aggregate progress operations.
- Mining uses `CampaignService`. The UI uses `CampaignDataService` for cache and refresh policy. Both use the API actor's indexed discovery merge and account-specific reconciliation. Forced mining refreshes propagate inventory failures. UI refreshes may preserve cached progress without advancing inventory freshness.
- `AggregatedCampaignDataService` and `CampaignStore` support multi-account campaign aggregation.
- `PrimaryStateResolver` and `MinerGameState` convert raw campaign/account state into UI-friendly activity states.

## Watch And Claim Flow

The engine loop repeatedly refreshes campaign state, chooses a mineable campaign, chooses an eligible live channel, and starts a watch session.

Watch sessions are handled by `WatchSessionManager`. Before watching, it verifies playback access and fetches a broadcast ID where available. The primary heartbeat checks the HLS playlist and segments, with Spade as a fallback. `CommunityPointsService` handles automatic channel point claims.

Drop progress is updated from Twitch inventory/GraphQL polling and PubSub events. Completed drops are passed to `ClaimService`, and the engine rescans campaigns when claiming changes the current mineable target.

## Status Model

The core engine reports `SessionStatus` values:

- `idle`
- `authenticating`
- `fetchingCampaigns`
- `watching`
- `claiming`
- `waitingForStream`
- `paused`
- `stopped`
- `error`
- `idleNoEligibleCampaigns`
- `blockedAccountNotLinked`

The app maps these into `MinerManager.MinerStatus` and then into dashboard cards, table rows, menu bar state, and health indicators.
