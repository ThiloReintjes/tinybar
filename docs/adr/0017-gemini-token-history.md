# Count Gemini tokens from the Antigravity CLI's conversations

Gemini showed limits only. The Antigravity CLI (`agy`) keeps one SQLite database per
conversation in `~/.gemini/antigravity-cli/conversations/<id>.db`, and each holds the usage of
every model request. We read them for token history under the Gemini Provider and price each
model from its maker's models.dev table (`google`, `anthropic` or `openai`).

An app that runs agy for you keeps its own state folder: `agy --gemini-dir <dir> --app-data-dir
<name>` writes to `<dir>/<name>` with the same layout. Most of a user's agy use can be there. As
with other apps' logins (ADR 0013), Tinybar doesn't search for these: the user adds the state
folder under Other logins, and its `conversations` count beside the default ones. agy keeps no
login there that Tinybar reads, so the folder doesn't fit the table of login folders, whose
entries each make an Account. A second table lists CLIs whose logs alone can live elsewhere; the
picker and the agent prompt read both. Gemini's limits stay with the default login's report.

agy keeps these databases open in WAL mode, so each read is of a clone of the database and its
WAL, as for OpenCode. A conversation is rewritten in place as it grows. A read is skipped while
the database's and WAL's size and mtime are unchanged, and it starts at the first request that
hadn't finished last time.

## The format

It is undocumented protobuf in SQLite blobs. Field numbers come from decoding real databases.

- A `gen_metadata` row is one model request. Field 2 lists the steps it produced, field 1.19
  names the model, and field 1.4 holds the usage. The request itself is also there (fields 1.1
  and 1.2), up to tens of megabytes when a prompt carries video. SQLite's incremental blob reads
  let us skip it rather than load it.
- The request's first step is the model's reply. Its `steps.metadata` has the completion time
  (field 7) and a copy of the usage (field 9) in one write. In every request sampled that copy
  was byte for byte the same as the generation's. Reading the usage from the step, with the time
  that marks it finished, means a request still streaming is never counted early.
- Usage field 2 is input without cache reads, field 5 cache reads, and field 3 output.
  Output was thinking (9) plus text (10) in every sample, so it already includes reasoning. Fields
  1 and 6 are not token counts. Field 7 is the API's response id.
- `trajectory_metadata_blob` names the working directory, the same one
  `conversation_summaries.db` lists.

A request counts once per response id, on the local day its reply completed, which is when the
other CLIs date a response. The id keeps a copied conversation from counting twice, in one folder
or across two. A conversation
runs one request at a time, so one that never finished is passed over once a later one has.

## Subagents

Grok folded a child's usage into its parent's turn (ADR 0015). agy records usage per request, not
per turn, so a child's requests can only appear in its own conversation. On this machine nothing
uses subagents. `conversation_parents` is empty, every summary's `parent_conversation_id` is
empty, `root_cascade_id` equals the conversation in every request, and no step has a
subtrajectory. If a child's requests were ever copied into its parent, the response id would
still count them once.

## How it was verified

`Scripts/verify-agy.py` decodes copies of the real databases on its own, whole and with the
usage from the generation rather than the step, and compares every day and model with a
Tinybar store. On 540 conversations (3.2 GB, 1,335 requests with tokens) both counted the
same tokens for today, 7 days, 30 days and all time. With another app's state folder added
(25 more conversations, 2,472 requests), the default and added folders together matched again,
counted from both folders by the script.

## Consequences

- models.dev lists `gemini-4-neon` but not `gemini-3.8-flash-n`, which agy also uses. Its tokens
  show with no price, and totals carry a plus sign. Claude and GPT models served through
  Antigravity are priced from their maker's table (`anthropic` or `openai`) by exact model ID or
  dated base ID (ADR 0004).
- The prices cache moved to format 3, so a cache written before Gemini's prices is fetched again.
- A request whose reply never completes, interrupted or cut off by a crash, is not counted.
  In the rows seen, agy had recorded no tokens for one.
- agy's Gemini, like Grok and OpenCode Go, has no Activity. The Plans page leaves it out, as the
  usage report names no plan.
- Response ids are kept for good, like OpenCode's keys. Prompts and responses stay out of SQLite.
