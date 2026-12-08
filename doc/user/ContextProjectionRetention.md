# Context projection: receipt retention

Long tool-heavy chats can accumulate a large immutable prefix of historical
receipts. Context projection offers three settlement representations: an exact
call/result, a bounded historical record, or omission of a redundant execution
record. The original conversation and persisted jobs are not modified.

## Choose a mode for a fresh conversation

```sh
export PROMPT_STRATEGY=context_projection,inbox
export TOOL_PROJECTION_RECEIPT_MODE=selective
export TOOL_PROJECTION_RECEIPT_BYTES=512
```

The equivalent Ruby options are `receipt_mode: 'selective', receipt_bytes: 512`.
The default mode is `legacy`, preserving the existing reconstruction behaviour
for saved conversations. Use `bounded` for an A/B comparison without any
receipt-free removal; `selective` adds conservative duplicate elimination.
Choose the mode and size before starting a conversation and keep them fixed
through reloads and resumed bouts. The existing replay contract in
[ContextProjection.md](ContextProjection.md) applies: ordinary `pt` cannot
identify the policy which generated a historical request. Changing policy on
an existing chat would reconstruct a counterfactual history and contaminate
retrospective calibration. Do not mix modes within an execution.

## Representation

- `legacy`: existing per-field character limits and existing notices.
- `bounded`: use a shared byte target for the entire labelled JSON receipt,
  including escaping. Preserve call/job identifiers, explicit outcome fields,
  concise arguments and purpose, and the complete result when small enough.
  Larger results are labelled as truncated. Do not keep the argument SHA-256
  in the prompt. Prefer exact pairs if the receipt would save fewer than eight
  estimated tokens. Native textual reasoning retains its original call owners;
  only the result body can be shortened. Signed/opaque protected packets and
  incomplete pairs remain untouched.
- `selective`: same as `bounded`, plus omit a complete matched pair only when
  an equivalent recorded execution already has a retained representative.
  This requires matching execution timestamps and full call/result envelopes;
  distinct call IDs also require the same durable job identity. A failure is
  never eligible. A distinct call ID mentioned elsewhere in the then-current
  canonical prefix is protected. Removal cannot invalidate retained reasoning
  ownership. An exact or receipt representative must be part of the current
  committed settlement or an already settled prefix.

The byte target is a **soft** limit, not a token or context guarantee. Small
results (up to the smaller of the target and 512 JSON-encoded bytes) are kept
complete. Mandatory identifiers and compact outcome/revision fields can also
exceed the budget. Long diagnostic values are explicitly excerpted. A long
job path is kept intact. This is intentional: losing an identifier or a small
scientific result can cost considerably more than a few extra prompt tokens.
The limit is independent of `TOOL_COMPACTION_MAX_CHARS`, which continues to
control legacy receipts and active oversized-result previewing. The default
new-mode limit is the smaller of that character setting and 512 bytes.

## Scheduling and diagnostics

The epoch scheduler, recovery targets, recent suffix, emergency path,
reasoning budget and retrospective calibration algorithm are unchanged. A
candidate builds a local representative index; only an accepted settlement
publishes it. Future messages cannot change a historical decision. The notice
is inserted once at the first changed position, not updated on every review.
No tool-name classifications, backend callbacks, additional LLM calls or
process-local learning state are required.

In new modes, `Context projection plan.retention` reports the mode, byte target
and cumulative committed counts: `exact`, `receipts`, `embedded_receipts`,
`removed`, `receipt_est` and `oversized_receipts` when nonzero. The per-event
`retention` hash reports the contribution of that settlement. `receipt_est`
is the standalone record estimate (including records embedded inside native
tool outputs), not the complete cost of the enclosing native packet. Counts
cover pairs evaluated in committed rounds; previously previewed or protected
protocol spans need not be represented in the counters. Inspect
`scheduler.settled_history_est` alongside these diagnostics.

Strict duplicate detection deliberately does not equate repeated arguments,
identical success acknowledgements, distinct job executions or simply old
results. There is no guarantee of bounded permanent context: a conversation
can have arbitrarily many unique observations. If the prefix eventually
becomes too large, use a smaller configured target in a **new** conversation
or split the investigation into bouts. A more lossy unique-result policy or
secondary compaction would require independent evaluation and is not included.
