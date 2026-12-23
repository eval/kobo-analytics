# Kobo Analytics for Grimmory (formerly Booklore)

Sync reading sessions from your Kobo e-reader to your [Grimmory](https://github.com/grimmory-tools/grimmory) instance.

## The Problem

Kobo tracks reading sessions in its `AnalyticsEvents` table, but this data gets **wiped every time the device syncs online**.  
This tool:

1. Installs a trigger to preserve the data
2. Extracts a reading session from each LeaveContent event (which records the time read)
3. Syncs them to Grimmory's `/api/v1/reading-sessions` endpoint

## Setup

```bash
./bin/setup
```

## First time setup

### 1. Analytics must be enabled on the Kobo

The `PrivacyPermissions` field in the user-table of the Kobo database (at `.kobo/KoboReader.sqlite`) must be populated — if it's empty, no reading events will be recorded.

It's a bit unclear what exactly causes the analytics tracking to not be enabled, but after several reset-setup-flows the following worked:

1. Visit https://www.kobo.com/ and _be sure to accept all cookies_  
2. Create an account  
  Be sure to pick the country where you'd want to buy content from. This can differ from the country the site detects.
1. Reset the Kobo  
  This starts the activation flow. It can be done by signing out (`More > Settings > Accounts`).  
  NOTE: notes and bookmarks are lost.
1. Activate  
  You'll be asked to connect wifi. Then you'll be shown a page with a QR-code and activation code.  
  Visit https://kobo.com/activate and fill out the activation code. This ties the device to the online account.
1. Connect your Kobo to your computer  
  Confirm connecting on the device.
1. Verify analytics are enabled  
  The following installs a trigger to prevent the `AnalyticsEvents` table from being cleared on sync, and verifies that analytics tracking is enabled on the device.
   ```bash
   rake kobo:setup
   ```

### 2. Config the api endpoint on the Kobo

This is how you receive your books from your Grimmory instance - it's not strictly necessary for syncing the analytics data.  
NOTE: Setting this doesn't prevent you from buying books from the official Kobo store (or using Kobo plus).

1. Grimmory: Grab your Kobo sync token  
  On your Grimmory instance: Visit `Settings > Devices`, ensure `Enable Kobo Sync` is enabled and copy the token.
1. Kobo: Set the api_endpoint  
  In `.kobo/Kobo/Kobo eReader.conf`, set `api_endpoint=https://grimmory-instance.org/api/kobo/<token>`.
    ```bash
    # macOS
    $EDITOR /Volumes/KOBOeReader/.kobo/Kobo/Kobo\ eReader.conf

    # Linux (common paths)
    $EDITOR /run/media/$USER/KOBOeReader/.kobo/Kobo/Kobo\ eReader.conf
    $EDITOR /media/$USER/KOBOeReader/.kobo/Kobo/Kobo\ eReader.conf
    ```

### 3. Configure Grimmory connection

```bash
rake grimmory:configure
```

Enter your Grimmory URL, username, and password. They are saved to the config file, see [Configuration](#configuration).

On Linux, if the Kobo mount path hasn't been configured yet, you'll be prompted to set it (or run `rake kobo:config_volume` beforehand).

### 4. Install automatic sync (recommended)

```bash
rake automation:install
```

This installs platform-specific automation that syncs when you mount your Kobo:
- **macOS**: launchd agent watching the mount point
- **Linux**: systemd user service bound to the mount unit (no sudo required)

You'll get a desktop notification when sync completes (macOS notification or `notify-send` on Linux).

## Usage

### Manual sync

```bash
rake sync:run
```

### Preview what will be synced

```bash
rake sync:preview
```

### Check sync statistics

```bash
rake sync:stats
```

## Automation

The automation watches for Kobo mount events — via launchd on macOS, or systemd mount unit binding on Linux.

```bash
rake automation:install    # Install auto-sync on mount
rake automation:uninstall  # Remove auto-sync
rake automation:status     # Check if automation is running
rake automation:logs       # View sync logs
```

When installed, the workflow is simply:
1. Plug in your Kobo
2. Reading sessions sync automatically
3. You get a notification when done

Every sync (manual or automatic) first checks that the `PreserveAnalyticsEvents` trigger is present on the Kobo and reinstalls it when a reset or firmware update removed it.

## Unknown Books & Instapaper Articles

Reading sessions for books not found in Grimmory (404) are handled with a fallback mechanism. This includes Instapaper articles synced to your Kobo, which generate reading events but aren't in your Grimmory library.

### Setup

1. Upload [`support/uncategorized-reading.epub`](support/uncategorized-reading.epub) to Grimmory and note its book ID
2. Run `rake grimmory:configure` and set the **Default book ID** to that ID

Sessions that would otherwise be lost now get assigned to this catch-all book. They're marked as fallback sessions internally.

### Replacing the catch-all book

If you need to delete and re-upload the catch-all book (e.g. to change the cover):

1. Delete the old book in Grimmory
2. Upload the new EPUB, note the new book ID
3. Run `rake grimmory:configure` and update the default book ID
4. Run `rake sync:reset_unknowns` to clear fallback sessions
5. Run `rake sync:run` to re-sync them to the new book

### Short sessions

Sessions shorter than `min_session_seconds` (default: 60) are filtered out in both `sync:preview` and `sync:run` to skip accidental book opens. Configure via `rake grimmory:configure`.

## Configuration

Settings live in a YAML file, separate from the sync state:

- macOS: `~/.kobo-analytics/config.yml`
- Linux: `~/.config/kobo-analytics/config.yml` (or `$XDG_CONFIG_HOME/kobo-analytics/config.yml`)

```yaml
grimmory:
  url: "https://grimmory.example.com"
  username: "reader"
  password: "s3cret"

kobo:
  # Where the Kobo gets mounted (Linux)
  volume: "/run/media/reader/KOBOeReader"

sync:
  # Shorter sessions are skipped (accidental opens)
  min_session_seconds: 60
  # Book that receives the sessions of books Grimmory does not know
  default_book_id: 96
```

`rake grimmory:configure` and `rake kobo:config_volume` write this file (readable by you only, as it holds the password), and `rake grimmory:config` shows what is in effect.

The file is loaded with [nero](https://github.com/eval/nero), so you can also edit it by hand and use its YAML-tags. To keep the password out of the file, let it come from the keyring of your OS (the Keychain on macOS, the Secret Service on Linux):

```yaml
grimmory:
  username: "reader"
  password: !secret/keyring [grimmory, reader]   # [service, account]
```

Store the password once (both commands ask for it):

```bash
# Linux (secret-tool is part of libsecret)
secret-tool store --label=Grimmory service grimmory account reader

# macOS
security add-generic-password -U -s grimmory -a reader -w
```

Only `rake sync:run` needs the password. The other tasks keep working when the entry is missing or the keyring is locked, and `rake grimmory:config` then shows `Password: (not set)`.

An environment variable works as well (`password: !env GRIMMORY_PASSWORD`), but mind that the automatic sync runs from launchd/systemd, which does not see the variables of your shell.

A file with tags is yours to maintain: the rake tasks will not rewrite it.

### Coming from kobo-sync

This project used to be called `kobo-sync` and kept settings and sync state together in one `state.db` (in `~/.kobo-sync`, or `~/.config/kobo-sync` on Linux). The first task you run copies the sync state to the new location and writes the settings to `config.yml`; the old folder is left as is and can be removed afterwards. Run `rake automation:install` again to replace the automation installed under the old name.

## How Reading Time Is Calculated

Each `LeaveContent` event is one reading session. The time read comes straight from that event's `SecondsRead` metric — it is **not** inferred from the wall-clock gap between opening and leaving a book.

A preceding `OpenContent` event is *optional enrichment* only: when present it supplies the exact start time, start progress and start location. Kobo frequently omits it (e.g. when you resume from standby instead of reopening the book), so it is not required. When there is no `OpenContent`:

- `startTime` is derived as `endTime - SecondsRead` (accurate to ~1s in practice, since Kobo's `IdleTime` is small)
- start progress/location mirror the end values, with a zero `progressDelta` (conservative — never falsely advances or completes a book)

This keeps those sessions and their reading time instead of discarding them; the only loss is a slightly approximate start time and no start-side progress for sessions Kobo didn't open cleanly.

## How Idempotency Works

- Local state stored in `~/.kobo-analytics/state.db` (macOS) or `~/.local/state/kobo-analytics/state.db` (Linux)
- Tracks which `LeaveContent` event IDs have been synced (one per session)
- Re-running `sync:run` only sends new sessions
- Use `sync:reset` to clear the sync state if needed

## All Tasks

```
rake kobo:check            # Check if Kobo is mounted
rake kobo:setup            # Set up Kobo for syncing (install trigger, check analytics)
rake kobo:config_volume    # Set Kobo mount path (Linux)
rake kobo:install_trigger  # Install trigger to preserve AnalyticsEvents data
rake kobo:remove_trigger   # Remove the PreserveAnalyticsEvents trigger
rake kobo:schema           # Show AnalyticsEvents table schema
rake kobo:triggers         # Show installed triggers

rake grimmory:configure    # Configure Grimmory API connection
rake grimmory:config       # Show current configuration

rake sync:preview          # Show reading sessions that would be synced (dry run)
rake sync:run              # Sync reading sessions to Grimmory
rake sync:stats            # Show sync statistics
rake sync:reset            # Reset sync state (mark all sessions as not synced)
rake sync:reset_unknowns   # Reset unknown/fallback sessions so they sync again

rake automation:install    # Install auto-sync (launchd on macOS, systemd on Linux)
rake automation:uninstall  # Uninstall automation
rake automation:status     # Check automation status
rake automation:logs       # Show automation logs
```

## Files

### macOS
```
~/.kobo-analytics/
├── config.yml                   # Settings (Grimmory credentials)
├── state.db                     # Sync state
├── sync.log                     # Sync logs
├── launchd.log                  # launchd agent output
└── kobo-analytics-on-mount.sh   # Installed sync script

~/Library/LaunchAgents/
└── com.kobo-analytics.plist     # launchd agent (when automation installed)
```

### Linux
```
~/.config/kobo-analytics/        # Or $XDG_CONFIG_HOME/kobo-analytics/
└── config.yml                   # Settings (Grimmory credentials, mount path)

~/.local/state/kobo-analytics/   # Or $XDG_STATE_HOME/kobo-analytics/
├── state.db                     # Sync state
├── sync.log                     # Sync logs
├── systemd.log                  # systemd service output
└── kobo-analytics-on-mount.sh   # Installed sync script

~/.config/systemd/user/          # Or $XDG_CONFIG_HOME/systemd/user/
├── kobo-analytics.service                       # systemd service (when automation installed)
└── <mount-unit>.wants/kobo-analytics.service    # WantedBy symlink
```

## Data Flow

```
Kobo AnalyticsEvents
    ↓
    LeaveContent event — the session of record
      (SecondsRead = time read, PagesTurned, end progress/location)
    OpenContent event — optional, adds exact start time/progress/location
    ↓
One reading session per LeaveContent
  (start derived from SecondsRead when no OpenContent precedes it)
    ↓
POST /api/v1/reading-sessions
    {
      bookId, bookType,
      startTime, endTime, durationSeconds,
      startProgress, endProgress, progressDelta,
      startLocation, endLocation
    }
```
