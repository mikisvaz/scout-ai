# Context projection

Enable the strategy and give it the context allocated to the running model. Use it as the final substantial, reproducible history transformation. The optional inbox appends transient messages after projection; see the replay limitations below.

```sh
export PROMPT_STRATEGY=context_projection,inbox
export TOOL_CONTEXT_TOKENS=100000
```

The Ruby entry point is `Chat.context_projection(messages, context_tokens: 100_000)`. The prompt dispatcher supports the same endpoint option prefix as the epoch strategy, for example `tool_compactation_context_tokens: 100000`. The built-in strategy list selects context projection followed by the inbox.

## What survives a rewrite

The projector reads the canonical transcript and returns a Scout chat for inference. It works forward through complete inference rounds, protects a contiguous suffix and settles older rounds in chronological order. Each committed replacement stays at its original place on subsequent requests with the same transcript and policy. A saved chat can reconstruct the frontier without a sidecar or shared process state.

Every matched call retains its original response, a labelled excerpt or a receipt. A receipt records the tool, call identifier, argument digest and available result identifiers, revisions, errors and recovery paths. It describes the response the tool actually returned. Data-bearing receipts use a user message or the original tool channel. A static system notice marks the first settled block. Visible dialogue stays in order. Missing and ambiguous protocol entries stay intact.

The working set uses the larger of two suffixes, one measured in complete rounds and the other in estimated tokens. Scout replay annotations, canonical meta boundaries and overlapping calls identify parallel batches. For direct calls on unannotated arrays, overlapping calls still form a group. Sequential call/result pairs need meta or replay ownership to identify a shared inference.

Older deliberation has its own age budget, initially one fifth of usable history. Textual replay can retain its original reasoning and call owners while a result body becomes a receipt. Signed or opaque packets remain whole until settled as a unit. Under hard pressure, older deliberation can be relaxed in a single settlement outside the ordinary protected suffix. While the history still fits, a rewrite must meet the minimum gain. On overflow, the strategy first tries to recover meaningful headroom outside the protected suffix; it may shorten a large active tool result or settle earlier rounds inside the soft working set if needed to fit. The latest opaque replay packet stays intact. If fixed dialogue, active replay and accumulated receipts exceed capacity, projection raises an error with the estimated requirement.

## Deterministic epochs and physical capacity

For windows of at least 100,000 tokens, the default scheduler now reviews history every 20 completed inference groups. Smaller windows retain the previous adaptive scheduler by default. An explicit `epoch_rounds` option (or `TOOL_PROJECTION_EPOCH_ROUNDS`) selects the interval. Use `epoch_rounds: 0` to reproduce the previous adaptive policy, including its hard input target semantics.

For example, to simulate a 131,072-token context on a larger provider that reports prefix-cache usage:

```sh
export PROMPT_STRATEGY=context_projection,inbox
export TOOL_CONTEXT_TOKENS=131072
export TOOL_INPUT_TARGET=95000
export TOOL_PROJECTION_EPOCH_ROUNDS=20
export TOOL_OUTPUT_RESERVE=8192
export TOOL_PROJECTION_CALIBRATION_WINDOW=4
export SCOUT_CONTEXT_PROJECTION_DIAGNOSTICS=1
```

In epoch mode `context_tokens` is the hard **estimated** input-plus-output window, including all reserves. `input_target` is a soft preferred **total input** size (including tools and request overhead), defaulting to 80% of the window, and is not a second capacity ceiling. For comparison with the older scheduler keep the same explicit physical window, operational target, provider and receipt size, but note that the old scheduler interpreted its input target as a hard cap. Use a fresh chat for each policy. Generation reserve is not itself a provider output-length setting; set the endpoint's generation limit appropriately too.

At ordinary epoch boundaries the scheduler estimates the next interval's growth from the mean estimated cost of up to 24 preceding inference groups, multiplied by the epoch duration and 1.10. It attempts recovery to the lower of (a) the soft operational history target minus half the forecast interval growth and (b) the calibrated physical history capacity minus the entire forecast growth. This aims to keep the middle of the epoch near the operational target and the end below capacity. An ordinary review can skip a rewrite if unnecessary or insufficiently productive. If waiting an entire interval is predicted to exceed capacity, the review attempts at least the minimum useful gain; a smaller gain is accepted only if it can buy the full estimated interval. The minimum gain is the lower of the adaptive policy's gain threshold and half the predicted epoch growth. Earlier reasoning may be relaxed at the review if ordinary retention cannot reach its target. The normal recent suffix is preserved.

Between ordinary boundaries, no historical settlement is triggered by overshooting the soft target. Only exceeding calibrated physical capacity invokes emergency handling. A new oversized result may be previewed first. An emergency settlement targets the same substantial recovery rather than just enough space to fit, with the ordinary recent suffix relaxed only when necessary to fit. Committing any settlement restarts the 20-round clock; a preview alone does not. Protocol-safe grouping, reasoning retention and settlement rules remain unchanged. No provider cache statistics or tool names influence the policy.

