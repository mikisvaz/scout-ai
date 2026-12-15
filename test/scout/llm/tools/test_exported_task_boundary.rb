# The exported-task boundary: how LLM.process_calls dispatch maps onto Scout
# Step semantics for `export_exec` (live) versus `export` (ordinary
# persistent) tasks, and how tool-level declared defaults normalize omitted
# and explicit arguments. Verified through REAL tool dispatch
# (LLM.process_calls against a live workflow module, no mock backend).
#
# Contract under test (established against scout-gear 10.13.2 Step/Task and
# lib/scout/llm/tools/{call,workflow}.rb):
#
# 1. LIVE (`export_exec`): dispatch calls Step#exec, which always runs the
#    body -- no done? check, no persistence, no replay. Identical arguments
#    therefore re-execute every call, see external file mutations between
#    calls, and leave no persistent Step evidence; a repeated live
#    execution's provenance is truthful because there is no replayed result
#    that could masquerade as a fresh one.
#
# 2. PERSISTENT (`export`, alias of export_asynchronous): dispatch creates a
#    Step job whose identity is task + id + digest of NON-DEFAULT inputs +
#    dependency identities. Identical arguments replay the cached result and
#    preserve the historical evidence (result file + .info); `refresh:
#    'refresh'` (job.clean) forces a recompute, and the fresh result becomes
#    the new replay point. External files that are NOT task inputs are not
#    part of the identity, so an unchanged-args call after such a mutation
#    replays by design -- freshness for those inputs requires either a
#    file-typed input (identity tracks content; see the scout-essentials
#    digest-cache handoff below) or a live export.
#
# 3. OPTIONAL-PARAMETER NORMALIZATION: a `name=value` token on a tool line
#    pins that parameter (hidden from the model-facing schema) and records
#    it as parameters[:defaults]; LLM.process_calls merges that map into the
#    call's arguments before dispatch (the "replay side-channel", pinned by
#    test_definition.rb): omitted parameters materialize to the pin, and a
#    value supplied for a pinned (hidden) parameter is overridden by the pin.
#    A VISIBLE parameter has no tool-level default; an explicitly supplied
#    value for it reaches the task body, and a value equal to the task's
#    declared default collapses to the default (same Step identity as an
#    omission).
#
# Context: AGS FitAnalyst suite run-v3_fa024d96b7fc0faf319104a246cc1082.
#  * Scenario 08 (stale tsv_info after mutation in ~5 ms, refresh current):
#    the installed tsv_info is an ordinary export, and its `file` input is
#    :file-typed, so the Step identity SHOULD track the file content. The
#    demonstrated staleness is NOT a scout-ai dispatch defect:
#    `Misc.digest_str` (scout-essentials 1.9.4) caches a file-content digest
#    per process in @@digest_str_cache and never invalidates it, so a fresh
#    string instance naming the same path (each tool call's JSON.parse
#    yields a new object) digests to the PRE-mutation value after a mutation
#    -> identical Step identity -> cached replay. (The same string object
#    bypasses the cache because Path.setup grafts the Path module onto it in
#    place, making the first-branch respond_to?(:digest_str) true -- which
#    is why the defect is object-identity-dependent and intermittent.)
#    Handoff: scout-essentials (invalidate the file digest cache, e.g. key on
#    path+mtime+size, or use the .md5 sidecar convention digest_file already
#    supports). These tests pin the dispatch-side contract so that fix can
#    be verified from here.
#  * Scenario 01 (precise_edit edits-array call failing a Workspace guard):
#    does NOT reproduce on the current install -- the installed precise_edit
#    tool exposes its single-edit parameters (no pinned token), so no
#    single-edit input is materialized into an edits-array call. The
#    materialization mechanism that could produce it (pinned optionals) is
#    pinned by test_pinned_default_materializes_omitted_optionals.
require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/llm/tools/call'
require 'scout/llm/tools/workflow'

