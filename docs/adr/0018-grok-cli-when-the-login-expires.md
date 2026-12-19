# Ask the Grok CLI once its login expires

This replaces the "Never renewing" decision in [ADR 0012](0012-grok-from-the-cli-login.md) for the default login. ADR 0012 left an expired Grok login Stale until `grok` ran again, on CodexBar's second-hand report that its tokens last about seven days. Checking a real `grok login` (CLI 1.0.112, SuperGrok plan, 2026-12-17) showed `create_time` 18:02 and `expires_at` 00:02: access tokens last **six hours** (seven days is likely the refresh token's lifetime). Anyone who doesn't run `grok` every few hours sees "Login expired" most of the day, including every morning overnight.

Direct API reads stay the main route. Only for the CLI's default login, and only once `expires_at` has passed, Tinybar starts `grok agent --no-leader stdio`, with its auto-updater off, with that login's `GROK_HOME` in an empty temporary directory, sends `initialize` and `_x.ai/billing` as an editor would, reads the same report plus `subscription_tier`, and closes its input. The CLI renews its own login as it starts, so for the next six hours the direct request works again. Extra login folders stay strictly read-only (SPEC §15), and an unexpired token that gets 401/403 from the API does not start the CLI.

If the CLI isn't found or gives no usable answer, the login stays expired and retries back off exponentially (15 minutes, doubling up to 6 hours) so a revoked login, a missing `grok` binary or an offline Mac doesn't spawn the CLI on every refresh. The backoff clears as soon as `auth.json` changes (tracked by a SHA-256 hash so no token is kept in memory) or a call succeeds and leaves the login renewed. An answer that leaves it expired backs off like a failure.

This is the route [ADR 0001](0001-read-only-credentials.md) already takes for Gemini (`agy -p /usage`) and the Codex fallback (`codex app-server`): the client is started and handles its own login, and Tinybar never sees the refresh token.

## Considered options

- **Renewing the login in Tinybar.** The CLI's source shows how: it takes a flock on `auth.json.lock`, reads `auth.json` again and adopts a token another process renewed, and only then spends the refresh token, so a process following the same steps can renew it safely. But the installed 1.0.112 also keeps an `auth.json.commit.lock` that the published source (2bdd1d6) doesn't have, so Tinybar can't know it follows all the steps. A slip spends the one-use refresh token and signs the user out.
- **`grok usage --json`.** It answers only through a running `grok` background service ("can't show your plan's usage here yet"), and doesn't renew the login without one.
- **Opt-in toggle in Settings.** Unnecessary extra UI when ADR 0001 already permits a short-lived official CLI fallback for Codex without a toggle, and running once per six-hour expiry avoids the 5-minute polling overhead ADR 0012 rejected.
- **Another app's Grok login**, such as T3 Code's Grok Build sign-in, which that app keeps fresh. Only people who use that app have one.

## Consequences

- Once the default login's `expires_at` passes, a check starts the CLI: about 2 seconds and one short-lived process on this Mac, measured with 1.0.112. As it starts, the CLI also makes its own requests (models, settings, announcements), as ADR 0012 saw.
- A revoked login, missing binary or offline machine retries with exponential backoff (15 minutes up to 6 hours), and resumes immediately once the user runs `grok` or `grok login`.
- Extra Grok login folders never start the CLI and stay strictly read-only.
- Once its input closes the CLI gets up to 3 seconds to exit cleanly so it can finish writing what it saves as it starts, before its process group is killed, after a failed call too, since a renewal can outlast it. The whole call is bounded at 30 seconds.
- The Grok CLI is looked for in `~/.grok/bin`, where its installer puts it, then in the usual CLI folders, Nix's included.
