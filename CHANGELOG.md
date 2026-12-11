# Changelog

## Unreleased

Add approved release notes with `just version VERSION NOTES_FILE` before shipping.

## 1.1.0

First Developer ID signed, notarised release with in-app updates.

> **Upgrading from v0.0.x:** Because v1.1.0 moves from ad-hoc signing to Developer ID signing, macOS may require you to remove and re-grant Full Disk Access for BananaBlitz under **System Settings ▸ Privacy & Security ▸ Full Disk Access**.

Fixed
- "Blitz Now" from the menu bar could not be confirmed: the confirmation was a sheet on the popover, and the first click inside it closed the popover before the button fired. It also reappeared on the next open with Blitz Now as the default button. The confirmation is now its own non-restorable "Confirm Blitz" window that executes the exact plan previewed.
- Opening the popover re-armed the schedule timer every time, and waking from sleep pushed the next clean out by a full interval instead of preserving remaining time.
- Launch-at-login now arms the scheduler immediately without waiting for the popover to be opened, while respecting an intentionally empty target selection.
- Accepting the pre-selected level in setup with Continue left no targets enabled, so the first blitz cleaned nothing.
- "Run Self-Test…" and "Preview Next Clean…" could open with an empty report or overlap on rapid clicks.
- "Reset All Settings…" left the Settings window open behind setup and did not reset schedule or safety preferences.
- `Unlock` now verifies the path is still locked on disk before removing it, preventing stale UI state from touching a restored directory.
- "Delete Databases Only" now removes SQLite `-wal`, `-shm`, and `-journal` sidecars alongside `.db` files, and directory wipes continue past individual undeletable top-level items instead of aborting early.
- Cached target sizes were not refreshed after a clean; the "Next clean" countdown and "Cleaned … ago" status did not update while the popover stayed open.
- The permission step's explanation was truncated to one line; the per-target switch had no accessible name.

Added
- In-app updates via Sparkle (signed appcast published on GitHub Pages; automatic checks stay off until turned on in Settings ▸ Updates).
- Concurrent single-pass scanning, dry-run, and cleaning, batched background state persistence, and `@Observable` state tracking.
- An end-to-end UI test suite (`just ui-test`) that runs the real app against a throwaway home directory: setup, the menu bar, Settings, a real clean, the lock and unlock round trip, save panels, and light and dark screenshots of every surface.
