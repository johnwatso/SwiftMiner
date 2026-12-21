# SwiftMiner technical debt remediation

## Executive summary

On 21 December 2026 the local development build was suitable for isolated testing. A signed upgrade and browser integration check remain before distribution. The highest-impact change is measurable. Removing 21 synthetic accounts used to leave all 21 engines alive. The same test now leaves none. Competing database connections can no longer redeem the same OAuth state. Backups preserve account rules without transferring credentials. Unknown dashboard identities lose access and signed Safari sessions coordinate across processes.

The comparison starts at `a5b6ee9` plus the original checkout's 37 modified files and 10 new files. All agents worked from copies of that snapshot. The changes are on `codex/technical-debt-remediation`. Engine 4.56 is `7a702f2` with changelog reference `74148ad`. DM changes are `f851880`. The register links to the isolated remediation commits. The original campaign, menu bar, dashboard and draft edits remain separate. Changes specific to the new creator fields and the alternate dashboard interactions stay with those edits. The measurements below describe the combined snapshot used during development. A clean checkout has fewer tests because it excludes the independent work. No push, publication, notarization or feed change took place.

## Before and after

| Area | Original snapshot | Integrated result |
|---|---|---|
| Build safety | Website deployment only. One Safari App Intents build warning. | Read-only validation workflow, generation check and separate compiler probe. No compiler warnings observed in the final app builds. Hosted runners still need a first run. |
| Debug XCTest | 1,448 cases, 1 opt-in skip, 0 failures | 1,494 cases, 1 opt-in skip, 0 failures |
| Release | Standalone app built. No baseline full Release suite measured. | Standalone app built. 1,482 XCTest cases, 1 opt-in skip, 0 failures. |
| Other tests | 6 Swift Testing cases in Debug and 62 Python tests | 6 Swift Testing cases per configuration and 68 Python tests |
| Lifecycle | 21 engines retained after 21 removals. Quit depended on a window. | 0 retained. App delegate requests bounded shutdown with persistence flushes. |
| Storage | Foreign keys ineffective. Read and delete could race. | Enforced per connection. Atomic consumption checks completion. Legacy orphan rows remain recoverable. |
| Restore | Lost account settings. Incomplete reset. | Round trips, nested validation, credential redaction and a key inventory check. |
| Dashboard | Unknown identity reached overview. Chunk decoder repeatedly scanned the body. | Default denial and shared account checks. Incremental framing. |
| Maintenance | Three unreferenced native views and stale ownership documentation. | Removed those views, documented current contracts and repaired standalone tool linking. Large files remain. |

## Findings and decisions

IDs 01–20 follow the report. IDs 21–22 split its unnumbered final section. The first pass prioritized reproducibility and regression fixtures, then data integrity, ownership and access, then performance and cleanup. A partial row identifies both the change and what remains. Severity rates the verified risk.

C is the Codex lead, L is Claude, and W, D and S are Codex agents for web, storage and settings. Review initials identify the agents who examined the area. Test names are searchable in `Tests/` and `scripts/tests/`.

