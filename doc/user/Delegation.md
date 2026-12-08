# Delegation

This page explains how one Scout-AI agent can delegate work to other agents.
It is intended for workflow authors building multi-agent systems.

**You should read this if:** you want an orchestrator agent to hand off
sub-tasks to specialist agents.

---

## What delegation is

Delegation lets one agent (the **caller**) invoke another agent (the
**specialist**) during inference. Each specialist has its own persona, tools,
and conversation history.

Scout-AI provides two delegation mechanisms:

| Mechanism | How it works | When to use |
|-----------|-------------|-------------|
| **`socialize` (the `ask` tool)** | Exposes a single generic `ask` tool. The model chooses which agent to call and what to ask. | When the model should decide when and whom to delegate to |
| **`delegate` (named hand-off tools)** | Pre-registers a `hand_off_to_<name>` tool for a specific agent. | When you want explicit, named delegation to specific agents |

Both mechanisms use a specialist conversation pipeline. The generic `ask` tool
exposes conversation identity and inheritance as separate choices; named
hand-offs use a fixed slot and their own restart option.

---

## Inheritance modes

When a specialist is invoked, you control how much of the caller's context it
receives:

| Mode | What the specialist gets | Use case |
|------|------------------------|----------|
| **`none`** | Its own `start_chat`, without inherited caller chat messages | Self-contained assignment or independent review |
| **`tools`** *(default)* | Its own `start_chat` + declarative tooling (`introduce`, `tool`, `mcp`, `kb`, `path_kind`) from the caller's whole current chat, including additions mid-conversation | Share project tool declarations without sharing investigation history |
| **`conversation`** | Its own `start_chat` + the caller's current chat beyond the caller's own `start_chat` | Collaboration needing the caller's investigation context |
| **`clear_tools`** | Like `conversation` when the conversation is created; when **continuing** an existing conversation, it additionally drops the earlier tool-call traces (`function_call`/`function_call_output`) from the context sent to the model | Long delegated conversations whose accumulated tool output is bloating context |

The specialist always gets **its own** `start_chat` first. Inherited context
is appended after. `conversation` does not additionally copy the caller's
baseline tooling; `tools` and `conversation` are different projections, not
successive levels of tool access. Inheritance copies chat messages, not live
Ruby tool objects or provider sessions. It is not a filesystem permission
mechanism or a security isolation boundary.

> **Important:** The inheritance mode decides what the specialist receives
> only when a conversation is first created; subsequent turns in the same
> conversation reuse the accumulated history regardless of the mode — with
> one exception: `clear_tools` is a *continuation-time* policy. When you
> continue an existing conversation with `inherit: 'clear_tools'`, a
> `clear_tools` marker is appended immediately before your new prompt, and
> the model context for that round is compiled without the conversation's
> earlier tool-call traces. Repeated continuations append one marker each;
> they are equivalent to a single one.

The `clear_tools` fallback and its guarantee:

- **First creation (and `restart: true`) falls back to plain `conversation`
  seeding** — there are no earlier bouts of that conversation to clear yet,
  so no marker is appended; one low-severity log line records the fallback.
- **Clearing is context-only.** Nothing is removed from the stored chat, the
  logs, or provenance records: the specialist's saved conversation keeps
  every tool call and output, and only the context sent to the model drops
  them. The marker itself stays in the stored chat too.

---

## The `ask` tool (socialize)

`socialize` registers a single tool called `ask`. When the LLM calls it, it
provides an agent name and a prompt. Scout-AI loads the specialist, sends the
prompt, and returns the text answer.

### Enabling delegation

```ruby
agent = LLM.load_agent('Orchestrator')
agent.socialize
```

Now the model can call the `ask` tool during inference.

### What the model sees

The model sees a tool with these parameters:

