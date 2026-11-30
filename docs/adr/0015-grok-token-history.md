# Count Grok turns from the CLI's logs and use their reported costs

The local sessions considered in [ADR 0012](0012-grok-from-the-cli-login.md) now log
each finished turn's tokens by model and its cost in `costUsdTicks`. We read
`$GROK_HOME/sessions/<encoded cwd>/<session>/updates.jsonl` (`~/.grok/sessions` by
default). A path that won't fit in one directory name is in that folder's `.cwd`.

Use the reported cost, at 10¹⁰ ticks per USD. On the CLI the response names the
model that actually served the request. models.dev lacks the Build variants.
The source fork saw `grok-4.7-build-fast` cost twice the rate for `grok-4.7`, so even
the closest price by name can be wrong.

One prompt ID, completion time and model identify a record. With
`--fork-session`, Grok gives copied turns a new session ID and keeps their prompt
IDs and agent timestamps. An agent client can also reuse a prompt ID after
resuming, so the completion time matters.

A subagent has its own session. If its finish appears before the turn that
spawned it completes, the parent includes the child's usage. Count the child
in its own session and subtract its tokens and reported cost from that parent
turn. If the child is imported after its parent, ingestion adjusts the
parent when the child's usage arrives. A child that finishes after the parent
turn counts on its own.

## How it was tested, with no plan

The format is undocumented. The [Grok CLI source](https://github.com/xai-org/grok-build/tree/2bdd1d6)
gives the envelope and token rules. `Scripts/verify-grok.py` runs the signed
CLI 1.0.96 against a local Responses API mock with a throwaway home and login.
It records a foreground subagent, a resume, a fork, a background subagent and
a long working directory. The mock reports cached input, reasoning in output,
per-call cost, and a response model different from the one requested. An
independent count of the CLI logs and Tinybar's own SQLite ingest are compared
against the mock's tokens and the costs Grok recorded.

## Consequences

- The CLI's title generation and status lines produce no turn usage records.
- An incomplete turn, or one with an unreported or zero cost, can have tokens
  and no price. Daily totals carry the known cost and flag the unpriced part.
- T3 Code's session-based key can count a fork's copied turns again, and it can
  count a folded subagent in both sessions. Tinybar deduplicates both cases.
- Grok and OpenCode Go join Stats token totals. Only Claude Code and Codex
  supply Activity. Plans shows recent Grok and OpenCode Go tokens and cost.
- Grok keeps keys and the token and cost contributions needed to deduplicate
  history, consistent with the Claude and OpenCode exceptions in
  [ADR 0003](0003-daily-aggregates.md). Prompts and responses stay out of SQLite.