| ID | Severity | Verification and proposed remedy | Owner | Result and remaining scope | Evidence and review | Ref |
|---|---|---|---|---|---|---|
| TD01 | High | Confirmed stored engine closures, navigation polling and observer ownership. Break cycles at registration and removal. | L | Fixed. Weak captures, explicit callback teardown, cancellation and observer cleanup. | MinerEngineLifecycleTests, NavigationModelBackgroundWorkTests, 21 removals. C/W reviewed. | 7a702f2, 9a85eba |
| TD02 | High | Confirmed foreign keys off, unchecked delete, nullable reads and deferred writes. Existing migration already reserved a writer. | D | Fixed critical paths. Set WAL, foreign keys and 5 s busy timeout, use immediate transactions, finish DELETE RETURNING before success, validate text and secure sidecars. No auto-created owners. | SQLiteIntegrityTests covers migration, orphans, nulls, rollback, contention, cascade, competing readers and commit failure. C/L reviewed. | 9dcc3d6 |
| TD03 | High | Confirmed omissions, incomplete reset and synchronous secret error presentation. Preserve missing fields and validate before applying. | S | Fixed. Classify keys, redact sensitive values and URLs, preserve active pairing, prevent import enabling disabled providers, defer the alert. Login switches default to true. | SettingsBackupTests and test_settings_coverage, including old files, malformed maps and locked endpoints. C/W/L reviewed. | c334fbf |
| TD04 | High | Confirmed no Swift or Python gate. Add independent validation. | C | Implemented locally. Pull requests and main run builds and tests. Scheduled/manual job probes the compiler separately. | b3fd181 builds, regeneration, YAML parse, Python and shell checks passed. Hosted verification open. | b3fd181 |
| TD05 | High | Compiler workaround intentional. Test removal separately. | C | Removal rejected. Optimized task results still corrupt without the flag. | SwiftConcurrencyOptimizerTests failed in the isolated experiment and passed under the shipping flags. | ef38a7a, b3fd181 |
| TD06 | High | Confirmed stale callback and empty campaign risks. Guard identity and require drops. | L/C | Partly fixed. Recheck after suspensions. Preserve supervisor liveness and retry opportunities. Same-engine event ordering is still asynchronous. | Replaced engine, completion, callback release and DM fixtures. C/W/L reviewed. | 7a702f2, f851880 |
| TD07 | Medium | Embedded frontend confirmed. Check actual markup and run scripts before pruning. | S/W | Partial. Removed unused helpers and selectors. The called game suggestion helper targeted an absent element. Restored the tested status class, skip unchanged parsing and defer the games fetch. Retain interpolated assets and active cascade. | test_dashboard_assets runs app and login scripts in Node with simulated DOM. Dashboard XCTest. C/W reviewed. | 00ce025 |
| TD08 | High | Confirmed repeated scans, overwritten headers and stale listener state. Retain incremental state and bound admission. | W | Fixed framing and listener paths. Preserve byte counts on HEAD, omit body framing for 204, validate header fields and reserve capacity before starting handlers. | WebDashboardSecurityTests, byte splits, repeated fields, deadline and loopback tests. C/L reviewed. | 9dab859 |
| TD09 | High | Confirmed process-local locking insufficient. Use shared storage for signed sessions. | C | Fixed. Separate lock and atomic nonce files. Missing storage fails closed and the caller reports couldNotStart. Keep Debug notifications and the narrower set of browser routes. | TwitchQueryHashStoreTests, two clients, nonce replay and test_safari_query_hash_extension. W/L reviewed. Signed Safari pending. | 2a0c344 |
| TD10 | Medium | Oversized files confirmed. Found a runtime hash failure followed by a stale bundled hash that skipped the inline query. | C/D | Partial. Repair fallback and extract shared request checks, admin mapping and campaign reconciliation. Defer large file moves. | TwitchCompatibilityContractTests and request-sequence fixtures. C reviewed. | 65b12e7, 9dcc3d6 |
| TD11 | High | Unknown principals, competing account policies, proxy and activation ownership gaps confirmed. Centralize checks. | W | Fixed access paths. Twitch and Discord operators can manage exclusions across accounts as they already could priorities. Ordinary users remain account-scoped. Shared IPv4 space is monitoring-only. Bound verifier cost and retain existing password records. | Role, owner, proxy, registration, password and unknown-session cases in WebDashboardSecurityTests and DiscordAPIRoutesTests. C/L reviewed dashboard access. | cbcf0cc |
| TD12 | Medium | Confirmed duplicated discovery, projection losses and repeated decoding. Request shape determines parse count. | D/C | Partial. Share indexed discovery while preserving different inventory error policies. Keep game IDs. Creator and subscription count projections depend on separate model edits. Reuse decoded responses in the API actor. Serialize cache writes off main. Initial read remains eager. | AggregatedCampaignDataServiceTests, BackgroundTaskOrderingTests, API and mining fixtures. C/L reviewed merge. | d89d136, e8ef0ca, 65b12e7 |
| TD13 | Medium | Hosted suite confirmed. Safari already has browser tests. Preserve network guard and shared mock isolation. | C | Separate target rejected under project constraints. Added deterministic fixtures and isolated homes. Retain serial host and existing timing tests. | NetworkGuardTests, Debug and Release suites. C reviewed. | a5b6ee9, b3fd181 |
| TD14 | High | Window-bound shutdown could miss quit. Move ownership to AppKit. | L | Fixed shutdown. Stop background work, flush around stopping miners and reply once with a 5 s bound. Mixed UI observation and timers deferred. | AppShutdownCoordinatorTests cover order, repeat calls and hung step. C/W reviewed. | 9a85eba |
| TD15 | High | Confirmed suppression after failed DM, preview metadata loss and missing outbox wakeup. | C/D | Fixed. Reserve per recipient while sending and start cooldown on success. Back off repeated failures. Wake after commit. Preserve existing linking payload until receiver compatibility is verified. | SwiftMinerDMEventServiceTests, admin linking, outbox and preview tests. L flagged retry volume. C corrected and tested it. | f851880, 9dcc3d6 |
| TD16 | Medium | Native target referenced marketing assets. Separate build inputs. | C | Fixed. Native SwiftBot icons copied byte-for-byte. Website keeps its originals. | Asset identity, project generation and built bundle inspection. C reviewed. | 8b0fe85 |
| TD17 | Medium | Some internal views unused. Several proposed deletions still have public, test or operational contracts. | C/W | Partial. Removed MinerHealthCard, MinerTableView, MinerOverviewView and unused helpers. Kept edited CampaignViews, public services and fallback publisher. Corrected publisher URL and linked the service tool's existing dependency. | Source, dynamic references, scripts, build phases, both tools and app builds. C reviewed. | 2880302, 8b0fe85 |
| TD18 | Low | Debug gates and visual styles coexist. No verified release regression. | C | Deferred style convergence. Keep previews, debug probes and operator protections. | Configuration and gated test comparison. C reviewed. | a5b6ee9 |
| TD19 | Medium | Confirmed subscription, multi-key store and task ownership issues. Differentiate credential read failure. | L/C | Partial. Serialize subscription and query store updates. Cancel tasks. Unreadable accounts no longer imply expired authorization. Preserve optional parsing and reconnect fallbacks pending individual tests. | Lifecycle, storage error and query store tests. C/L reviewed lifecycle. | 7a702f2, 9a85eba, 2a0c344 |
| TD20 | Medium | Confirmed version ambiguity, Tailwind omission, repeated migration work, stale extension and unnecessary processing. | C/D/W/S | Partial. Reject conflicting versions. Compile about styles with pinned tooling. Guard backfill, expire in-memory activation sessions, pre-encode scripts, escape apostrophes, honor reduced motion, align manifest and unregister finished hooks. | Python script, browser, SQLite and HTTP tests, CSS compilation and package inspection. C reviewed. | 36ea004, 18bef46, 00ce025, 2a0c344, cbcf0cc, 9dcc3d6 |
| TD21 | Low | Confirmed stale architecture, development and engine notes. Correct claims in place. | C | Updated ownership, credentials, watch signals, storage paths, engine history and validation commands. Directory reshuffle deferred. | Source and Git history review including 4.49. | 894954d, 74148ad, this document |
| TD22 | Low | Personal launch configuration is tracked. Generated outputs are local. | C | Cleanup rejected. Preserve the user's files. Remove only temporary worktrees and outputs from this exercise. | Git inventory and snapshot comparison. C reviewed. | a5b6ee9 |

