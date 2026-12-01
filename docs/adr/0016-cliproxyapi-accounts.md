# Read CLIProxyAPI's Claude and Codex accounts from disk

Tinybar reads the Claude and Codex logins CLIProxyAPI keeps in `~/.cli-proxy-api` and includes them in
the Providers' Pools. ADR 0013 ruled out following CodexBar's private account layout. CLIProxyAPI's
auth files are also an undocumented format, but the default folder is a single known location and
each file declares its own login type. The read launches no process, prompts for no Keychain
access, and cannot cause a renewal. This is why discovery is automatic, alongside the extra login
folders from ADR 0010.

## Considered options

- **CLIProxyAPI's management API or a bridge.** The source fork used a bridge that needed a
  management secret and a running proxy. Local files work with the proxy stopped.
- **Opt-in discovery like claude-swap.** Running `cswap list` can renew idle logins. Reading
  CLIProxyAPI's files has no such side effect, so it follows the extra-folder default.
- **Read the proxy configuration.** Supporting `auth-dir` this way would require a YAML parser
  despite ADR 0002. The picker and agent prompt from ADR 0013 already let users supply that path.

## Consequences

- File shape changes fail closed. An unreadable file, including an unrecognized format, is counted in the Settings footer with
  no logging. A reread that still fails keeps the Account's last reading and marks it Stale.
- Tinybar sends access tokens only to the hosts the default logins use and leaves credentials
  unchanged (ADR 0001). An expired login stays Stale until CLIProxyAPI renews it or the user signs
  in again.
- Accounts count toward the Pool and Plan Value. Tinybar ingests token history from local client logs,
  which can include proxied requests Claude Code records in its session JSONL. It does not ingest
  CLIProxyAPI's own logs.
- Settings discovers a non-default `auth-dir` once the user or their agent adds the folder.
