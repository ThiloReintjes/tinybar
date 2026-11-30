# Read Cursor's encrypted app login with consent

Cursor.app can store its access token as `cursor-safe-storage:v1:` followed by an Electron Safe Storage envelope. This is the same app login Tinybar already reads under ADR 0001. ADR 0011 declined to add VS Code's encrypted login as a new Copilot source.

Tinybar reads the `Cursor Safe Storage` Keychain item (account `Cursor Key`, with `Cursor` as a legacy fallback) when the user turns Cursor on in Settings or chooses **Check now**. The CLI uses `--opted-in` for the same Settings consent. Tinybar caches the derived key or denial for each item in memory for the life of the process. After a denial, relaunch Tinybar to try again.

An automatic poll of an encrypted login without that consent shows the Keychain access hint. **Check now** alone authorizes the encrypted app login for that fetch. Turning Cursor on in Settings also authorizes the browser fallback in ADR 0005. Automatically detecting an app login is insufficient consent for the browser fallback, which may prompt for a browser's own Keychain item.

Tinybar takes a private snapshot of Cursor's database and WAL, if present, and retries once if either file changes during the copy. SQLite can recover the copy without touching Cursor's sidecars. Tinybar deletes the snapshot after reading and only uses the access token for the existing usage summary request.