## Follow-up to the independent review of 9fc2dd3

The diagnostic patch reproduced two blockers and five medium-severity findings. Codex integrated the isolated fixes below and reviewed them with the focused XCTest and dashboard fixtures. The original baseline and measurements remain below.

| ID | Severity | Fix | Regression coverage | Commits |
|---|---|---|---|---|
| R01 | High | Keep new watch tiers when inventory omits the campaign. Preserve known reward types by ID. | LiveChannelCampaignMergeTests checks the actual completion predicate after an award. | fdb8311 |
| R02 | High | Remember approved channels and explicit removals independently of watch definitions. | LiveChannelCampaignMergeTests covers partial responses and relaunch. | 2b958e0 |
| R03 | Medium | Keep paid tiers visible on the web and offline, separate from mining eligibility. | LiveChannelCampaignMergeTests checks badge settings, claims, cached feeds and account switches. | 81f93d9 |
| R04 | Medium | Resolve campaign links on an authorized miner that carries the campaign. Only send priority alerts for visible destinations. | WebDashboardSecurityTests and MinerActivitySnapshotTests cover missing, shared and filtered targets. | 37ba447, cee117a |
| R05 | Medium | Reject malformed global lists before changing live settings. | SettingsBackupTests checks the settings, manager and worker after each invalid field. | 705a945 |
| R06 | Medium | Refresh worker preferences when a temporary warning pause expires. | SettingsBackupTests checks explicit pruning and unattended expiry with an overlapping permanent mute. | 752c13b |
| R07 | Medium | Track pending notification saves per account across dialog reopenings. | test_dashboard_assets.py covers concurrent accounts, server confirmation and retry. | e6127fb |

