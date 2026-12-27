# qbittorrent-unraid-automation_plexcheck

An Unraid User Scripts launcher for [`qbittorrent-unraid-automation`](https://github.com/Brenex/qbittorrent-unraid-automation). It coordinates crash recovery, Plex active-stream detection, unregistered torrent pruning (`prune --apply --delete-files`), cache-aware Unraid Mover (`mover`), locking, and Healthchecks.io monitoring so maintenance runs cleanly without interrupting active Plex video streams.

## Features

- **Recovery-First Safety:** On normal runs, invokes `qbittorrent-unraid-automation.py mover --recover` *before* checking Plex so any pending recovery journal from an interrupted Mover run restores torrents even if Plex is busy.
- **Plex Video Session Check:** Queries Plex `/status/sessions` (with retries on transient network/HTTP errors), strictly validates the XML `MediaContainer` response, and skips pruning and Mover if any `<Video>` sessions are active (audio/photo sessions do not block). Fails closed if Plex cannot be reached or verified.
- **Unregistered Torrent Pruning Before Mover:** Once Plex is clear, runs `qbittorrent-unraid-automation.py prune --apply --delete-files` before launching Mover (so unregistered payloads are deleted instead of moved off cache). In `--dry-run` mode, runs read-only `prune` without `--apply` or `--delete-files`.
- **Unified Healthchecks.io Reporting:** Owns the full run lifecycle (`/start`, success, `/fail`, or `/log`) with a single `rid` run ID across recovery, Plex check, pruning, and Mover, streaming live console output while attaching a redacted 64 KB output tail (secrets and URLs stripped).
- **Concurrency Locking:** Uses a non-blocking `flock` lockfile (`/run/qbittorrent-unraid-automation.lock`) so overlapping wrapper invocations skip cleanly instead of failing.
- **Unraid Mover Status Helper:** Generates a temporary `--mover-status-command` helper that bridges both Unraid 7.3.2's silent `/usr/local/sbin/mover status` exit codes (`0` = running, `1` = idle) and text-based status responses to `qbt_mover.py`'s `0` (idle) / `1` (active) / `2` (unknown) interface.
- **Clean Signal Handling:** Catches `HUP`, `INT`, and `TERM`, forwards `SIGTERM` to the Python automation process so it can safely update its recovery journal, flushes captured output, and sends a failure report.

## Prerequisites

- Unraid host (or Linux with Bash 4.1+, `curl`, and `flock`).
- An installed [`qbittorrent-unraid-automation`](https://github.com/Brenex/qbittorrent-unraid-automation) project with its Python `.venv` and `.env` configured (default path: `/mnt/user/scripts/qbittorrent-unraid-automation`).
- Network/DNS reachability from the Unraid host to Plex Media Server (default: `http://plex:32400/status/sessions`).
- A Plex API token stored in `$PROJECT_DIR/.plex-token`.

## Setup

1. **Install `qbittorrent-unraid-automation`:**
   Set up the main repository at `/mnt/user/scripts/qbittorrent-unraid-automation` with its `.venv` and `.env` (`QB_HOST`, `QB_USER`, `QB_PASSWORD`, `TRACKER_REJECTIONS_JSON`, and optional `DISCORD_WEBHOOK_URL` / `HEALTHCHECKS_URL`).
   - `TRACKER_REJECTIONS_JSON` is **required** for normal runs because `prune --apply --delete-files` will fail if no rejection rules are configured.
2. **Create the Plex Token File:**
   Store your `X-Plex-Token` as a single nonempty line (no extra lines or carriage returns) in `$PROJECT_DIR/.plex-token`:
   ```bash
   (umask 077 && printf '%s\n' 'YOUR_PLEX_TOKEN' > /mnt/user/scripts/qbittorrent-unraid-automation/.plex-token)
   chmod 600 /mnt/user/scripts/qbittorrent-unraid-automation/.plex-token
   ```
   To find your token in Plex Web: open any media item -> `...` -> **Get Info** -> **View XML**, then copy the `X-Plex-Token` query parameter from the URL.
3. **Configure Healthchecks (Optional, Recommended):**
   Set `HEALTHCHECKS_URL` (or `WRAPPER_HEALTHCHECKS_URL` if you want a wrapper-specific ping URL separate from other jobs) in `$PROJECT_DIR/.env` or in the Unraid User Script environment.
   - By default, skipping Mover due to active Plex streams reports success to Healthchecks. Set `HEALTHCHECKS_SKIP_STATUS=fail` to alert on Plex skips instead.
4. **Install in Unraid User Scripts:**
   Place `qbittorrent-unraid-automation_plexcheck.sh` in your User Scripts directory (or paste it into a User Script), make it executable (`chmod +x`), and schedule it (default header comment: `0 3 * * 0,2,4`, i.e., 3:00 AM Sunday/Tuesday/Thursday).

## Configuration Overrides

All defaults match the standard Unraid deployment and can be overridden via environment variables without modifying the script:

| Variable | Default | Description |
| --- | --- | --- |
| `PROJECT_DIR` | `/mnt/user/scripts/qbittorrent-unraid-automation` | Path to the main `qbittorrent-unraid-automation` directory (uses `$PROJECT_DIR/.venv/bin/python3`). |
| `PLEX_URL` | `http://plex:32400/status/sessions` | Plex sessions XML endpoint. |
| `PLEX_TOKEN_FILE` | `$PROJECT_DIR/.plex-token` | File containing the single-line `X-Plex-Token`. |
| `LOCK_FILE` | `/run/qbittorrent-unraid-automation.lock` | Lockfile used to prevent overlapping wrapper runs. |
| `CACHE_MOUNT` | `/mnt/cache` | Pool mount passed as `--cache-mount`. |
| `USER_SHARE_MOUNT` | `/mnt/user` | Share mount passed as `--user-share-mount`. |
| `IGNORE_CACHE_FOLDERS` | `/mnt/cache/appdata,/mnt/cache/system,/mnt/cache/incomplete` | Comma-separated folders passed as `--ignore-cache-folders`. |
| `WRAPPER_HEALTHCHECKS_URL` | *(falls back to `HEALTHCHECKS_URL`)* | Healthchecks.io ping URL for the wrapper (checked in env first, then `$PROJECT_DIR/.env`). |
| `HEALTHCHECKS_URL` | *(read from `$PROJECT_DIR/.env`)* | Fallback Healthchecks.io ping URL. |
| `HEALTHCHECKS_SKIP_STATUS` | `success` | Healthchecks status (`success` or `fail`) when a normal run skips due to active Plex streams. |

## Usage

```bash
# Normal scheduled run: recover if needed -> check Plex -> prune --apply --delete-files -> run Mover
./qbittorrent-unraid-automation_plexcheck.sh

# Test Plex connectivity and active video stream count only (no lock, no prune, no Mover)
./qbittorrent-unraid-automation_plexcheck.sh --check-only

# Preview prune candidates and Mover plan after Plex check (read-only: no --apply, no Mover start)
./qbittorrent-unraid-automation_plexcheck.sh --dry-run

# Manually recover torrents from an interrupted Mover run (bypasses Plex check and prune)
./qbittorrent-unraid-automation_plexcheck.sh --recover
```

> **Note:** Unraid User Scripts passes one empty argument (`""`) when its argument field is blank; the wrapper treats `""` identically to no arguments.

### Mode Behavior & Healthchecks Endpoints

| Mode | Lock | `/start` Ping | Recovery | Plex Check | Prune | Mover | Final Healthchecks Endpoint |
| --- | --- | --- | --- | --- | --- | --- | --- |
| *(default)* `run` | Yes | Yes | Yes (before Plex) | Yes | `prune --apply --delete-files` | Yes (if 0 video streams) | `""` (success/skip), `/fail`, or `/log` (lock contention) |
| `--check-only` | No | No | No | Yes | No | No | `/log` |
| `--dry-run` | Yes | No | No | Yes | `prune` (read-only) | `--dry-run` | `/log` |
| `--recover` | Yes | Yes | Yes | No | No | No | `""` (success) or `/fail` |

### Exit Codes

- `0`: Completed successfully, or skipped due to active Plex streams (normal/`--dry-run`) or lock contention.
- `1`: Configuration, lock, Plex request/XML, or Mover/recovery error.
- `2`: Invalid CLI arguments.
- `10`: Active Plex video sessions detected (returned by `--check-only` only).
- `129` / `130` / `143`: Interrupted by `SIGHUP` / `SIGINT` / `SIGTERM`.

## How It Pairs with `qbittorrent-unraid-automation`

- **`prune` + `mover` sequence:** Because `qbittorrent-unraid-automation.py` treats `prune` and `mover` as separate subcommands, the wrapper invokes them sequentially on each clear run: first `mover --recover` (if needed), then `prune --apply --delete-files` (or read-only `prune` on `--dry-run`), and finally `mover`. If pruning fails, Mover is not started. Run standalone `audit` separately if desired.
- **Two-layer locking:** The wrapper holds `/run/qbittorrent-unraid-automation.lock` to gracefully skip duplicate wrapper runs, while Python holds `<state-dir>/run.lock` across `audit`, `prune`, and `mover`. Avoid scheduling standalone `audit` jobs at the exact same time as this launcher, or Python will fail with `"Another job holds the run lock."`
- **Healthchecks vs. Discord notifications:** The wrapper passes `HEALTHCHECKS_URL=""` and `--healthchecks-url ""` to every Python call so only the wrapper pings Healthchecks. Discord notifications (`DISCORD_WEBHOOK_URL` and `DISCORD_ATTACH_LOG` in `$PROJECT_DIR/.env`) remain handled by Python (producing separate `prune` and `mover` embeds when configured). When no recovery journal exists, Python's `mover --recover` exits quietly without sending Discord messages.
- **Path mapping assumption:** By default, no `--qb-path-map` flag is passed, assuming qBittorrent reports host paths under `/mnt/user/...` or `/mnt/cache/...`. If your qBittorrent container uses different internal mount paths (e.g., `/data`), add `--qb-path-map /data=/mnt/user/data` to `run_mover_automation`.

## Troubleshooting

- **`Error: Python interpreter is unavailable at ...`**: Verify `PROJECT_DIR` and recreate the virtual environment (`python3 -m venv .venv && .venv/bin/python -m pip install -r requirements.txt`).
- **`Error: Could not read the Plex token from ...` / `must contain a single nonempty line`**: Ensure `$PROJECT_DIR/.plex-token` exists, is readable, and contains only the token on one line.
- **`Plex request failed on attempt X/3 (curl ..., HTTP ...)`**:
  - Verify `PLEX_URL` resolves and is reachable from the Unraid host (Docker container names like `plex` require `/etc/hosts` or LAN DNS).
  - HTTP `401`/`403` fails immediately without retrying—recheck `.plex-token`.
  - Test manually:
    ```bash
    ./qbittorrent-unraid-automation_plexcheck.sh --check-only
    ```
- **`Mover status is unrecognized`**: Verify `/usr/local/sbin/mover status` exit code and output on your Unraid version or Mover Tuning plugin; the generated status helper exits `2` on unexpected output to fail safely.
- **`Configure TRACKER_REJECTIONS_JSON before applying pruning.`**: Set `TRACKER_REJECTIONS_JSON` in `$PROJECT_DIR/.env` with your tracker rejection rules (see the main repo's `.env.example` and `README.md`) before running in normal mode.
- **`Recovery did not complete. Stopping before a new Mover run.`**: Check whether Mover is still running on Unraid, review the Python logs under `$PROJECT_DIR/logs/`, and run `./qbittorrent-unraid-automation_plexcheck.sh --recover` once Mover is idle.