class TestLLMExportedTaskBoundary < Test::Unit::TestCase
  # Observations (run counts, state snapshots) go to FILES: an ordinary
  # export may execute under Workflow.produce in a fork (LocalExecutor), and
  # in-process globals do not propagate back from a child. The state file
  # models the external input a task inspects.
  BoundaryWF = Module.new do
    extend Workflow
    self.name = 'BoundaryWF'

    # External state file read by persist_probe (see its comment).
    class << self
      attr_accessor :persist_state
    end

    def self.obs_file(name)
      Path.setup(File.join(Dir.tmpdir, "boundary_wf_#{name}.count"))
    end

    def self.bump(name)
      f = obs_file(name)
      n = (Open.exist?(f) ? Open.read(f).to_i : 0) + 1
      Open.write(f, n.to_s)
      n
    end

    # NOTE: task() consumes and clears the pending input annotations, so
    # every task repeats its own input block (state_file is a :path input;
    # select carries the declared default 'default-select').
    def self.probe_inputs
      input :state_file, :path, 'file whose current content the task reports'
      input :text, :string, 'text parameter'
      input :select, :string, 'select parameter with a declared default', 'default-select'
    end

    # LIVE task: re-executed by Step#exec on every dispatch; reports the
    # state file's CURRENT content and a per-task run counter.
    probe_inputs
    task :live_probe => :string do |state_file, text, select|
      n = BoundaryWF.bump('live')
      JSON.dump({runs: n, state: (Open.exist?(state_file) ? Open.read(state_file) : nil)})
    end

    # PERSISTENT task: the state file is EXTERNAL (not an input -- read from
    # the persist_state class attribute), so the Step identity (text/select
    # only) is stable across mutations: this isolates the replay/refresh
    # contract from the file-identity digest question (the scout-essentials
    # handoff).
    input :text, :string, 'text parameter'
    input :select, :string, 'select parameter with a declared default', 'default-select'
    task :persist_probe => :string do |text, select|
      n = BoundaryWF.bump('persist')
      f = BoundaryWF.persist_state
      JSON.dump({runs: n, text: text, state: (f && Open.exist?(f) ? Open.read(f) : nil)})
    end

    # NORMALIZATION task: text is optional with no default; select is
    # optional with a declared default. Runs a counter so replays are
    # observable.
    probe_inputs
    task :norm_probe => :string do |state_file, text, select|
      BoundaryWF.bump('norm')
      JSON.dump({text: text, select: select})
    end
  end

  # One state file PER TEST METHOD: Task#job memoizes Step identity per
  # process on (workflow, task, id, provided inputs), so a test that
  # re-dispatches identical arguments of a PREVIOUS test method would find
  # the memoized (already-done) Step and replay it. A unique state file
  # isolates every test method's identities.
  def state_file
    @state_file ||= Path.setup(File.join(Dir.tmpdir, "boundary_wf_state_#{self.name.sub(/[^a-zA-Z0-9]/, '_')}.txt"))
  end

  # The Step identity digests a :path/:file input by CONTENT, not by path
  # (Misc.digest_str -> "File MD5: ..."), so two state files with identical
  # contents share an identity across test methods. Embedding the unique
  # path in the content isolates every test method's identities (otherwise
  # a later test would replay a Step whose directory setup() already wiped).
  def state_value(v)
    "#{v}\n#{state_file.to_s}\n"
  end

  def setup
    BoundaryWF.export_exec :live_probe
    BoundaryWF.export :persist_probe, :norm_probe
    BoundaryWF.directory = Workflow.directory['BoundaryWF']
    Open.rm_rf BoundaryWF.directory
    %w(live persist norm).each{|n| Open.rm BoundaryWF.obs_file(n) }
    BoundaryWF.persist_state = state_file
    write_state('v1')
  end

  def teardown
    Open.rm state_file if Open.exist?(state_file)
  end

  def write_state(v)
    File.write(state_file, state_value(v))
  end

  # ---------------------------------------------------------------- helpers

  def tool_call(id, name, arguments)
    IndiferentHash.setup({
      'id' => id, 'type' => 'function',
      'function' => {'name' => name, 'arguments' => arguments.to_json}
    })
  end

  # One real dispatch round; returns the parsed envelope
  # {name, content, id, step, start_timestamp, timestamp} of the call.
  def dispatch(tools, id, name, arguments)
    result = LLM.process_calls(tools, [tool_call(id, name, arguments)]) do |_n, _a|
      'unused'
    end
    JSON.parse(result.last[:content])
  end

  def tools_for(task_name, definition)
    { task_name.to_s => [BoundaryWF, definition] }
  end

  def run_count(name)
    f = BoundaryWF.obs_file(name)
    Open.exist?(f) ? Open.read(f).to_i : 0
  end

  # ------------------------------------------------- 1. live (export_exec)

  def test_live_export_executes_fresh_on_identical_arguments
    definition = LLM.task_tool_definition(BoundaryWF, :live_probe, ['state_file'])
    tools = tools_for(:live_probe, definition)

    r1 = dispatch(tools, 'lv1', 'live_probe', {'state_file' => state_file})
    assert_equal 1, JSON.parse(r1['content'])['runs']
    assert_equal state_value('v1'), JSON.parse(r1['content'])['state']

    # Identical arguments again: the body re-executes (no replay).
    r2 = dispatch(tools, 'lv2', 'live_probe', {'state_file' => state_file})
    assert_equal 2, JSON.parse(r2['content'])['runs']
    assert_equal state_value('v1'), JSON.parse(r2['content'])['state']

    # A mutation between calls is visible to the next identical call.
    write_state('v2')
    r3 = dispatch(tools, 'lv3', 'live_probe', {'state_file' => state_file})
    assert_equal 3, JSON.parse(r3['content'])['runs']
    assert_equal state_value('v2'), JSON.parse(r3['content'])['state']
  end

  def test_live_export_leaves_no_persistent_evidence
    definition = LLM.task_tool_definition(BoundaryWF, :live_probe, ['state_file'])
    tools = tools_for(:live_probe, definition)

    dispatch(tools, 'lvE1', 'live_probe', {'state_file' => state_file})

    # The Step the dispatch executed (same process, same identity): its
    # result file and .info must NOT exist -- nothing is persisted, so a
    # later identical call cannot replay anything (truthful provenance).
    # (The live envelope carries no 'step' field: only Step-valued
    # responses get the receipt's step/stamp fields.)
    step = BoundaryWF.job(:live_probe, nil, {'state_file' => state_file})
    refute Open.exist?(step.path), 'live export must not write a result file'
    refute Open.exist?(step.path + '.info'), 'live export must not write .info'
    refute step.done?
  end

  # -------------------------------------------------- 2. persistent export

  def test_persistent_export_replays_identical_arguments_and_preserves_evidence
    definition = LLM.task_tool_definition(BoundaryWF, :persist_probe)
    tools = tools_for(:persist_probe, definition)

    r1 = dispatch(tools, 'pe1', 'persist_probe', {'text' => 'a'})
    body1 = JSON.parse(r1['content'])
    assert_equal 1, body1['runs']
    assert_equal state_value('v1'), body1['state']
    step = BoundaryWF.job(:persist_probe, nil, {'text' => 'a'})
    assert Open.exist?(step.path), 'ordinary export persists its result'
    assert Open.exist?(step.path + '.info'), 'ordinary export persists its .info'
    assert step.done?

    # Identical arguments: replay -- the body must NOT run again, and the
    # historical evidence is preserved (same step, same result).
    r2 = dispatch(tools, 'pe2', 'persist_probe', {'text' => 'a'})
    body2 = JSON.parse(r2['content'])
    assert_equal 1, body2['runs'], 'identical-args call must replay, not re-execute'
    assert_equal state_value('v1'), body2['state']
    assert_equal r1['step'], r2['step']
    assert_equal run_count('persist'), 1
  end

  def test_persistent_export_refresh_recomputes_and_becomes_new_replay_point
    # A distinct text value isolates this test's Step identity from the
    # other persist tests (Task#job memoizes identity per process).
    definition = LLM.task_tool_definition(BoundaryWF, :persist_probe)
    tools = tools_for(:persist_probe, definition)
    args = {'text' => 'c'}

    dispatch(tools, 'pr1', 'persist_probe', args)

    # Mutate the external (non-input) file: an unchanged-args call still
    # replays -- identity does not track non-input files (by design; this is
    # why inspection tasks that must see current state need a live export or
    # a file-typed input).
    write_state('v2')
    stale = JSON.parse(dispatch(tools, 'pr2', 'persist_probe', args)['content'])
    assert_equal 1, stale['runs']
    assert_equal state_value('v1'), stale['state']

    # Explicit refresh: job.clean forces the recompute; the body sees the
    # current state, and the fresh result becomes the replay point.
    fresh = JSON.parse(dispatch(tools, 'pr3', 'persist_probe', args.merge('refresh' => 'refresh'))['content'])
    assert_equal 2, fresh['runs']
    assert_equal state_value('v2'), fresh['state']

    replay = JSON.parse(dispatch(tools, 'pr4', 'persist_probe', args)['content'])
    assert_equal 2, replay['runs'], 'post-refresh replay returns the fresh result'
    assert_equal state_value('v2'), replay['state']
    assert_equal fresh['step'], replay['step']
  end

  def test_persistent_export_new_arguments_execute_freshly
    definition = LLM.task_tool_definition(BoundaryWF, :persist_probe)
    tools = tools_for(:persist_probe, definition)

    r1 = dispatch(tools, 'pf1', 'persist_probe', {'text' => 'p1'})
    r2 = dispatch(tools, 'pf2', 'persist_probe', {'text' => 'p2'})
    assert_equal 1, JSON.parse(r1['content'])['runs']
    assert_equal 2, JSON.parse(r2['content'])['runs'], 'different input -> new Step -> fresh execution'
    refute_equal r1['step'], r2['step']
  end

  # --------------------------------------------- 3. optional parameters

  def test_schema_shows_declared_default_and_no_tool_defaults_without_pins
    definition = LLM.task_tool_definition(BoundaryWF, :norm_probe)
    properties = definition[:parameters][:properties]
    assert_equal 'default-select', properties[:select][:default]
    assert_nil properties[:text][:default]
    # Whole-task tool line: no name=value tokens -> no replay side-channel.
    assert_nil definition[:parameters][:defaults]
    assert_equal [:state_file, :text, :select, :save_as, :return_path, :refresh], properties.keys
  end

  def test_omitted_optional_materializes_to_declared_task_default
    definition = LLM.task_tool_definition(BoundaryWF, :norm_probe)
    tools = tools_for(:norm_probe, definition)

    # Raw args: only the (schema-visible) state_file; select omitted.
    r = dispatch(tools, 'nm1', 'norm_probe', {'state_file' => state_file})
    body = JSON.parse(r['content'])
    assert_equal nil, body['text']
    assert_equal 'default-select', body['select'],
      'an omitted optional must reach the task as its declared default'
  end

  def test_explicit_value_for_visible_parameter_reaches_task
    definition = LLM.task_tool_definition(BoundaryWF, :norm_probe)
    tools = tools_for(:norm_probe, definition)

    r = dispatch(tools, 'nm2', 'norm_probe', {'state_file' => state_file, 'text' => 't', 'select' => 'custom'})
    body = JSON.parse(r['content'])
    assert_equal 't', body['text']
    assert_equal 'custom', body['select'],
      'an explicitly supplied value for a visible parameter must not be altered'
  end

  def test_explicit_value_equal_to_declared_default_collapses_to_default_identity
    definition = LLM.task_tool_definition(BoundaryWF, :norm_probe)
    tools = tools_for(:norm_probe, definition)

    r_omitted = dispatch(tools, 'nm3a', 'norm_probe', {'state_file' => state_file})
    r_explicit = dispatch(tools, 'nm3b', 'norm_probe', {'state_file' => state_file, 'select' => 'default-select'})

    # The task treats "provided == declared default" as the default: the
    # value is NOT a non-default input, so both calls address the SAME Step
    # (the second call replays the first).
    assert_equal r_omitted['step'], r_explicit['step']
    assert_equal 1, run_count('norm'), 'same Step: the body ran once'
  end

  def test_pinned_default_materializes_omitted_optionals
    # Tool line with a pinned token: select is hidden from the schema and
    # pinned to 'pinned-value'.
    definition = LLM.task_tool_definition(BoundaryWF, :norm_probe, ['state_file', 'select=pinned-value'])
    properties = definition[:parameters][:properties]
    refute_includes properties.keys, :select, 'a pinned parameter is hidden from the schema'
    assert_equal({'select' => 'pinned-value'}, definition[:parameters][:defaults])

    tools = tools_for(:norm_probe, definition)
    r = dispatch(tools, 'nm4', 'norm_probe', {'state_file' => state_file})
    body = JSON.parse(r['content'])
    assert_equal 'pinned-value', body['select'],
      'the replay side-channel materializes the pin into the omitted parameter'
  end

  def test_pinned_default_overrides_value_for_pinned_parameter
    # Characterization of the CURRENT generic behavior: for a parameter the
    # tool line pinned (hidden from the schema), the pin wins over a value
    # the call nonetheless supplies -- a pin fixes the parameter for this
    # tool surface (including for replayed recorded calls that predate the
    # pin). This is why a tool that accepts an `edits` array must not pin
    # its single-edit parameters: a materialized pin reaches the task body
    # alongside `edits` (v3 scenario 01 mechanism; guard hardening belongs
    # to the Workspace task, not to this merge).
    definition = LLM.task_tool_definition(BoundaryWF, :norm_probe, ['state_file', 'select=pinned-value'])
    tools = tools_for(:norm_probe, definition)

    r = dispatch(tools, 'nm5', 'norm_probe', {'state_file' => state_file, 'select' => 'explicit'})
    body = JSON.parse(r['content'])
    assert_equal 'pinned-value', body['select']
  end
end