A related inspection finding also affected automatic messages outside the retry service. Commit 693b2e5 checks the integration switch after activation and between recipients. SwiftMinerDMEventServiceTests exercises both paths using a recording transport.

## Follow-up to the independent review of 289d974

The nine tests from the diagnostic patch now run in the regular Xcode test target. The first eight cover the merge blocker and seven medium-severity findings. The ninth covers a related dashboard issue.

| Severity | Change | Regression test | Commit |
|---|---|---|---|
| High | Keep newly discovered TV watch tiers across repeated inventory gaps and relaunch. Use typed inventory when it returns. | `testAuditThirdRefreshKeepsNewWatchTier` | cb1d9ea |
| Medium | Keep approved channels when the restriction flag is absent and honor explicit removal. | `testAuditApprovedListWithoutFlag` | fb6e35f |
| Medium | Show subscription-only rewards in native reminders and warnings while keeping them out of watch eligibility. | `testAuditTVNativeSubscriptionReminder` | 3681d68 |
| Medium | Use current preferences when starting workers after an import during a restart. | `testAuditImportDuringOverviewRestart` | 1f0d9cc |
| Medium | Defer the account alert until a campaign has a confirmed link and visible rewards. Deliver it once. | `testAuditDetectionAfterConnectionConfirmation` | 1e6d51b |
| Medium | Allow a new account-link warning after a numeric mute expires, respecting permanent mutes. | `testAuditNumericMuteRearmsPreviouslyReportedGame` | 6065297 |
| Medium | Distinguish explicit in-game rewards from missing types when combining accounts. | `testAuditCreatorClassificationIsStableAcrossAccountOrder` | 089bcb3 |
| Medium | Link to the affected miner and keep Connect accessible on older links with an empty campaign list. | `testAuditLinkWarningDoesNotCoverConnectWithEmptyCampaignList` | 306987c |
| Low | Retry a campaign link when the target appears on a later dashboard refresh. | `testAuditRetryDeepLinkOnLaterProjection` | bc397df |

Older caches did not distinguish a missing reward type from an explicit in-game type. When an older record conflicts with a typed badge, SwiftMiner uses the badge until fresh inventory supplies explicit metadata.

## Validation and measurements

Xcode 27.0 (27A266a), XcodeGen 2.46.0, Apple silicon, active arm64 architecture, macOS 14 deployment target and Swift 6. Follow [DEVELOPMENT.md](DEVELOPMENT.md) to repeat the checks. The Debug run used an isolated test home and the existing hosted bundle. Release tests used testability, retained symbols, all static objects and a separate host without hardened runtime. The standalone Release build used its normal settings. No new targets or dependencies were added.

- Regression-first runs exposed 18 failing cases in the first batch. Separate fixtures also reproduced the stale bundled-query fallback and repeated DM failure. Each subsequently passed. The 12 Debug-only cases cover developer previews and synthetic miner state. Both configurations skipped the opt-in Twitch document test. The network guard remained active. Nonfatal App Intents XPC messages occurred in the test host.
- The isolated compiler experiment produced four zero task keys instead of 7, 31, 63 and 127, with incorrect payloads. The scheduled probe will report a failure on affected compilers. Retain the production flag until this test and repeated signed launches succeed on a replacement toolchain.
- Existing fixtures exercised priorities, exclusions, watch sessions, eligibility, failover, claims, community points, PubSub, account changes and restart persistence. Fixtures used synthetic accounts, mocked requests, temporary databases and loopback services. An initial baseline run reported an expired campaign cache. Subsequent validation isolated the test home and routed campaign cache tests to test storage. No live account tests ran.
- XcodeGen reproduced the integrated project. Debug and Release contain 1.47.1 (2026122118), the expected Sparkle URL and public key. The embedded Safari manifest matches 1.47.1. Local Release passed deep signature verification. The published **stable** ZIP for 1.47.1 (2026121909) separately passed length, Ed25519 signature and plist checks. Both feeds were left alone. The stable feed has no release-note link. The site builder and checker verified 101 pages. Tailwind 3.4.19 compiled to a temporary file with a browser data age warning. No generated website CSS was replaced.

