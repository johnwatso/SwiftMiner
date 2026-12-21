"""Guard the Settings key inventory across all its extensions.

XCTest exercises the values. This check makes a new persisted setting require
an explicit backup and reset decision, even when no test sets it yet.
"""

import re
import unittest
from pathlib import Path


APP = Path(__file__).resolve().parents[2] / "Sources" / "SwiftMiner"
SETTINGS = "\n".join(path.read_text() for path in APP.glob("Settings*.swift"))
BACKUP = (APP / "Settings+Backup.swift").read_text()
KEYS = set(re.findall(r'Self\.(?:write|read)\("([\w]+)"', SETTINGS))
KEYS.update(re.findall(r'Self\.(?:write|read)Secret\(\.(\w+)', SETTINGS))
MIGRATIONS = {
    "appearanceTheme", "dropsFilterToggleAllMigrationApplied",
    "eventFiltersAuditDefaultApplied", "eventFiltersHeartbeatDefaultApplied",
    "eventFiltersUpdatesDefaultApplied",
}
# Activation, credentials, caches and installation-specific UI state never travel.
LOCAL = {
    "excludedGamesString", "priorityGamesString", "minimizeToMenuBar",
    "hasDismissedOnboarding", "lastSelectedGameId", "ruruStatusExposure",
    "twitchAvatarsData", "webDashboardAnnounced", "webDashboardEnabled",
    "webDashboardLocalPasswordHash", "webDashboardLocalSessionVersion",
    "webDashboardLocalUsername", "webDashboardSwiftBotHostname",
    "webDashboardTwitchClientID", "webDashboardTwitchClientSecret", "unusedStartupPair",
}
# Kept for decoding old files. Ordinary exports contain empty placeholders.
REDACTED = {"swiftBotHmacSecret", "swiftBotWebhookURL", "swiftMinerAPIKey", "twitchClientId"}


class SettingsCoverageTests(unittest.TestCase):
    def test_preferences_are_mapped_in_both_directions(self):
        export = BACKUP.split("let backup = SettingsBackup(", 1)[1].split("\n        )", 1)[0]
        exported = set(re.findall(r"^\s*(\w+):", export, re.MULTILINE)) - {"exportedAt"}
        imported = set(re.findall(r"\bbackup\.(\w+)", BACKUP)) - {"appearanceTheme"}
        self.assertEqual(exported, KEYS - LOCAL - MIGRATIONS)
        self.assertEqual(imported, exported)
        for key in REDACTED:
            self.assertIn(f"{key}: includeSecrets ? {key} : \"\"", export)

    def test_reset_covers_non_migration_keys(self):
        reset = SETTINGS.split("func resetToDefaults() {", 1)[1].split("\n    }", 1)[0]
        assigned = set(re.findall(r"^\s*(\w+) = ", reset, re.MULTILINE))
        # Session version is rotated by the credential setters.
        self.assertEqual(KEYS - MIGRATIONS - {"webDashboardLocalSessionVersion"} - assigned, set())
