# Tinybar — v1 Specification

A macOS menu bar app showing AI subscription limits, local token usage over time, and the Theoretical Cost of that usage. It is a lighter, from-scratch alternative to [CodexBar](https://github.com/steipete/CodexBar) (about 309k LOC, 87 providers), with no WebKit, read-only logins and a small scope.

Vocabulary: see [CONTEXT.md](./CONTEXT.md). Decisions: [docs/adr/](./docs/adr), above all [ADR 0001](./docs/adr/0001-read-only-credentials.md) (read-only credentials).

## 1. Goals and non-goals

**Goals**
- A one-command install that runs with zero configuration.
- Near-zero resource use (see §2).
- Accurate Limit Windows and Resets for Claude, Codex, Gemini, Cursor, OpenCode Go, Copilot and Grok, and Banked Resets for Claude and Codex.
- Daily token history and Theoretical Cost from local CLI logs.
- Publishable: MIT license, notarized, auto-updating.

**Non-goals (v1)**
- Providers other than Claude, Codex, Gemini, Cursor, OpenCode Go, Copilot and Grok. Kimi comes later.
- Token history for Cursor (no usable local logs; limits only).
- Refreshing tokens or writing to CLI credential files (ADR 0001).
- Token usage from web/desktop chat apps (no local logs).
- Historical pricing.
- More windows. Limits and usage live in the popover; the only window is Stats (§13).
- Widgets, CLI companion, config files.

## 2. Performance budget (acceptance criteria)

| Metric | Target |
|---|---|
| CPU when idle (popover closed, between polls) | 0% |
| Resident memory (RSS) | < 50 MB steady state |
| Timers | None faster than the 5-minute poll; no animation loops |
| Log parsing | Incremental only. Each file is read from a stored byte offset; a full rescan happens only on first launch or for a truncated/replaced file |

No WebViews, no embedded JS engines, and no long-lived child processes.

Known CodexBar pitfalls to avoid: full-corpus rescans (#2538), competing caches (#3769), Keychain prompt/rejection growth (#3300), runaway animation (#842), unexplained memory growth (#3323).

## 3. Platform and stack

- Swift, macOS 14+, universal binary (Apple Silicon is the priority for testing).
- AppKit `NSStatusItem` plus a SwiftUI popover (`NSPopover`). Charts use Swift Charts.
- Persistence uses the system SQLite (`libsqlite3`).
- Plain SwiftPM, no dependencies (ADR 0002). Updates go through Homebrew (ADR 0007).
- Launch at login via `SMAppService`, on by default.

## 4. Providers (v1)

For each Provider, the source order is inspired by CodexBar and everything is strictly read-only (ADR 0001).

### Claude
1. **CLI OAuth**: read the token from `~/.claude/.credentials.json` while it holds an unexpired one, else whichever of that file and the Keychain item `Claude Code-credentials` expires later (with `CLAUDE_CONFIG_DIR` set, the item named after that folder instead, as in §15, since Claude Code then never uses the plain one; the hash is of the folder as the variable spells it, NFC-normalized, so a trailing slash names another item) (on macOS Claude Code keeps its login in the Keychain, so the file may hold only MCP logins or an expired copy). When `CLAUDE_CONFIG_DIR` lists several folders, the account name and identity come from the folder whose login was chosen.
   → `GET https://api.anthropic.com/api/oauth/usage?cedar_ember=1`, with the same headers the official CLI sends. `cedar_ember=1` adds the Banked Resets ("Reset for free" grants), as claude.ai asks for them. The plan name comes from the subscription type the CLI stores with its token. An account it isn't open to answers 400 or 403; then the plain request is sent once. Grant ids are redemption handles and are never read; only grants that are not paused, have resets left and are inside their start and end count, once per reset left.
2. **Browser cookie fallback** (opt-in in Settings, ADR 0005): `sessionKey` from Chromium browsers or Firefox → `claude.ai/api/organizations/{id}/usage`. Safari is out (needs Full Disk Access).

Displayed: 5h session window, weekly window, model-specific weekly windows (e.g. Opus/Sonnet), extra usage spend if present, Banked Resets, and a Reset time for each.
Honor `Retry-After`; on HTTP 429 with no header, back off 5 minutes.

### Codex
1. **CLI OAuth**: read `~/.codex/auth.json` (respect `CODEX_HOME`).
   → `GET https://chatgpt.com/backend-api/wham/usage` for the 5h and weekly windows, Resets and credits.
   → `GET https://chatgpt.com/backend-api/wham/rate-limit-reset-credits` for Banked Resets (status and expiry). Display only; never redeem.
2. **CLI app-server fallback**: `codex -s read-only -a never app-server`, JSON-RPC `account/rateLimits/read`. The process is short-lived and terminated after the call.
3. **Browser cookie fallback** (opt-in): chatgpt.com session cookie → `/api/auth/session` access token → the `wham` endpoints. A session the browser has not refreshed (`error: RefreshAccessTokenError`) counts as expired.

Displayed: 5h window, weekly window, model-specific windows if present, credits, Banked Resets.

### Gemini
Google stopped serving Gemini CLI OAuth to individual, AI Pro and Ultra accounts in June 2026; those quotas now live in Antigravity.
1. **Antigravity CLI**: a short-lived `agy usage --json`, run in an empty temporary directory with logging off. It is the quota probe Antigravity added in 1.5.22: no model turn, no tokens. `agy` uses and refreshes its own login; Tinybar never reads Google tokens. When signed out it prints "Please sign in" on stderr and exits, which shows as an expired login; an older `agy` rejects the subcommand and asks to be updated.

Displayed: the "Gemini Models" 5h and weekly windows, plus Antigravity's "Claude and GPT models" 5h and weekly windows as model-specific windows. No plan name (the report has none). A bucket nobody has used yet reports a 1970 reset time; its window hasn't started, so it has no reset and no pace.
Enabled automatically when `agy` and `~/.gemini/antigravity-cli` exist. Token history from the CLI's conversation databases (§9, ADR 0017), priced from models.dev's `google` models.

### Cursor
1. **Cursor.app login**: `cursorAuth/accessToken` from a private snapshot of `~/Library/Application Support/Cursor/User/globalStorage/state.vscdb` and its WAL, when present. Tinybar retries the snapshot once if either file changes while copying. It sends the token as the `WorkosCursorSessionToken=<userID>::<token>` cookie and skips it within 60 s of expiry. For a `cursor-safe-storage:v1:` token, it reads the `Cursor Safe Storage` Keychain item only after Cursor is turned on in Settings or on a manual **Check now** (ADR 0014).
2. **Browser cookie**: `WorkosCursorSessionToken` for `cursor.com`. The browser fallback requires Cursor to be turned on in Settings (ADRs 0005 and 0014).
   → `GET https://cursor.com/api/usage-summary` (the dashboard's own call).

Displayed: the billing-cycle window (total plan usage), Auto and API-model windows as model-specific, on-demand spend as extra usage, reset at the cycle end.
Enabled automatically only when Cursor.app holds a login. No Limit Alerts (billing cycles are neither 5h nor weekly).

### OpenCode Go
Only the subscription: Zen's balance and Console budgets have no Limit Window (ADR 0009).
1. **OpenCode's login**: the selected `opencode` credential (a Console login) when it names a workspace, as OpenCode reads Go usage with it; else the selected `opencode-go` credential, else the Console login. From `opencode.db` in `$XDG_DATA_HOME/opencode` or `~/.local/share/opencode`, read-only, ordered as OpenCode does (`active DESC, time_created DESC, id DESC`). OpenCode 1.x keeps it in `auth.json` beside that database instead; a database with `session_v2` (2.x) never falls back to it. An expired login is not refreshed.
   → `GET https://opencode.ai/zen/go/v1/usage`, the request OpenCode's client makes, with `Authorization: Bearer` and, for a Console login, `x-opencode-org-id`. A login is sent only to opencode.ai or a Console on this Mac. A 403 with OpenCode's own error body means no Go subscription; the site's firewall answers 403 too, and is reported as an HTTP error.

Displayed: the 5-hour, weekly and monthly windows. A `rate-limited` window shows nothing left, whatever its share. No plan name (the report has none), and no model-specific windows: Go's limits are per model but it reports one share per window.
Enabled automatically only with an `opencode-go` credential, as a Console login may have no Go plan. No Limit Alerts for the monthly window.

### Copilot
1. **The Copilot CLI's current user**: `lastLoggedInUser` (`last_logged_in_user` before 1.x) from `config.json` in `$COPILOT_HOME` or `~/.copilot`. Its token comes from `copilotTokens`/`copilot_tokens` in that file, else `gh auth token --hostname <host> --user <login>` (with `--no-refresh` on a `gh` that has it, as newer ones renew tokens otherwise), else, only if the user turned Copilot on themselves, the `copilot-cli` Keychain item (account `host:login`), which makes macOS ask (ADR 0011).
2. **An editor plugin's login**: `oauth_token` from `apps.json`, then `hosts.json`, in `$XDG_CONFIG_HOME/github-copilot` or `~/.config/github-copilot`.
3. **`gh`'s active user**, on github.com or else the first `*.ghe.com` host it holds, only if the user turned Copilot on themselves.
   → `GET https://api.github.com/copilot_internal/user` (`api.<name>.ghe.com` for GitHub Enterprise Cloud) with `Authorization: Bearer`. A login is sent only to GitHub, `*.ghe.com` or this Mac.

Displayed: plan, and a monthly window for each finite quota: Premium (AI Credits under token billing), Chat and Completions, reset at `quota_reset_at`, else `quota_reset_date_utc`, `quota_reset_date` or `limited_user_reset_date`. Older Free accounts report `limited_user_quotas` out of `monthly_quotas`. On an unlimited plan, `credits_used` as "AI credits used". An ended subscription or an account with no plan says so.
Enabled automatically with a CLI user whose token is in its file or held by `gh`, or an editor plugin's login. No Limit Alerts for the monthly windows. No token history (ADR 0011).

### Grok
1. **The Grok CLI's login**: `auth.json` in `$GROK_HOME` or `~/.grok`, the entry `https://auth.x.ai::b1a00492-073a-47ea-816f-4c329264a828`, else `https://accounts.x.ai/sign-in`, whichever comes first with a `key`, as the token. No other entry is ever used. An API key and the old web logins (`auth_mode` `api_key`, `web_login`, `grok`) aren't logins here, as the CLI itself ignores the latter and the former bills elsewhere. A custom deployment is left to the CLI: `[auth]`, `[grok_com_config]` or `[endpoints]` in `config.toml`, `managed_config.toml` or `requirements.toml` there or in `/etc/grok`, or a variable that selects another account or server. A login past its `expires_at` is expired with no request sent, and only the CLI renews it (ADR 0012).
   → `GET https://cli-chat-proxy.grok.com/v1/billing?format=credits`, and `/v1/settings` for the plan's name, as the CLI does, with `Authorization: Bearer` and `X-XAI-Token-Auth: xai-grok-cli`. A login is sent only to that host or this Mac.
2. **The Grok CLI itself**, only for the default login once `expires_at` has passed: `grok agent --no-leader stdio` with `GROK_DISABLE_AUTOUPDATER=1` (`~/.grok/bin/grok`, else the usual CLI folders) with that login's `GROK_HOME`, in an empty temporary directory, JSON-RPC `initialize` then `_x.ai/billing`, which renews the CLI's login as it starts. Then its input is closed and it gets until a 30-second deadline to exit by itself, after a failed call too, before its process group is killed. The report is read as above, with the plan from `subscription_tier`. No usable answer leaves the login expired and backs off (15 minutes, doubling up to 6 hours), as does an answer that leaves the login expired, clearing as soon as `auth.json` changes (ADR 0018).

Displayed: plan (`subscription_tier_display`, or the CLI's `subscription_tier`), and one window, as Chat, Build and the rest are shares of one pool: `creditUsagePercent` over `currentPeriod`, else over `billingPeriodStart` and `billingPeriodEnd`. Weekly or Monthly from the period's type, else its length, and Credits for any other period. A left-out percentage is 0 within a whole `currentPeriod` typed weekly or monthly, since proto3 omits zeros. `onDemandUsed` out of `onDemandCap` (US cents) as "Extra usage" when either isn't zero. A team account that's turned away, a report with no percentage to read, and a period that has already ended say so.
Enabled automatically with a usable login. Limit Alerts for the weekly window only. Token history from the CLI's session updates (§9, ADR 0015).

### Detection and staleness
- On launch, a Provider is enabled automatically if its CLI credentials exist. It can be toggled in Settings.
- If a fetch fails (expired token, network, 401), the Account becomes **Stale**. It keeps its last values and says how to fix it: run `claude` once (or `codex`, `agy`, "open Cursor or sign in at cursor.com", or `opencode auth login`). If Cursor's encrypted login needs Keychain permission, its hint explains how to grant access.
- This section describes the default login. Other Accounts: §15.

Implementation note: endpoint shapes are undocumented. Verify request headers and response fields against CodexBar's sources (`Sources/CodexBarCore/Providers/{Claude,Codex}/`, `docs/codex.md`) before implementing.

## 5. Refresh policy

- A fixed 5-minute poll per enabled Provider.
- An extra refresh when the popover opens, throttled to at most once per 60 s per Provider.
- A manual refresh button (same throttle, except Cursor's first retry after the Keychain consent hint).
- Paused while the Mac sleeps or the screen is locked. On wake or unlock, refresh once.
- Per-Account backoff when the server asks for it (`Retry-After`, 429). A CLIProxyAPI Account’s wait also ends when its file’s `last_refresh` or modification time changes.
- Log ingestion runs on the same poll, and when the popover opens (cheap because it is incremental).

## 6. Menu bar

- A tiny ring glyph showing how much of the Pinned Limit is **left**, in that Provider's colour (Claude orange, Gemini its spark, Codex and Cursor monochrome): full at 100%, empty at 0%, with the percentage next to it (`◕ 77%`). Settings has "hide percentage", and "Show percentages as used", which counts the ring and every percentage and fill in the popover up from 0% as a window is used. Alerts and Auto still go by what's left. A coloured arc has a hairline edge in a slightly deeper shade of its colour (darker on a dark menu bar, lighter on a light one), so it stays visible on a menu bar tinted close to that colour.
- **Pinned Limit**: chosen by clicking any Limit Window on a Provider page, of the Provider's only Account or of one of several; clicking it again unpins it. Unpinned, the menu bar shows **Auto**: of every Pool's windows that aren't model-specific, the one whose Run-out Time comes first before its Reset, else the one with the least left (ties: the earlier Reset). A Pool of several Accounts has no Run-out Time (§15). A Pool counts as Stale when all its Accounts are, and Stale Pools count only when no other is known. A Pool with a window at 0% left can't be used until that window resets, so it counts only when every other Pool is used up too; then the menu bar shows the Pool usable again first, by the last of its used-up windows to reset. A pinned window that disappears falls back to Auto. Settings has "Show the limit closest to running out".
- If the Pinned Limit's Account is Stale, or every Account of its Pool, the glyph is dimmed.
- **Incidents**: while any enabled Provider has an Incident that disrupts it (not maintenance) and isn't quieted, the ring wears a status light at its top right, cut out of the ring: orange when degraded, red for an outage. The tooltip names it. No animation.

### Status pages
Read on every poll and popover refresh (same throttle), without credentials, only for enabled Providers:
- **Claude**: `status.claude.com/api/v2/summary.json` (statuspage.io). Counts the components `claude.ai`, `Claude API` and `Claude Code`; Console, Cowork and Government don't count.
- **Codex**: `status.openai.com/proxy/status.openai.com` (incident.io), counting the components of the "Codex" group; when any is affected, `status.openai.com/api/v2/summary.json` supplies the incident's title and id (the open incident naming Codex, else the first open one with an impact); without it, the page counts as unread.
- **Cursor**: `status.cursor.com/api/v2/summary.json`, all components.
- **OpenCode Go**: `status.opencode.ai/api/status`, its `go` service only: Zen's free models are often degraded, which says nothing about the subscription. A page reporting its own data as stale is no answer.
- **Copilot**: `www.githubstatus.com/api/v2/summary.json`, the components `Copilot` and `Copilot AI Model Providers`.
- **Grok**: `status.x.ai/api/status`, `grok.com` in the `grok` product only: Imagine, Voice and the mobile apps say nothing about coding, and the page lists nothing for the CLI. A status word it doesn't recognise is no answer.
- **Gemini**: none. Antigravity has no status page, and Google's Workspace feed (about 350 KB) covers the Gemini app instead.
An unresolved incident counts when it names a counted component, or names none and has an impact. Its severity is the worst status among counted components (degraded, partial outage, major outage), else its impact. Maintenance in progress counts as maintenance. A page that can't be read keeps its last answer.

## 7. Popover (344 × 540 pt, fixed; long pages scroll inside)

Two levels, one click apart. A tab bar at the top always shows Overview plus one tab per enabled
Provider (keys 0–7). With five or more on, a Provider page shows only its own name and the other tabs a dot, with the name on hover. The popover keeps one fixed size; pages sit side by side and slide into
view, so switching never resizes anything. Only the page in view is built, and the popover's views are released when it closes. Long pages scroll inside.

1. **Overview**:
   - One row per Provider: concentric rings (outer: longest account-wide window, inner: the next),
     name, plan, one window's % left and a line about it. The row answers "can I use it now?"
     before "how long will it last?": a used-up window comes first (with several used up, the one
     that resets last) with its reset countdown; else the earliest Run-out Time before a Reset, in
     orange; else the window with the least left and its reset countdown.
     Model-specific windows are left out. A Stale Provider shows "Login expired" (or the reason) in
     orange; otherwise an Incident that isn't quieted shows its status light and title in its colour, ahead of the
     Run-out Time. Clicking a row opens its page.
   - A Provider with several Accounts shows its Pool on the same row: "3 accounts" in place of the
     plan, how much the next Reset gives back ("Weekly · 6% back in 2d 7h"), and a bar under the
     text with one segment per Account, filled to the % left of its tightest window. The Active
     Account's segment is the brightest and a Stale Account's is dimmed. Pointing at a segment names
     the Account. No more rows, however many Accounts.
   - Usage for all Providers (Today, 7d, 30d): total tokens, Theoretical Cost, a daily chart stacked
     by Provider, and top models and Projects, each bar split by Provider.
   - Colours come from each logo: Claude orange, Codex monochrome (black or white), Gemini its
     four-colour spark (its green where a chart needs one colour, as its blue would match Grok's),
     Cursor grey, and OpenCode teal, Copilot purple and Grok blue (grok.com's accent), as their marks are monochrome too.
2. **Provider page**:
   - Large rings with the tightest % left, name and plan.
   - A banner per Incident: status light, title, severity and affected components, when it was
     last updated and on which status page. Clicking it opens the incident. Its ✕ quiets it: the
     banner shrinks in place to one line (light and title), and the Overview row and menu bar
     drop it. It's loud again if its severity rises, and forgotten once its page stops reporting
     it. Kept across launches.
   - A banner when Stale: what went wrong and what the user runs to fix it.
   - Every Limit Window: bar, % left, reset time and countdown, and its Run-out Time in orange if
     it comes before the Reset, else its Reserve as time ("2d 9h to spare") or "On pace", with the
     Reserve in % in the tooltip. A notch cut out of the bar marks where an even pace would be.
     Click to pin; the pinned one is marked.
   - Extras: credits, Banked Resets, extra usage or on-demand spend.
   - With several Accounts: the rings and % show the Pool, with "3 accounts" for the plan. In place
     of the Limit Windows, a list with a compact row per Account (small rings, name, plan, "in use" on
     the Active Account, its 5-hour and weekly % left, or "Login expired"). The Active Account starts
     open, and clicking another row opens its Limit Windows and Extras in place with a critically
     damped spring, or a cross-fade with Reduce Motion. One is open at a time. Each Limit Window pins
     as usual.
   - While `cswap` is installed and not turned on, one line under the Claude page's limits, "claude-swap
     is installed. Show its accounts", which turns it on. It goes away for good once used or dismissed.
   - That Provider's usage only: tokens, cost, chart, top models and Projects. Today is provisional.
     With several Accounts it covers all of them and says so.
3. **Footer**: last check time (or the update pill, §11), check now (⌘R), Stats (⌘S, §13), how Tinybar counts (⌘I), settings
   (⌘,), quit (⌘Q). "How Tinybar counts" is a page like Settings: where limits, tokens, API
   prices and Stats come from, what stays on the Mac, and how much of the last 30 days' tokens
   Activity was counted from when that is short of all.

**Settings** (replaces the page, back with Esc): two levels, so the first fits at a glance.
- **First level**: Subscriptions, a row per Provider with its state ("Off", its email, "3 accounts") opening its page; Other logins: Add folder… and Copy prompt for your agent, with any added folder that holds no login (§15); General: launch at login, notifications, hide percentage, show percentages as used, and Auto for the menu bar. The running version sits at the bottom, next to a Report a bug link that opens the GitHub bug form with the version and macOS filled in.
- **A subscription's page** slides in from the right, and Back or Esc returns to the first level: Show <Provider>, its Accounts with where each is read from (the default login, a folder found in the home folder with its toggle, an added folder with a remove button, “Read from CLIProxyAPI” with an Account toggle, other Copilot users, "Read accounts from claude-swap"), and for Claude and Codex the browser cookie fallback (off by default; enabling it may trigger a macOS Keychain prompt for the browser's storage key).
- A Provider is on by default only when its login is found; one turned on or off by hand stays that way.

### Run-out Time
- Pace = % used ÷ time since the window started (Reset minus duration). Run-out Time = now + % left ÷ pace.
- Only a Run-out Time before the Reset is shown as a time, and it warns (orange, and on the Overview).
  One after the Reset reads "Lasts until reset": a date past the Reset looks like a wrong Reset.
- Reserve = share of the window passed − % used, the same figure CodexBar shows. Next to the row's
  % left a percentage reads as a second, conflicting number, so the row shows it as time: Reserve ×
  the window's duration, "2d 9h to spare", how long the window could go unused and still be on an
  even pace. Under 3% it reads "On pace", so 1% steps don't flip it; more than the time until the
  Reset reads "Lasts until reset". The % stays in the tooltip, and in the CLI.
- The bar has a notch where an even pace would be by now (the share of the window passed), cut out
  of the bar rather than drawn on it. It follows "Show percentages as used": a fill past it is under
  pace when the bar shows what's left, and over pace when it shows what's used. It has the same
  conditions as a forecast.
- The window's own average needs no stored history and already includes the idle hours and nights
  that recur before the Reset.
- No forecast before 5% of the window has passed (1% steps make early readings noise), for an
  untouched or used-up window, without a reset time or duration, or while the Provider is Stale.

## 8. Limit Alerts

- Scope: the 5h and weekly Limit Windows of every enabled Account (not model-specific windows, and not Pools).
- Notify once when a window crosses **90%**, and once when it crosses **95%**.
- Notify on **Reset** only if that window crossed 90% before resetting.
- With several Accounts the notification names the Account: "Claude (work) Weekly: 10% left".
- De-duplicate per (Provider, Account, window, reset time), so a notification never repeats within one window cycle, including across app restarts. Switching the Active Account sends nothing by itself.
- Ask for notification permission once, on first launch.

## 9. Token history

### Sources
- **Claude**: `~/.claude/projects/**/*.jsonl`. Assistant messages with `usage` (input, output, cache creation, cache read), `model`, `timestamp`, `cwd`. De-duplicate by message id; the same response can appear several times, and the most complete copy wins.
- **Codex**: `~/.codex/sessions/**` (and archived sessions). Token counts are cumulative per session, so store deltas and handle forked sessions without double counting.
- **Every Account together**: the same logs of each extra login folder, added ones included, and of `cswap run` profiles (`~/.claude-swap-backup/sessions/*/projects`), where those folders exist, looked for on each ingest. These are read whether or not the Account is toggled on or claude-swap is turned on, because they are only local logs. Folders that resolve to the same place count once. Token history stays per Provider: after `cswap switch`, nothing in a log says which Account made a request. Tinybar reads token history from the local clients' logs. Those can include requests routed through CLIProxyAPI, for example when Claude Code records the response in its session JSONL. Tinybar does not ingest logs from CLIProxyAPI itself.

- **OpenCode**: `opencode.db`, as a copy of the database and its WAL (a clone on APFS). Finished `message` rows (1.x) and `session_message` rows (2.x, assistant and compaction) whose provider is `opencode-go`; everything else is left out (ADR 0009). `output` plus `reasoning` counts as output. Forks and the upgrade to 2.x copy rows under new ids, so a response is identified by its time, model and tokens. Each read starts 10 minutes before the newest row seen, never counted past now, and is skipped while the database and WAL are unchanged. No Activity.

- **Grok**: `$GROK_HOME/sessions/<encoded cwd>/<session>/updates.jsonl` (`~/.grok/sessions` by default). Percent-decode the working directory, or read the folder's `.cwd` for a long path. Count only complete `turn_completed` lines with usage, one record per reported model. Input excludes cache reads and writes, and output includes reasoning. The CLI's `costUsdTicks` gives USD at 10¹⁰ ticks per dollar. Cost is absent for incomplete usage or when any call's cost is unreported, including zero. A turn counts once per prompt ID, agent timestamp and model, even when a fork copies it under a new session ID. Count subagents in their own sessions and subtract their usage from a parent turn that folded it in (ADR 0015). No Activity.

- **Gemini**: the Antigravity CLI's `~/.gemini/antigravity-cli/conversations/<id>.db`, and the `conversations` of each added folder agy keeps its state in (§15), one SQLite database per conversation, read as a copy of the database and its WAL (a clone on APFS). Each `gen_metadata` row is one model request, a protobuf that lists the steps it produced and names the model. Its first step's `metadata` holds the completion time and the request's usage, written together: input without cache reads, cache reads, and output including thinking. A request counts once that step has completed, on the local day it completed, once per API response id, even when two folders hold the conversation. The working directory comes from `trajectory_metadata_blob`. A request's blob can hold its whole prompt (tens of MB with inline video), so only the fields needed are read from it. Each read starts at the first request that hadn't finished and is skipped while the database and WAL are unchanged (ADR 0017). No Activity.

Verify parsing against CodexBar's `Sources/CodexBarCore/Vendored/CostUsage/` for Claude and Codex,
and against real CLI files for Grok and the Antigravity CLI.

### Ingestion
- **First launch**: import all available logs once, in the background at low priority (`.utility`), with progress shown in the popover.
- **A log folder that appears** (§15) can hold a whole history, so it gets the same background import in a child process. Normal ingestion waits until that finishes, and until the next launch if it fails. The folders present when a store first reads this are the defaults, which it has already read.
- **Afterwards**: incremental. Store per file (path, inode, size, mtime, byte offset). Only read appended bytes. Re-read a file from zero if it was truncated or replaced.
- Stored daily totals survive the CLIs deleting old logs (Claude Code deletes after 30 days by default).

### Store (SQLite, `~/Library/Application Support/Tinybar/usage.sqlite`; ADR 0003)
- `daily_usage(day, provider, model, project, input, output, cache_write, cache_read)`, primary key (day, provider, model, project).
- `file_cursor(path, inode, size, mtime, offset)`.
- `claude_message(id, …, stats)`: the tokens and Activity counted per Claude message id, for de-duplication. Ids older than 90 days are pruned once a day; daily totals are kept.
- `grok_cursor`, `grok_record`, `grok_key`, `grok_child` hold Grok offsets, per-turn tokens and logged cost, deduplication keys, and subagent links. Keys are kept because a fork can copy a turn of any age.
- `opencode_message(key)`: the OpenCode responses already counted, kept for good as a fork can copy a message of any age.
- `gemini_cursor(path, inode, stamp, next)` and `gemini_response(key)`: per Antigravity conversation, the database's and WAL's size and mtime at the last read and the first request not finished then; and the response ids already counted, kept for good like OpenCode's.
- `daily_stat(day, provider, model, key, value)`: Activity counters (§13, ADR 0006), sums except `context.max`. Every counter is kept per model, including `hour.HH` (responses started in that hour) and `tokens.hour.HH` (their tokens), `cmd.*` (Shell Commands: `cmd.prog.<program>`, `cmd.git.<subcommand>` and habit counts) and `ext.added|removed|edits.<extension>`.
- `claude_event(id, day)`: Claude Prompts, edit results and Compactions already counted, pruned with message ids.
- `daily_long_context(day, provider, model, project, band, …tokens)`: the part of `daily_usage` from long requests, for Long-context Prices (§10).
- `limit_reading(provider, account, window, resets_at, duration, plan, used_bp, read_at, plan_changed)`: the highest share of each weekly Limit Window seen per Account, the newest 8 per Account and window (§14). `account` is the hash from §15, empty for readings from before Accounts.

### Day boundary
- Local calendar day, midnight to midnight, based on each record's timestamp in the current time zone.
- **Provisional Day**: today (and yesterday, until 01:00) is shown as provisional because logs can be written late. It is re-aggregated on each ingest; after that it is final.

### Project
- Walk up from the record's working directory to the nearest folder containing `.git`.
- A Worktree (`.git` file pointing into another repo) is attributed to its main repository.
- Projects are identified by repo root path and displayed by folder name.
- A deleted T3 Code worktree (`~/.t3/worktrees/<repo>/<id>`) or Codex worktree
  (`~/.codex/worktrees/<id>/<repo>`) is attributed to `<repo>` by name. Projects groups this usage
  with a live repository when exactly one repository in the summary has that name.
- A deleted worktree inside its main repository, such as a repo-local Claude Code worktree,
  resolves through the containing repository. T3 scratch folders have no Project.
- Otherwise, if the path no longer exists and has no containing repository, use its last path
  component.
- If no repository is found, file it under "No project".
- Cache path→project lookups in memory.

## 10. Theoretical Cost (ADR 0004)

- Prices (input, output, cache write, cache read per model) come from **models.dev**, fetched at most once per 24 h with a single unauthenticated GET. The last successful response is cached on disk.
- No bundled price table. If no prices have ever been fetched, or a model is not listed, show "—". Never guess from a similar model.
- Always use **current** prices, computed from stored token counts at display time.
- **Long-context Prices**: models.dev lists context tiers (`cost.tiers`, `type: "context"`; older entries `context_over_200k`). A request whose context (input + cache write + cache read) is over a tier's size is priced at that tier entirely. When read, each request over 100K is filed in one **Context Band**, the largest of 100K, 200K, 272K, 400K and 1M its context exceeds. At display time a band takes the highest tier at or below its size, so a tier at a band size is exact and one between bands applies from the next band up.
- **Grok** uses the cost logged by the CLI in place of models.dev rates. When some turns have no price, the total shows the known cost with a plus sign.
- The prices cache records its format; a cache from before tiers or Gemini's prices is used but fetched again at once.
- Theoretical Cost is not what the user paid; the UI labels it "API-equivalent".

## 11. Distribution

- Public GitHub repo `ThiloReintjes/tinybar`, MIT license.
- Pushing a `v*` tag publishes a GitHub Release with a zipped app and bumps the cask in the
  `ThiloReintjes/homebrew-tinybar` tap. `Scripts/install.sh` installs it and opens it.
- Releases are signed with Developer ID and notarized, so Gatekeeper opens them without asking.
  The release workflow stops if signing or notarization fails, after retrying Apple's ticket server, which sometimes drops the connection. CI and release runs that GitHub gave no runner are re-run, up to four tries, and any re-run uses `macos-15-intel`, which has the same Xcode as `macos-15`. Next: the official cask
  (`brew install --cask tinybar`).
- **Updates** (ADR 0007): every 6 hours, `GET api.github.com/repos/ThiloReintjes/tinybar/releases/latest`;
  an hour after a check that got no answer, right away when Tinybar's own version changes, and on
  Check now (⌘R) unless a check started in the last 5 minutes. One found with Check now isn't notified.
  A newer version replaces the footer's check time with "Update to x.y.z" and is notified once
  (with Limit Alerts' setting). Clicking it, for a Homebrew install: pull the tap, check the cask
  lists that version, `brew fetch` it ("Updating…"), then hand over to a script that waits for
  Tinybar to quit, runs `brew upgrade --cask thiloreintjes/tinybar/tinybar` and opens the app. On
  failure the old version reopens with "Update failed"; clicking that copies the command. Other installs open the release page.
- First run needs no configuration: auto-detect Providers, launch at login, request notification permission.

## 12. Later (explicitly deferred)

Kimi provider; token history for other CLIs; OpenCode usage routed to other subscriptions; Activity for OpenCode; a second Account for Cursor, Gemini, OpenCode Go, Copilot and Grok; token history for Copilot; Copilot budgets from github.com; Grok's shares per product, prepaid balance and reset coupons; token refresh (would need a new ADR); historical pricing; Activity for Gemini (its conversations are read for tokens only) and Cursor (no local logs).

## 13. Stats window

A separate window for numbers that are fun rather than actionable, built to be shared as a
screenshot. Tokens, cost and Streaks include every Provider with token history. Activity is counted
at ingest for Claude Code and Codex (ADR 0006). Commands, Languages and Tool Calls use those Activity
counters. Opened from the popover footer (⌘S), the window is built when opened and released when closed.
The window opens centered, remembers its position, and recenters saved positions outside the visible
screen. ⌘W closes it.

**Layout**: fixed 960 × 600 cards under a title bar row with the pages (Overview, Commands,
Models, Languages, Plans; ⌘1 to ⌘5, the last one remembered), the range (7 days, 30 days, All time) and
**Copy image**, which puts the current card on the clipboard at 2× in the current appearance. The
tabs aren't part of the card. Each card opens with the Tinybar mark, name and (but for the
overview) its page on the left and its date span on the right, and never shows project names. A
new page slides in from the side its tab sits on (a cross-fade with Reduce Motion).

- **Tokens** in full digits, coloured by each Provider's share (Claude orange, Codex ink, OpenCode teal, Grok blue and Gemini green), with
  Theoretical Cost, the share legend and a bar chart. 7 and 30 days have a bar per day; All time
  picks the bar so the chart stays readable: a day up to 92 days, a week (Monday to Sunday) up to
  78 weeks, then a month. A caption says which.
- **Agent Time**, also as full-time weeks of 40 hours (or full workdays of 8 hours below a week).
- **Tool Calls**, also per Prompt.
- **Lines added** by file edits (Claude Code's Edit, Write and MultiEdit results; Codex file
  changes and `apply_patch`), with lines removed. Files changed through shell commands aren't seen.
- **Prompts**, with model responses per Prompt.
- **When your agents work**: tokens by weekday and local hour, with the busiest slot.
- **Tool Calls by kind**: shell commands, web lookups, MCP tools, file reads, file edits, code
  searches, subagents; each bar split by Provider.
- **Models**: the top four by tokens, with average Output Speed and peak context. "All N" opens
  every model in the range, by Provider, in a popover.
- **Facts**: current and longest Streak, busiest day, share of input read from cache, Compactions
  (and tokens they summarized, Claude), biggest context, Projects and active days.

**Commands**: Shell Commands as one number split by Provider; the programs they run (share of
commands, split by Provider; git's subcommands on hover); and each model's habits, ranked: piped
into `head` or `tail`, `grep` rather than `rg`, programs written inline (Python solid, JavaScript
light), average command length, non-zero exits, `git status` per `git commit`.

**Models**: each model ranked by average Output Speed, responses per Prompt, Agent Time per
Prompt, responses that run tools in parallel, lines added per Prompt and peak context. Models from
Providers with token history alone show their token totals below the Activity charts.

**Languages**: lines added as one number split by Provider; Languages by lines added, each in a
fixed colour; what each model writes (its lines split by the six most written coloured
Languages, the rest grey); file edits, lines removed, lines per edit and the most written
Language.

A model shows up in a ranking once it has enough data in the range: 10 Prompts, 50 responses,
30 Shell Commands, 20 `grep` or `rg` commands, 5 commits, 50 lines, or 10 speed samples.

**Model filter**: clicking a model in the card or in the full list shows that model alone
everywhere except the model list; clicking it again or Escape goes back. A model from the full list
takes a fifth row kept free for it. The Streak then counts that model's days. Changing to a range
the model wasn't used in goes back to all models. The copied image shows the filter as it is. On the Commands and Languages pages the totals filter
the same way; every ranking keeps all models and lights the picked one's row instead (a picked
model with too little data for a ranking says so in its last row). On the Models page it only
lights rows.

**Nothing moves**: filtering or new data changes values, never positions. The token count is sized
to all models' total for the range, every section keeps its rows (empty ones included), and the
numbers and bars animate to their new values (not with Reduce Motion).

**Details on hover**: pointing at a piece of the card shows its figures and what it means, right
away, without moving anything else: a bar's tokens by Provider, cost, Prompts, Tool Calls, Agent
Time and lines; a heat map cell's tokens and responses, summed over the range's weekdays of that
name; a tool kind's split by Provider and its most used tool names; a model's tokens, share, cost,
responses, speed and how many responses it was timed over; the definitions of the headline numbers
and facts; the top Projects by name. The hovered bar, cell or tool row stays lit and the others
dim. The copied image has no hover state.

### What counts
- **Prompt**: a Claude Code user line that is typed text (not a tool result, `isMeta`, a compact
  summary, a sidechain or a notification) and is answered: the next main-thread response before
  another Prompt counts it, under that response's model. Codex: a user message outside subagent
  sessions, under the turn's model.
- **Model of other Activity**: a Claude response's own (tool calls, timing); an edit result's is the
  model that made the call; a Compaction's the latest response's. Codex: the turn's model. GPT
  models run inside Claude Code count under Codex, as their tokens do.
- **Tool Call**: Claude Code `tool_use` blocks, deduplicated by their id (MCP tools stored as
  `MCP`). Codex `item_completed` actions (command, file change, web search, MCP call), or in
  older versions the named tool calls. `exec`/`js` wrappers are not Tool Calls themselves.
- **Agent Time**: Claude: for each response, the time from the step's start (the Prompt, or the
  end of the previous response, so tool execution counts) to its last line; steps over 30 minutes
  are left out as waiting. Codex: each turn's `duration_ms`.
- **Output Speed**: output tokens ÷ (last line − request sent) for responses of 200+ output tokens
  taking 1 s to 10 min, summed per model; shown from 10 samples. The request is the last user
  line before a Claude response, or the last tool output or turn start before a Codex
  `token_usage_record`.
- **Shell Command**: a Claude Code `Bash` call's `command`; a Codex `CommandExecution` item's
  `command` (the script of `bash -lc`), or an older version's `shell` call. Split at `|`, `||`,
  `&&`, `;`, `&`, newlines, parentheses and backticks outside quotes, skipping heredoc bodies and
  comments; each part's program is its first word after variable assignments, redirections,
  keywords and wrappers (`sudo`, `env`, `timeout`, `time`, `nohup`), as a lowercased basename
  (`python3.12` is `python`). Shell builtins aren't programs; saved scripts (`.sh`, `.py`, …) are
  `script`. Each program counts once per command. Inline: `python -c`, `python -`, a heredoc fed
  to Python, `node|bun|deno -e|-p|--eval`. Exit: Claude results whose error starts "Exit code"
  (blocked or denied calls aren't failures); Codex `exit_code`. Older Codex versions don't log it.
- **Parallel**: a Claude response with more than one `tool_use`; a Codex `exec` or `js` script
  with `Promise.all` (Codex makes one call per response).
- **Language**: an edited file's extension (Claude Code's `filePath`; Codex change paths and patch
  headers), named for display. A Codex change to several files counts as one edit per file.
- **Compaction**: Claude `compact_boundary` lines (tokens summarized = before − after); Codex
  `ContextCompaction` items.
- **Context**: input + cache write + cache read of one response.
- Lines over 1 MB are skipped, as for tokens.

### Upgrades
A database from a version without Activity is backfilled once, in the history import's child
process: every log is re-read up to its saved offset for Activity only. Token totals and offsets
are untouched. Activity from logs no longer on disk (deleted, or archived by the CLI) can't be
recovered, so those sessions show tokens but no Activity; "How Tinybar counts" says how much of
each Provider's tokens the counted logs hold. Codex compresses older sessions to `.jsonl.zst`,
which Tinybar doesn't read.

0.2.0 kept Prompts, Tool Calls, lines, Agent Time and Compactions without their model. Its
counters are cleared once (schema 4) and recounted the same way, per model. 0.3.0 had no Shell
Commands, Languages or parallel counts; schema 5 clears and recounts once more.

Schema 10 adds the Grok history tables. On upgrade, the first import of the Grok sessions folder
runs in the child process.

Schema 8 adds `opencode_message`. A store from before it reads OpenCode's history once, in the child
process, before normal ingestion does.

Schema 7 adds `limit_reading`.

Schema 6 (0.5.0) adds Context Bands. Claude's come at once from the message ids kept for
de-duplication (90 days); Codex logs still on disk are re-read once, in the child process, up to
their saved offsets, for long requests only. Older days stay at base prices.

A backfill reads each file only up to the offset it had when the backfill was first armed, and
records each finished file, so an interrupted one resumes without counting anything twice while
normal ingestion carries on. Migrations run in one transaction. Before 0.5.1, GPT responses
logged by Claude Code were counted from the largest value of each field across their streamed
copies, which counted cached context twice; stored totals from those days are not rewritten, but
a message seen again is replaced by its complete copy.

## 14. Plans (ADR 0008)

A page of the Stats window, for Claude and Codex (Gemini's report names no plan, Cursor has no token logs, and OpenCode Go limits differ by model at the same price, ADR 0009). It turns
each weekly Limit Window into API dollars, then compares the models. The range picker doesn't apply
and hides.

- **Reading**: after each ingest, a fresh snapshot's weekly account-wide window updates its
  `limit_reading` row when its share rises, with the time of that reading. A Reset within an hour of
  the stored one is the same window. A plan change marks the window. Only Tinybar's own polls are
  read, so a user's history starts with this version.
- **A window's value**: Theoretical Cost from its start (Reset minus duration) up to now while it's
  open, or to its last reading once it's over, ÷ share used × 100. A day partly inside takes the
  share of its tokens from `tokens.hour.HH`, per model, assuming tokens fall evenly in an hour.
- **Full week**: the median of up to 8 windows on the current plan with at least 10% used and no
  plan change. Below 10%, 1% steps are too coarse. Nothing is shown before one window qualifies.
- **Per $1**: full week × 4.35 weeks ÷ the plan's list price in US dollars. Every window is assumed
  used in full; Banked Resets and other extra resets aren't counted. A plan with no known price
  drops this figure.
- **Several Accounts**: the logs can't be split between Accounts, so one column covers the Pool.
  Its value per 100% of an Account's week = Theoretical Cost ÷ the sum of the shares used × 100, over
  the time every Account has readings; a window partly inside counts by the part of its time inside,
  and an Account with no reading in a stretch counts as unused. Nothing is shown before every Account
  has a reading and the shares add up to 10%. Full week = that × the number of Accounts. Per $1 uses the sum of their list prices and
  needs every plan to be known; otherwise the column shows dollars, as for any unknown plan. Readings
  with an empty `account` are ignored. If an Account is used while Stale, its share goes unmeasured,
  so the figure reads high until it recovers.
- **Models**: a table bundled with the app holds each current model's Artificial Analysis
  Intelligence Index score, cost per Benchmark Task and minutes per Benchmark Task, at maximum
  effort, with the date it was copied. Tasks a week = full week ÷ cost per Benchmark Task, and tasks
  per $1 = per $1 ÷ the same cost; both assume the limit counts every model at its API price. Models
  are listed by score.
- **Best value**: the plan's model with the most tasks among those within 5 points of the highest
  score in the table, across Providers, so every plan meets one bar. A model within 10% of the most
  tasks ties, and the smarter one wins. With no model near the top, the plan's smartest. What the
  user runs doesn't count, so it can be a model they don't use.
- **Your use**: the last 7 days' Theoretical Cost, today included, as Usage's 7d shows it, and each
  model's share of it. A meter shows it against a full week. Going over can follow an early reset:
  the bar is then full, with a notch where a full week ends. It counts as over only when the two
  differ once rounded and the full week has no use without a known price.
- **Display**: a column per plan, then one comparison of every model. Each column has two large
  numbers, tasks per $1 on its best value and API usage per $1 (without a known price, tasks per week
  and a full week's dollars); the meter; and, under it, the last 7 days' dollars of a full week's, or
  over them. Below, the heading links to the index, with a plain list of each model's score and tasks
  per $1 beside a chart of one against the other, both in tasks per week if the plan of any model
  listed has no known price. The chart has score 20 to 60 up and tasks across on a log scale fitted to the models. Marks are circles for Claude and squares for Codex,
  filled when used in the last 7 days (5% or more) and outlined otherwise. Pointing at a row or a
  mark shows the full figures and dims the rest. Estimates keep two significant figures, and a +
  marks a figure with use that has no known price.
- **How this is worked out**: a button at the bottom opens the workings, the assumptions and the
  source in a popover. The copied image leaves it out.

## 15. Accounts (ADR 0010, ADR 0013, ADR 0016)

A Provider has one or more Accounts, and its own Limit Windows are their Pool. With one Account, everything works as it did before Accounts.

### Where Accounts come from
1. **The default login**: §4. This is the Active Account. It keeps being fetched directly, so it keeps its plan name, Banked Resets and fallbacks, whatever else is on.
2. **Extra login folders**: folders directly in the home directory named `.claude*`, `.codex*`, `.grok*` or `.copilot*` that hold a login, looked for on every check, because a GUI app can't see the shell's `CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `GROK_HOME` or `COPILOT_HOME`. Each has a toggle in Settings, on by default, and one found after launch can enable its Provider, unless the user turned that off. Strictly read-only, like the default login (ADR 0001).
   - **Claude**: `<folder>/.credentials.json` while it holds an unexpired login. Otherwise use the fresher login from the file or the Keychain item `Claude Code-credentials-<first 8 hex digits of the SHA-256 of the folder's path>`, read through `/usr/bin/security`. Presence is checked with an attribute-only lookup. Name and identity come from `oauthAccount` in `<folder>/.claude.json`. The fix for an expired login names the folder: run `CLAUDE_CONFIG_DIR=~/.claude_side claude` once.
   - **Codex**: `<folder>/auth.json`, with the email in its `id_token`. The fix: run `CODEX_HOME=~/.codex_alt codex` once.
   - **Grok**: `<folder>/auth.json`, read as the default login is (ADR 0012), without the CLI fallback, with the same custom-deployment checks. The fix: `GROK_HOME=~/.grok_work grok login`.
   - **Copilot**: `<folder>/config.json` names the Copilot CLI's user. Its token is the file's, or `gh`'s for the same user, or, for a folder the user added, the Keychain's, which may ask. An editor plugin's or `gh`'s other logins never stand in for a folder's. The fix: `COPILOT_HOME=~/.copilot_work copilot login`.
   - **OpenCode Go**: a data folder (`$XDG_DATA_HOME/opencode`) holding `opencode.db` or `auth.json`, read as the default one is (§4). The home folder names none of these, so they are only added. Limits only: token history stays with the default database.
   - **Added folders**: a login kept anywhere else (another tool's store, a `CODEX_HOME` in `~/.config`) is added by hand, never searched for: Tinybar doesn't depend on where other apps keep theirs. Settings → Other logins has **Add folder…**, a folder picker that turns down a folder with no login, and **Copy prompt for your agent**, a prompt for the user's coding agent to find such folders by checking only that the files exist, and add each with `defaults write <domain> addedLoginFolders -array-add <path>`. The prompt, the picker's check and the home-folder names all come from one table of CLIs; the prompt and picker also recognize CLIProxyAPI folders. The list is read afresh on every check, so a folder added from outside shows up on the next one. One folder can hold several CLIs' logins; `auth.json` is Codex's, Grok's and OpenCode's, so each CLI's own reading decides. Added folders are read like the others, Claude's and Codex's logs count (§9), and the fix for an expired login names the whole path. One without a login stays listed as such until removed.
   - **Log folders**: a second, smaller table lists CLIs whose logs, but no login Tinybar reads, can live elsewhere. Today that is the Antigravity CLI, which another app can point at its own state folder with `--gemini-dir` and `--app-data-dir`. An added folder holding `conversations/` and `conversation_summaries.db` or `installation_id` counts its conversations for Gemini tokens (§9) and is watched like the default one. It makes no Account: Gemini's limits stay with `agy usage --json`. The picker accepts such a folder, the prompt lists it from the same table, and Other logins lists it as counted for tokens.
3. **CLIProxyAPI**: `~/.cli-proxy-api` is checked automatically. A different `auth-dir` can be added under **Add folder…** or by the user's agent, and shows up under Other logins with a remove button. Each folder is checked on every poll and can also hold another CLI's login.
   - Reads regular `claude-*.json` and `codex-*.json` files up to 64 KiB. Each object must have the matching `type`, a header-safe `access_token`, an `email`, an ISO 8601 `expired` and Claude's `organization_uuid` or Codex's `account_id`. Optional fields are Boolean `disabled`, string `last_refresh` and Claude's string `organization_name`. A disabled login is skipped. Unknown fields are ignored.
   - Unreadable files, including unrecognized formats, are counted in the Provider's Settings footer. A previously read file gets one retry, and if it still fails, its Account keeps the last reading and becomes Stale until the file can be read or disappears. If the folder can't be listed, its known files are kept as unreadable.
   - Each Account has its own switch, on by default. A past `expired` makes the Account Stale without a usage request. The hint says to keep CLIProxyAPI running so it renews the login, or sign in again with `cliproxyapi -claude-login` or `cliproxyapi -codex-login`. For an added auth folder, the hint points to the config that uses it.
   - Tinybar reads the access token afresh for a usage request and sends it to the Provider's own usage endpoint. It never writes to the auth folder or contacts the proxy. The default auth folder wins over an added one for the same Account. A healthy duplicate from the default Provider login or another enabled CLI folder skips the proxy usage request. A change in the file's `last_refresh` or modification time clears that proxy login's backoff.
4. **Other Copilot users**: every user the Copilot CLI is signed in as (`loggedInUsers`), an editor plugin's login, and every user `gh` holds for github.com or a `*.ghe.com` host, other than the default login. The default login's rules apply: a token that takes a Keychain prompt, and `gh`'s users, only once the user turned Copilot on. A user with no Copilot plan is left out, as `gh` holds GitHub accounts used for other work. Shown in Settings with what holds it ("gh · github.com").
5. **claude-swap**: off by default, turned on in Settings, where its note says it may renew idle logins itself. Display only: Tinybar never switches accounts.
   - Runs exactly `cswap list --json` on the normal poll: no shell, no other arguments. Searches `~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`, `~/.bun/bin`, `~/.volta/bin`, `~/bin`, then Nix's profiles (`~/.nix-profile/bin`, `~/.local/state/nix/profile/bin`, `/etc/profiles/per-user/<user>/bin`, `/run/current-system/sw/bin`, `/nix/var/nix/profiles/default/bin`) in that order. Terminated after 30 s, and output over 256 KB is rejected.
   - Requires `schemaVersion` 1. Anything else, a failure or an error object keeps the last good reading and marks those Accounts Stale, says why in Settings, and never touches the default login.
   - Reads only `number`, `email`, `organizationUuid`, `organizationName`, `alias`, `active`, `disabled`, `usageStatus`, `usage` (`fiveHour`, `sevenDay`, `scoped`, `spend`), `lastGoodUsage` and their fetch times. A reading is dated by its own fetch time, not by when `cswap` ran. Raw output is never logged or kept.
   - The row marked `active` is the default login when their emails match; the default login's data wins and the row adds only its alias. During a switch they can briefly disagree, until the next check.
   - Accounts read this way show no plan name and no Banked Resets.

The browser fallback's numbers (§4) aren't filed under the CLI's login, since that browser may be signed in as someone else: the default login then counts as having no readable email.

Cursor and Gemini have only the default login: Cursor keeps one per app, and Gemini's limits come from the Antigravity CLI's own report for its default login. An added Antigravity state folder counts only for tokens.

### Identity and names
- An Account's identity is its email and organization, lowercased, and pins, alert state and `limit_reading` store only a SHA-256 hash of them. (Log paths in `file_cursor` can still name one: claude-swap names its `cswap run` profiles after the account.) An Account with no readable email uses a hash of its folder's path. The same identity found twice is one Account; the default login wins, then a folder, then CLIProxyAPI, then claude-swap. A fresh CLIProxyAPI reading can fill in for a stale reading of the same Account from the default login or a CLI folder.
- An Account is shown by its claude-swap alias, else its email. Two with the same email add the organization name.

### Which Accounts count
- API-key accounts are left out entirely: they have no limits.
- An Account toggled off in Settings leaves the Pool and Limit Alerts, and its logs still count (§9).
- An Account marked `disabled` in claude-swap stays in: that only skips it for rotation.

### The Pool
- A Pool's window is the plain average of each Account's window of that kind (5-hour, weekly), over the Accounts reporting it. Model-specific windows stay on their Account.
- An Account with no weekly quota left counts as 0% in the 5-hour window too, because it can't be used.
- A Stale Account counts at its last known values. Once one of its windows' known Reset has passed, that window counts as full. If the Account was used elsewhere in the meantime, the Pool reads high until its next good reading.
- The Pool's next Reset is the soonest among its Accounts that gives anything back, and gives back those Accounts' used shares ÷ the number of Accounts. A 5-hour window blocked by a used-up week comes back as its week and 5 hours allow.
- Accounts are listed soonest next Reset first, and keep that order in the bar and on the Provider page.
- A Pool of several Accounts has no Run-out Time, because its windows don't start or end together. Each Account keeps its own on the Provider page.
- A pin `claude/weekly` means the Pool's window, and `claude@<hash>/weekly` one Account's. An Account that goes away falls back to Auto.