| Local workload | Before | After | Interpretation |
|---|---:|---:|---|
| Weakly retained engines at 1 / 11 / 21 removals | 1 / 11 / 21 | 0 / 0 / 0 | The engine retention defect reproduced and cleared. |
| Test host physical footprint at those points | 43.19 / 43.74 / 44.06 MiB | 40.74 / 40.75 / 40.45 MiB | One run per version. Process footprint includes the host and allocator. |
| Five 128 KiB chunked uploads in 1 KiB segments | 64 ms | 2 ms | Framing only. No network latency included. |
| 100 SQLite OAuth insert and consume pairs | 104 ms | 25 ms | Includes temporary database open and close. |
| 20 merges of 200 cached and fresh campaigns | 17 ms | 22 ms | After samples 17–33 ms with concurrent builds. Inconclusive for the unchanged generic merge. No campaign speedup claimed. |
| Standalone Release executable | 39,821,088 bytes | 40,234,288 bytes | About 1.04% larger. |
| Installed app directory on disk | 45,204 KiB | 45,640 KiB | Local arm64 product, measured with du. |

Timing rows are medians of three Debug runs of `RemediationWorkloadTests` on each snapshot. The original snapshot used a temporary copy of the same tests. The lifecycle probe used a fresh synthetic account on each iteration, mocked offline revocation, a drained coordinator, weak references and a 250 ms settling interval at each sample. Footprint came from TASK_VM_INFO. Standalone launch, idle CPU, end-to-end HTTP latency and live campaign refresh were not measured. Test-host startup would confound those measurements.

## Contributions and review

- Codex led verification, integration, CI, version checks, DM delivery, Safari locking, response reuse, campaign cache ordering, cleanup and final validation. Codex web implemented HTTP and access controls and cross-reviewed lifecycle and settings. Codex storage handled SQLite and campaign reconciliation. Codex settings handled preference migration and dashboard script fixtures. Cross-review found portal redirection, nested map validation, legacy date and orphan handling issues before handoff.
- Claude independently audited lifetime and concurrency, implemented lifecycle, shutdown and regression fixtures, and reviewed selected integrated changes beyond that area. Its final review was partial. Xcode disproved the suspected compilation issue for isolated deinitializers at the configured target. The oldest runtime still needs a device check. The retry-volume concern produced an additional failing test and the bounded backoff fix.
- Gemini CLI could not authenticate. It contributed no review or code. The isolated Codex agents covered its assigned areas. GitHub-hosted CI has not run.

## Remaining work before distribution

1. Review the separate campaign, menu and dashboard changes before integrating them. Run the workflow on hosted runners. Verify signed launch, upgrade, menu-only quit, Sparkle relaunch and state persistence on macOS 14 and the current OS using a disposable profile. A hung operation can outlast the five-second quit limit. SQLite refuses to open files when it cannot restrict their permissions.
2. Exercise a signed Safari App Group session including interrupted updates, rejection, completion, replay and browser restart. Verify dashboard owner, non-owner and operator roles, exclusions, keyboard focus, narrow layouts and reduced motion in a real browser. Node fixtures do not verify rendered appearance.
3. Confirm SwiftBot's deduplication of stable event IDs and both linking payload shapes in a test environment. A timeout can hide successful remote delivery. Failed DMs require a later event. Do not merge wire formats without receiver evidence.
4. Repeat launch, idle, campaign and dashboard timings on a quiet machine. Profile same-engine callback ordering and log volume before changing delivery. A bounded stream could drop events and a snapshot-only completion filter could suppress retries.
5. Lower-priority work includes splitting large files along tested boundaries, equivalent bundled-resource loading in app and tool, CSS cascade and inline-style policy, password format migration, duplicated SQLite and signing helpers, remaining optional error handling, and a retention policy for historical OAuth rows. Keep the historical 1.46.8 verifier exception and pinned public key checks. The publisher owns feed links.

**Readiness** — suitable for local integration and signed QA. Hold distribution until the manual checks and clean hosted build are complete. This evaluation covers a development build. It confers no release authority.