| Parameter | Required | Description |
|-----------|----------|-------------|
| `agent` | Yes | Name of the specialist agent |
| `prompt` | Yes | Plain-text prompt for the specialist |
| `conversation` | No | Name scoped to this caller and specialist. Omit for the persistent `default` slot; use a new name for independent work or reuse a name to continue |
| `inherit` | No (default `tools`) | Context policy: `none`, `tools`, `conversation`, or `clear_tools` (like `conversation` at creation; on continuation drops earlier tool-call traces from the model context only) |

### Conversation persistence

Within one caller's society, the pair (`agent`, `conversation`) identifies
a specialist conversation. Reusing the pair continues its accumulated history:

```
Call 1: ask(agent="Worker", prompt="Do X", conversation="task_1")
Call 2: ask(agent="Worker", prompt="Now do Y", conversation="task_1")
# Worker remembers the full conversation from task_1
```

Without a `conversation` name, the call is routed to the specialist's
`default` conversation slot: successive anonymous calls to the same agent
therefore land in one shared, accumulating conversation, not in fresh
per-call chats. Use distinct `conversation` names whenever you want separate
histories. The generic `ask` tool has no reset parameter; use a fresh name
rather than changing `inherit` to reset or reseed a slot.

### Choosing a delegation pattern

| Situation | Conversation and inheritance |
|---|---|
| New independent assignment | New meaningful name, `none`; include the task and accessible inputs |
| New specialist needing project declarations | New name, `tools` |
| New collaborator needing previous findings or discussion | New name, `conversation`; check its actual tools |
| Refining the same work | Reuse its name; ordinary continuation retains earlier history |
| New phase of completed work | Reuse its name with `clear_tools` if durable results and the handoff suffice |
| Independent verification | New name, `none`; supply the criterion and source evidence without unnecessary producer conclusions |

For example, after a specialist has saved and verified its initial results:

```json
{"agent":"Analyst","conversation":"vehicle-comparison","inherit":"clear_tools","prompt":"Extend the accepted comparison to T24 using the existing script. Return the new results and their evidence paths."}
```

Use clearing when old tool traffic is no longer necessary for the next turn.
Keep it for debugging, examining earlier results or recovering state not yet
recorded elsewhere. Clearing does not summarize work, grant new tools, or
reset the conversation; do not assume every kind of reasoning or provider
state is cleared. A new slot with `clear_tools` instead inherits caller
conversation context, so it is not an independent assignment.

Any agent with `ask` can delegate, not just an orchestrator. Send coherent
work to the role that can perform it, including relevant facts, constraints,
acceptance criteria and usable artifact references. The specialist owns its
method; do not require the caller to investigate that method first. A text
reply or receipt is not a guarantee of artifact access or successful execution.

Each delegated call leaves provenance evidence in the parent chat: a receipt
of the specialist's run (including its token usage) is attached to the tool
answer, so token costs can be traced afterwards with
`scout-ai llm prov --evidence`. Receipts are embedded provenance, not extra
messages in your conversation. See the
[developer provenance guide](../developer/Provenance.md) for details.

---

## One delegation per conversation per batch

The model may issue several tool calls in one round; the delegations among
them are dispatched **in parallel**. A specialist conversation is one
persisted save file, so two delegations of the same round that target the
same conversation would both drive (and auto-save) it at the same time.
Scout-AI used to block forever in that situation.

Now the delegation batch is rejected **before any specialist is asked**: the
parallel execution layer checks the pending delegations and every delegation of
that round returns an **error result** — a `function_call_output` with the
`error` flag and a `ScoutException` message naming the conflicting save file.
The batch is invalid as a whole, so **all** delegations of the round are
rejected together, not only the two that collide. The model receives the errors
as ordinary tool outputs and can rethink the plan; a corrected round (for
instance one delegation per conversation) then runs normally, and the rejected
prompts leave no residue in the conversations.

Other tool calls of the same round keep their real results — a file written by
an earlier call stays written, and its successful output is returned. The
failure belongs to the delegation batch, not to the round.

Two ways to hit it:

```text
# Same round, same agent, no conversation name: both land on 'default'
ask(agent="Worker", prompt="Do X")
ask(agent="Worker", prompt="Do Y")

# Same round, same agent, same explicit name
ask(agent="Worker", prompt="Do X", conversation="task_1")
ask(agent="Worker", prompt="Do Y", conversation="task_1")
```