There is no unconditional 20-round guarantee: bursts can exceed the forecast, protected protocol packets and visible dialogue may be irreducible, and immutable receipts accumulate. `scheduler.settled_history_est`, `scheduler.history_headroom`, `scheduler.forecast_to_review_shortfall`, and settlement `recovery_shortfall` make this visible. If persistent history becomes too large, a shorter receipt size or a new conversation bout may be necessary. For long tool-heavy runs, `TOOL_COMPACTION_MAX_CHARS=512` is a useful experimental setting; it changes receipt detail and should be held constant in controlled comparisons. The existing receipt-size default is unchanged. The scheduler does not silently recompact an already settled prefix.

The configured window is simulated with the same estimator used on smaller providers, not enforced by the larger provider. The retrospective usage diagnostics expose `reserve_breach` (actual prompt plus requested reserve exceeds configured window), `context_breach` (actual prompt plus reported completion exceeds the configured window), and `estimated_safety_ceiling_breach` (actual prompt exceeds the calibrated safe input ceiling). Check these flags even if the provider successfully completes every request. They are reconstructed at the next projection call using ordinary inference metadata, not an exact preflight tokenizer. The last response of a completed chat remains available in its ordinary meta record even if no subsequent projection runs. A simulated hard-window or reserve breach is a failed safety observation, not proof the smaller model would accept the request.

For a 250K model with a 120K preferred operating target, use `TOOL_CONTEXT_TOKENS=250000` and `TOOL_INPUT_TARGET=120000`. The epoch scheduler then uses the extra physical headroom when a full interval would otherwise exceed the preferred target.

## Adaptive scheduler defaults (`epoch_rounds: 0`)

The configured window includes input and generation. Generation gets 8%, with a 512-token floor for normal supported sizes and an 8,192-token cap. An explicit larger generation request in dispatcher options raises the reserve. Cold-start overhead is 4% capped at 4,096. Safety starts at 2% capped at 4,096. In epoch mode the cold-start correction is 12% of the window capped at 16,000 tokens, and the uncertainty floor is 8% capped at 10,000 tokens. Explicit endpoint settings override these initial values. No initial estimate depends on the current tool registry.

These are estimated **history** tokens before schema overhead. The trigger compares current history **plus the forecast next round** with the table value. Recovery is a target when enough older history is eligible. Rows between anchors interpolate on the logarithm of the window size.

| Configured window | Usable history | Forecast trigger | Recovery target | Protected rounds | Protected tokens |
|---:|---:|---:|---:|---:|---:|
| 4,096 | 3,338 | 2,403 | 1,735 | 4 | 1,002 |
| 32,768 | 28,179 | 21,134 | 15,498 | 6 | 8,454 |
| 70,000 | 60,200 | 57,190 | 39,130 | 9 | 13,965 |
| 100,000 | 86,000 | 81,700 | 58,480 | 10 | 17,200 |
| 262,144 | 245,760 | 233,472 | 172,032 | 16 | 36,864 |
| 400,000 | 383,616 | 364,435 | 270,952 | 17 | 57,543 |
| 1,000,000 | 983,616 | 934,435 | 708,203 | 20 | 147,543 |

For the 100K Scout endpoint, the initial forecast trigger corresponds to about 85.7K total input including overhead. A forecast 2K burst brings review forward to about 83.7K current input. The estimator takes the 90th percentile of up to 24 recent rounds and caps the forecast at one twelfth of usable history. Planned rewrites need to reclaim 15–20% of capacity, depending on window size. Above 98% of usable history, the planner may relax the age budget for older reasoning if a protected packet blocks a sufficiently large settlement, but it does not waive the minimum gain while the request fits.

When history exceeds capacity, the emergency recovery target is 80% of usable history. The planner evaluates candidates before committing one settlement per appended group. It first tries ordinary retention, then relaxation of older reasoning outside the protected suffix. It only crosses the ordinary suffix boundary when otherwise unable to fit. If the target is unreachable, a smaller emergency settlement is allowed to meet capacity. Incomplete spans and the active opaque replay packet remain protected. The absolute capacity check, generation reserve and calibrated safety margin are unchanged.

The purpose of this policy is to reduce expensive prefix invalidations, not to maximize the number of tokens discarded. The forecast can still trigger a review before the window is full, and the achievable interval between rewrites depends on reclaimable history. The policy does not use a provider-specific cache model. A policy change reconstructs historical epochs differently; use a fresh execution when comparing policies.

The small and workstation cases reflect Ollama's documented 4K, 32K and 256K allocations by VRAM. A large Scout tool set can exhaust a small local window before substantive history accumulates. Hosted scenarios include Claude's 200K and 1M classes and OpenAI's 400K and roughly 1M classes. These capacities informed the scenarios. The retention ratios are engineering defaults for tool-using workloads. [Ollama](https://docs.ollama.com/context-length) · [Claude](https://platform.claude.com/docs/en/build-with-claude/context-windows) · [OpenAI](https://developers.openai.com/api/docs/models/compare)

## Reading the estimates

`history_est` covers the projected Scout messages. `input_est` adds estimated overhead and learned bias. `samples` counts recent matching measurements. `frontier` and `rewrites` describe the deterministic plan reconstructed through this request. A change in the rewrite count between successive requests indicates a new boundary.

## Retrospective calibration

The shared reasoning serializer preserves ordinary `meta:` rows until prompt preparation; the provider serializer removes them before formatting. Projection uses the ordinary per-inference `pt` and `inference_id` fields. It does not record `projection_sample`, inspect resolved tools, require a backend callback, or retain learning state in a process. `pt` is total input, including cache reads and writes for providers that report those counts separately; cache statistics do not determine the policy.

During chronological reconstruction, each eligible measurement is compared with the estimated projected history immediately **before** its response, not the raw history or the history after a later settlement. Its residual (`pt - projected_history_est`) influences subsequent groups only. Measurements with missing/invalid `pt`, repeated inference identities, job-marked foreign histories, legacy `projection_sample` records, or boundaries inside an overlapping protocol span are not learned from. A recorded model change clears the recent observation pool. The estimator learns an empirical additive correction; it does not claim that the residual consists solely of tool-schema overhead.

The default is the median of up to four recent eligible residuals (`calibration_window` or `TOOL_PROJECTION_CALIBRATION_WINDOW`). Prefer the most recent measured projection generation (settlements and previews change the generation). Once a new representation has a measurement, it supersedes the earlier generation; until then the previous correction is retained. A stable negative correction needs four observations and is bounded to 10% of the context. The explicit `request_overhead_tokens` setting fixes the additive overhead instead of learning it. The configured `safety_margin` is a minimum; the largest remaining positive deviation among the selected observations can enlarge it. `calibration_window: 0` disables learning entirely while retaining fixed policy and usage diagnostics.

At 131,072 tokens with an 8,192 output reserve and the default 10,000 uncertainty floor, the initial estimated total-input ceiling is 112,880. At a 95,000 soft operating target, 17,880 tokens remain for epoch flexibility. These allowances are separate. A larger tool environment, dense result, or representation change can still exceed the margin.

**Replay contract.** Start a fresh conversation when changing projection versions, strategy composition, sizing policy, model or endpoint. Existing `projection_sample` values are preserved in saved chats but ignored for learning; the new policy can reconstruct different historical settlements on upgrade. Ordinary `pt` alone cannot distinguish arbitrary old-policy transcripts, unmarked inherited histories, changed reasoning serialization, or transient downstream transformations from compatible measurements. Use a fresh chat or `calibration_window: 0` when the origin is uncertain. This is an approximate, retrospective estimator, not a reconstruction of actual provider payloads. In particular, inbox messages are not persisted in the canonical chat; keep them bounded and do not put a transient large-history modification before projection, because historical replay cannot reproduce it. Use a persisted input turn for substantial new context. Fixed calibration does not make incompatible historical views identical.

`Context projection plan` exposes the current generation, selected inference identities/residuals, skipped sample counts, estimated physical and operational headroom, and settlement decisions. `Context projection prefix` compares the strategy's metadata-free view within a process, not the provider-formatted request. `serialized`, `tools_digest` and `tools_changed` are unavailable (`null`): the old digest hashed internal Ruby objects, not actual schemas. `Context projection usage` reports the latest aligned historical observation, identified by `inference_id`, with its reconstructed estimate and capacity breach flags; its `sequence` is the current preparation's sequence, not the historical provider request number. Use normal inference meta for complete usage counts, including the final response. Diagnostics never drive policy. The report's four-sample median is an experimental default, not a universal optimum.

Existing explicit `TOOL_INPUT_TARGET`, `TOOL_OUTPUT_RESERVE`, `TOOL_REQUEST_OVERHEAD_TOKENS`, `TOOL_REASONING_TOKENS` and `TOOL_COMPACTION_MAX_CHARS` settings take precedence over their window-derived defaults. Remove older tuning overrides to exercise the one-setting configuration. Optional Ruby or endpoint keys include `epoch_rounds`, `calibration_window`, `recent_rounds`, `recent_tokens`, `safety_margin` and `trace`. In epoch mode the legacy trigger/recover/hard/emergency recovery ratios are not scheduling thresholds; only the gain ratio still contributes to the minimum scheduled gain. Use `scheduler` and `last_pressure` for the effective epoch targets. Settlement ratios can also be overridden with `trigger_ratio`, `recover_ratio`, `hard_ratio`, `emergency_recover_ratio` and `gain_ratio` (fractions of usable history, not the full window). Set `trace: true` to see reclaimed tokens at each reconstructed boundary.