To fix the plan, give each delegation of a round its own conversation name
— two delegations that omit the name share the `default` conversation and
conflict as well — or spread the turns over several rounds so each
conversation is advanced by one delegation at a time. Sequential turns on
the same conversation across different rounds remain perfectly legal.

---

## Two views: the official conversation and the agent view

When you run inference there are two distinct records, and provenance tools
navigate both:

- **The official conversation** — the main chat plus the answers of delegated
  `chat_task` jobs projected into it. This is *the* conversation: what the
  answer is, who said what, in what order.
- **The agent view** — each agent's own save_file plus the state Scout-AI
  keeps next to it: society logs of delegated conversations, the inbox, restart
  snapshots, and the transient in-flight workload file. This is the working
  record of *how* each agent produced its part.

## The five ways of asking, and what you can see

| # | Way of asking | While it runs (live) | After it ends (forensic) |
|---|---|---|---|
| 1 | Plain `LLM.ask` / endpoint call (no agent) | the save_file is written **inside** the ask stacks, so persisted state appears mid-run | persisted chat with token metas |
| 2 | A normal agent ask | `<base>.chat` grows after each completed round; `<base>.inbox` is honoured; `<base>.jobs` appears while its own workflow tools produce | save_file transcript plus `step:`/`job=` receipts |
| 3 | An `ask` **chat_task** (workflow answering for the agent) | the `job=` meta line lands in the agent's current chat and is saved **before** the task completes | the `job=` meta in the agent save_file; the answer projected into the conversation |
| 4 | Delegation through `ask`/`hand_off_to_*` | the delegated conversation `<owner>.files/<name>.society/<Agent>/<conversation>/agent.chat` grows round by round; its sibling inbox is honoured | receipts under the `meta` key of the parent's `function_call_output` |
| 5 | A tool call that runs a workflow job | `<base>.jobs` lists the in-flight job while `Workflow.produce` blocks | `function_call_output` JSON with exactly `{meta, content}` plus the `step:` short path |

`scout-ai llm prov --live <chat>` renders the live half. Everything else
the command shows is forensic (concluded work).

### Watching live work with `--live`

While a run is in flight, `scout-ai llm prov --live <chat>` appends a
`Live work` section after the normal report. Each line names one piece of
actually-running work, in plain language:

- **`chat_task`** — an inference job that is running right now (the running
  chat task of the delegation, including the dependency behind a wrapper
  tool call such as a workspace `continue`); its agent log path is shown.
- **`agent_active`** — an agent mid-turn (prompt dispatched, tool round in
  flight, or next round pending), named by its save file.
- **`dangling_job`** — a specialist agent whose `job=` reference is on disk
  while the job behind it still runs.
- **`workflow`** — other in-flight workflow jobs: non-chat work, or a
  waiting wrapper whose dependency is the running `chat_task` line above.

Work the normal report already shows is not repeated, and when nothing is in
flight the section disappears entirely: a quiet `--live` run prints exactly
what plain `prov` prints. Two things to keep in mind:

- a just-finished round may not yet show as active — the save file is
  rewritten at round boundaries, so there is a brief instant where a running
  agent looks idle (never the reverse); and
- run the command from the same working directory as the run you are
  watching, because the in-flight job references resolve against the
  `var/jobs` tree of the current directory.

## `chat_task` power, and why it is never exposed directly

A `chat_task` input is text that gets parsed into a Chat — and a Chat can
declare arbitrary tooling or execute arbitrary code. That makes chat_tasks
extremely powerful and completely unsafe to hand to an untrusted model as a
raw input. For that reason Scout-AI never exposes chat_tasks directly:
higher layers (for example the Cortex workspace) expose them through
prompt-only interfaces that append to conversations the agent has limited or
indirect control over.

---

## Named hand-off tools (delegate)

`delegate` creates a specific tool for a pre-loaded agent:

```ruby
worker = LLM.load_agent('Worker')
agent.delegate(worker, 'Worker', "Delegate work to the Worker agent")
```

This creates a tool called `hand_off_to_Worker`. The model calls it with a
`message` parameter. The tool asks the conversation named after the slot
(`Worker/Worker` — the registration case is kept, nothing lower-cases it).

Without a custom block, the hand-off runs on the shared conversation
pipeline: the registered conversation is a clone of the passed agent,
persisting under `<save>.society/<agent>/<conversation>/agent.chat`, and the
passed agent object itself does not accumulate the conversation. Reuse the
tool to continue that conversation (`new_conversation: true` re-branches it);
reach the live conversation agent from Ruby with
`conversation_agent("Worker/Worker")`.

### Custom delegation blocks

You can customize what happens when the tool is called:

```ruby
agent.delegate(worker, :worker, "Delegate to Worker") do |_name, params|
  worker.start if params[:new_conversation]
  worker.user params[:message]
  worker.chat
end
```

---

## `socialize` vs `delegate`

| Aspect | `socialize` | `delegate` |
|--------|------------|------------|
| Agent selection | Model chooses at call time | Hard-coded at registration |
| Tool count | One `ask` tool for all agents | One tool per agent |
| Conversation management | Named conversations via `conversation` param | Single conversation, resettable |
| Flexibility | High (model decides) | Controlled (you decide) |

**Rule of thumb:** Use `socialize` when the model should decide delegation
dynamically. Use `delegate` when you want explicit control over which agents
are available.

---

## Security: safe delegation

When the model delegates, it provides a prompt string. Scout-AI uses a safe
method to send this prompt to the specialist — it adds it as a plain user
message, not as chat-file syntax. This prevents the model from injecting
control directives (like `tool:` or `system:`) into the specialist's
conversation.

This is important: it means delegation is safe even if the model produces
untrusted output.

---

## Building a multi-agent system

A typical pattern:

1. **Create specialist agents** — each in its own directory with a `start_chat`
   and optional workflow.

2. **Create an orchestrator agent** — its `start_chat` describes the task and
   the available specialists.

3. **Enable delegation** — call `socialize` or `delegate` on the orchestrator.

```ruby
# Orchestrator
orchestrator = LLM.load_agent('Manager')
orchestrator.socialize
orchestrator.start
orchestrator.user "Plan and execute a data analysis pipeline."
orchestrator.chat
```

The model can now delegate sub-tasks to any specialist by name.

---

## Common mistakes

- **Forgetting to call `socialize` or `delegate`**: Without one of these, the
  model has no tool to delegate with.
- **Treating inheritance as live synchronization**: `tools` copies declarative
  tooling at creation; `conversation` copies the caller's delta, not its
  baseline. The specialist may have different runtime capabilities. Changing
  `inherit` on an existing slot does not import newly declared tooling.
- **Expecting `clear_tools` to trim the stored conversation**: it never does.
  Clearing is context-only — the saved chat, logs, and provenance keep every
  tool call.
- **Two delegations of one round onto one conversation**: the whole delegation
  batch is rejected, and every delegation of that round returns an error result
  naming the shared save file; no specialist is asked. Other tool calls of the
  round keep their results. Give each delegation its own conversation name, or
  spread the turns over several rounds (see
  [One delegation per conversation per batch](#one-delegation-per-conversation-per-batch)).
- **Using `conversation: 'current'` to refer to the caller's live chat**: It is
  just a literal conversation name. The old `chat: 'current'` parameter is a
  compatibility mapping, not a live link. Use explicit names and `inherit`.

---

## Next steps

- [MultiAgentWorkflows.md](MultiAgentWorkflows.md) — orchestration patterns.
- [BuildingAgents.md](BuildingAgents.md) — creating agents.
- [ManagingContext.md](ManagingContext.md) — how delegation affects context.
- [../developer/DelegationInternals.md](../developer/DelegationInternals.md) —
  the implementation, including the known drift in what `inherit: 'tools'`
  copies.
