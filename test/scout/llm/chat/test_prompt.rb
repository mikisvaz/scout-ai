require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require File.expand_path(__FILE__).sub(%r(.*/test/), '').sub(/test_(.*)\.rb/,'\1')
require 'scout/llm/backends/anthropic'
require 'scout/llm/backends/openai'

class TestPrompt < Test::Unit::TestCase

  def setup
    super
    Chat::REGISTERED_STRATEGIES.delete('probe_strategy')
  end

  def teardown
    Chat::REGISTERED_STRATEGIES.delete('probe_strategy')
    super
  end

  def base_messages
    Chat.setup([{ role: 'user', content: 'question' }])
  end

  def inbox_for(save_file, names_and_contents = {})
    inbox_dir = Chat.inbox_dir(save_file)
    FileUtils.mkdir_p inbox_dir
    names_and_contents.each do |name, content|
      Open.write(File.join(inbox_dir, name), content)
    end
    inbox_dir
  end

  def removed_for(save_file)
    Chat.inbox_removed_dir(save_file)
  end

  def user_tail(messages, count = nil)
    injected = messages.select{|m| m[:role].to_s == 'user' }
    injected = injected.last(count) if count
    injected.collect{|m| m[:content] }
  end

  def test_inbox_no_save_file_is_noop_and_creates_nothing
    messages = base_messages
    result = Chat.prepare_prompt(messages, ['inbox'])

    assert_equal 1, result.length
    assert !Open.exist?(File.join(Dir.pwd, 'inbox'))

    TmpFile.with_file do |save_file|
      result = Chat.prepare_prompt(messages, ['inbox'], save_file: nil)
      assert_equal 1, result.length
      # Nothing is created anywhere: not the inbox, not the removed dir.
      assert !Open.exist?(Chat.inbox_dir(save_file))
      assert !Open.exist?(Chat.inbox_removed_dir(save_file))
    end
  end

  def test_inbox_missing_inbox_dir_is_noop_and_creates_nothing
    TmpFile.with_file do |save_file|
      # The save_file directory exists but holds no inbox sibling; the old
      # `<save_file>.files/` tree is gone under the sibling layout (a missing
      # files dir is subsumed by the missing inbox dir).
      result = Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)

      assert_equal 1, result.length
      # The read path never creates the inbox, nor the removed dir
      assert !Open.exist?(Chat.inbox_dir(save_file))
      assert !Open.exist?(Chat.inbox_removed_dir(save_file))
    end
  end

  def test_inbox_dir_derivation_strips_only_the_last_extension
    # Pure path rule: canonical, multi-dot and extension-less basenames.
    assert_equal '/a/x.files/agent.inbox', Chat.inbox_dir('/a/x.files/agent.chat')
    assert_equal '/a/x.files/agent.inbox_removed', Chat.inbox_removed_dir('/a/x.files/agent.chat')
    assert_equal '/a/a.b.inbox', Chat.inbox_dir('/a/a.b.chat')
    assert_equal '/a/a.b.inbox_removed', Chat.inbox_removed_dir('/a/a.b.chat')
    assert_equal '/a/agent.inbox', Chat.inbox_dir('/a/agent')
    assert_equal '/a/agent.inbox_removed', Chat.inbox_removed_dir('/a/agent')
  end

  def test_jobs_file_derivation_strips_only_a_trailing_chat
    # Pure path rule, mirroring the inbox derivations above: the save_file
    # basename loses its LAST extension and gains '.jobs', all inside the
    # save_file's own directory.
    assert_equal '/a/agent.jobs', Chat.jobs_file('/a/agent.chat')

    # Pathological case: a '.chat' inside an ANCESTOR component must never be
    # touched (the historical unanchored sub(/\.chat/) rewrote
    # '<job>.chat.files/agent.chat' into '<job>.files/agent.chat.jobs').
    assert_equal '/a/cli.chat.files/agent.jobs',
                 Chat.jobs_file('/a/cli.chat.files/agent.chat')

    # Multi-dot basenames strip only the last extension; extension-less
    # basenames keep the whole name (same convention as inbox_stem).
    assert_equal '/a/a.b.jobs', Chat.jobs_file('/a/a.b.chat')
    assert_equal '/a/agent.jobs', Chat.jobs_file('/a/agent')
  end

  def test_inbox_non_canonical_save_file_uses_the_sibling_rule
    TmpFile.with_file(extension: 'chat') do |save_file|
      assert_equal '.chat', File.extname(save_file)
      assert save_file.end_with?('.chat')

      inbox_dir = inbox_for(save_file, 'a_msg.md' => 'canonical message')
      result = Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)
      assert_equal ['canonical message'], user_tail(result, 1)
      assert_equal ['a_msg.md'], Dir.glob(File.join(removed_for(save_file), '*')).collect{|f| File.basename(f) }
    end

    # Multi-dot save_file: only the LAST extension is stripped
    TmpFile.with_file(extension: 'b') do |save_file|
      inbox_dir = inbox_for(save_file, 'a_msg.md' => 'multi-dot message')
      result = Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)
      assert_equal ['multi-dot message'], user_tail(result, 1)
      assert Open.directory?(Chat.inbox_dir(save_file))
      assert_equal save_file.sub(/\.b\z/, ''), Chat.inbox_dir(save_file).sub(/\.inbox\z/, '')
    end

    # Extension-less save_file: whole basename is the stem
    TmpFile.with_file(extension: 'plain') do |save_file|
      assert save_file.end_with?('.plain')
      stem = save_file.sub(/\.plain\z/, '')

      inbox_dir = inbox_for(stem, 'a_msg.md' => 'extension-less message')
      assert_equal "#{stem}.inbox", inbox_dir
      result = Chat.prepare_prompt(base_messages, ['inbox'], save_file: stem)
      assert_equal ['extension-less message'], user_tail(result, 1)
      assert_equal ['a_msg.md'], Dir.glob(File.join("#{stem}.inbox_removed", '*')).collect{|f| File.basename(f) }
    end
  end

  def test_inbox_appends_in_sorted_order_moves_files_and_preserves_mtime
    TmpFile.with_file do |save_file|
      mtimes = {}
      inbox_dir = inbox_for(save_file,
                            'b_second.md' => 'second notice',
                            'a_first.md' => 'first notice',
                            '10_numeric.md' => 'numeric ten',
                            'c_third.md' => 'third notice',
                            '2_numeric.md' => 'numeric two')
      Dir.glob(File.join(inbox_dir, '*')).sort.each do |file|
        mtimes[file] = Time.now - 100_000 - rand(1000)
        File.utime(mtimes[file], mtimes[file], file)
      end
      expected_order = Dir.glob(File.join(inbox_dir, '*')).collect{|f| File.basename(f) }.sort
      expected_contents = expected_order.collect{|n| Open.read(File.join(inbox_dir, n)) }

      result = Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)

      assert_equal 6, result.length
      assert_equal 'question', result.first[:content]
      assert_equal expected_contents, user_tail(result, 5)

      assert_equal [], Dir.glob(File.join(inbox_dir, '*'))
      removed = removed_for(save_file)
      removed_files = Dir.glob(File.join(removed, '*')).sort
      assert_equal expected_order, removed_files.collect{|f| File.basename(f) }
      removed_files.each do |file|
        assert_equal mtimes.find{|k,_| File.basename(k) == File.basename(file) }.last, File.mtime(file)
      end
    end
  end

  def test_inbox_skips_directories_and_dotfiles
    TmpFile.with_file do |save_file|
      inbox_dir = inbox_for(save_file, 'a_msg.md' => 'real message')
      FileUtils.mkdir_p File.join(inbox_dir, 'subdir')
      Open.write(File.join(inbox_dir, '.hidden'), 'ignored')

      result = Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)

      assert_equal 2, result.length
      assert_equal ['real message'], user_tail(result, 1)
      # Directories and dotfiles are left alone, not moved into the removed dir
      assert Open.directory?(File.join(inbox_dir, 'subdir'))
      assert_equal ['a_msg.md'], Dir.glob(File.join(removed_for(save_file), '*')).collect{|f| File.basename(f) }
      assert !Open.exist?(File.join(removed_for(save_file), 'subdir'))
    end
  end

  def test_inbox_is_consume_once
    TmpFile.with_file do |save_file|
      inbox_for(save_file, 'a_msg.md' => 'once')

      first = Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)
      assert_equal 2, first.length

      second = Chat.prepare_prompt(first, ['inbox'], save_file: save_file)
      assert_equal 2, second.length
      assert_equal ['once'], user_tail(second, 1)
    end
  end

  def test_inbox_collision_in_removed_gets_numeric_suffix
    TmpFile.with_file do |save_file|
      inbox_for(save_file, 'a_msg.md' => 'original delivery')
      removed_dir = removed_for(save_file)
      FileUtils.mkdir_p removed_dir
      Open.write(File.join(removed_dir, 'a_msg.md'), 'previous delivery')
      previous_mtime = File.mtime(File.join(removed_dir, 'a_msg.md'))
      sleep 0.1

      result = Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)

      assert_equal 2, result.length
      assert_equal ['original delivery'], user_tail(result, 1)

      files = Dir.glob(File.join(removed_dir, '*')).sort
      assert_equal ['a_msg.1.md', 'a_msg.md'], files.collect{|f| File.basename(f) }
      assert_equal 'previous delivery', Open.read(File.join(removed_dir, 'a_msg.md'))
      assert_equal 'original delivery', Open.read(File.join(removed_dir, 'a_msg.1.md'))
      assert_equal previous_mtime, File.mtime(File.join(removed_dir, 'a_msg.md'))
    end
  end

  def test_inbox_unreadable_file_is_skipped_without_raising
    return if Process.uid.zero? # chmod 000 does not stop root

    TmpFile.with_file do |save_file|
      inbox_dir = inbox_for(save_file,
                            'a_msg.md' => 'delivered',
                            'z_locked.md' => 'locked away')
      FileUtils.chmod(0000, File.join(inbox_dir, 'z_locked.md'))

      result = nil
      assert_nothing_raised do
        result = Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)
      end

      assert_equal ['delivered'], user_tail(result, 1)
      # The unreadable file stays in place for a later retry
      locked = File.join(inbox_dir, 'z_locked.md')
      assert Open.exist?(locked)
      # Only the readable file was delivered; the locked one was not moved
      assert_equal ['a_msg.md'], Dir.glob(File.join(removed_for(save_file), '*')).collect{|f| File.basename(f) }
    end
  end

  def test_inbox_returns_chat_annotated_array
    TmpFile.with_file do |save_file|
      inbox_for(save_file, 'a_msg.md' => 'message')

      result = Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)

      assert Chat === result
      assert Chat === Chat.prepare_prompt(result, ['inbox'], save_file: save_file)
    end
  end

  # --- reserved `abort` filename ---

  def test_inbox_abort_file_aborts_inference_and_is_consumed_once
    TmpFile.with_file do |save_file|
      inbox_for(save_file, 'abort' => '')

      result = nil
      assert_raise(Aborted) do
        result = Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)
      end
      assert_nil result

      # consumed exactly once: moved out of the inbox, into the removed dir
      assert_equal [], Dir.glob(File.join(Chat.inbox_dir(save_file), '*'))
      assert_equal ['abort'], Dir.glob(File.join(removed_for(save_file), '*')).collect{|f| File.basename(f) }

      # a second run picks up nothing new and does not raise again
      second = nil
      assert_nothing_raised do
        second = Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)
      end
      assert_equal 1, second.length
      assert_equal ['abort'], Dir.glob(File.join(removed_for(save_file), '*')).collect{|f| File.basename(f) }
    end
  end

  def test_inbox_abort_file_content_is_the_reason_and_never_reaches_the_prompt
    TmpFile.with_file do |save_file|
      inbox_for(save_file, 'abort' => 'user asked to stop because of budget')

      error = assert_raise(Aborted) do
        Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)
      end
      # the content becomes the abort reason...
      assert_include error.message, 'user asked to stop because of budget'
      # ...and is NOT delivered as a user message: nothing was appended
      assert_equal ['abort'], Dir.glob(File.join(removed_for(save_file), '*')).collect{|f| File.basename(f) }

      # the reserved name is exact: any other name aborts nothing
      inbox_for(save_file, 'abort.txt' => 'not reserved')
      result = Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)
      assert_equal ['not reserved'], user_tail(result, 1)
    end
  end

  def test_inbox_files_before_abort_are_delivered_and_consumed
    TmpFile.with_file do |save_file|
      # 'a_first' sorts before 'abort', 'z_after' sorts after it
      inbox_for(save_file,
                'z_after.md' => 'should wait for the next run',
                'a_first.md' => 'delivered before the abort',
                'abort' => 'stop now')

      # The raise happens while building the prompt, so the delivered
      # messages are lost to the caller -- that is the designed semantics:
      # files before the abort are consumed (moved) and never re-delivered.
      assert_raise(Aborted) do
        Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)
      end

      assert_equal ['z_after.md'], Dir.glob(File.join(Chat.inbox_dir(save_file), '*')).collect{|f| File.basename(f) }
      assert_equal ['a_first.md', 'abort'], Dir.glob(File.join(removed_for(save_file), '*')).sort.collect{|f| File.basename(f) }

      # the next run delivers what was left behind, and does not raise
      result = Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)
      assert_equal ['should wait for the next run'], user_tail(result, 1)
      assert_equal ['a_first.md', 'abort', 'z_after.md'], Dir.glob(File.join(removed_for(save_file), '*')).sort.collect{|f| File.basename(f) }
    end
  end

  def test_inbox_empty_abort_still_aborts_with_default_reason
    TmpFile.with_file do |save_file|
      inbox_for(save_file, 'abort' => "   \n")

      error = assert_raise(Aborted) do
        Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)
      end
      # blank content falls back to a path-qualified default reason
      assert_include error.message, 'Inbox abort'
      assert !error.message.include?('whitespace only reason')
      assert_equal ['abort'], Dir.glob(File.join(removed_for(save_file), '*')).collect{|f| File.basename(f) }
    end
  end

  def test_inbox_non_abort_files_behave_as_before_around_an_abort
    TmpFile.with_file do |save_file|
      # Regression shape of the whole previous behaviour, with no abort
      # file present: sorting, mtime preservation and consume-once are
      # untouched by the reserved-name handling.
      inbox_dir = inbox_for(save_file,
                            'z_third.md' => 'a file whose name merely starts with abort',
                            'b_second.md' => 'second',
                            'a_first.md' => 'first')

      result = Chat.prepare_prompt(base_messages, ['inbox'], save_file: save_file)
      # sorted pickup order is preserved, and no prefix of 'abort' is treated
      # as the reserved filename
      assert_equal ['first', 'second', 'a file whose name merely starts with abort'], user_tail(result, 3)
      assert_equal [], Dir.glob(File.join(inbox_dir, '*'))
    end
  end

  def test_inbox_composes_with_shorten_tools_epoch_increment_in_both_orders
    messages = Chat.setup([
      { role: 'user', content: 'long ' * 2000 },
      { role: 'assistant', content: 'answer' },
      { role: 'user', content: 'question' },
    ])

    TmpFile.with_file do |save_file|
      inbox_for(save_file, 'a_msg.md' => 'injected notice')

      inbox_first = Chat.prepare_prompt(messages, ['inbox', 'shorten_tools_epoch_increment'], save_file: save_file)
      assert Chat === inbox_first
      assert_equal 'injected notice', inbox_first.last[:content]
      assert_equal 'user', inbox_first.last[:role].to_s

      inbox_for(save_file, 'b_msg.md' => 'second notice')
      inbox_last = Chat.prepare_prompt(messages, ['shorten_tools_epoch_increment', 'inbox'], save_file: save_file)
      assert Chat === inbox_last
      assert_equal 'second notice', inbox_last.last[:content]
    end
  end

  def test_prepare_prompt_forwards_save_file_only_to_strategies_that_accept_it
    # A single-argument strategy must not see (nor choke on) the new keyword.
    assert_nothing_raised do
      Chat.prepare_prompt(base_messages, ['shorten_tools'], save_file: 'unused.chat')
    end
  end

  # The registered-proc form still receives only the prompt (documented
  # behavior), and does not break when save_file is forwarded.
  def test_prepare_prompt_registered_proc_ignores_save_file
    Chat::REGISTERED_STRATEGIES['probe_strategy'] = ->(messages) { messages }
    TmpFile.with_file do |save_file|
      assert_nothing_raised do
        result = Chat.prepare_prompt(base_messages, ['probe_strategy'], save_file: save_file)
        assert_equal 1, result.length
      end
    end
  end

  # prompt_strategies is extracted (deleted) from options inside
  # Backend#ask; chain_tools must re-thread it like save_file so a
  # user-specified list applies to tool-call re-entry rounds too, instead of
  # degrading to DEFAULT_CONTEXT_STRATEGY on round 2+.
  def test_prompt_strategies_survive_tool_call_re_entry
    probe_calls = []
    Chat::REGISTERED_STRATEGIES['probe_strategy'] = ->(messages) { probe_calls << messages.dup; messages }

    client = TestClients.anthropic_client('backends/anthropic_tool_use', 'backends/anthropic')
    assert_equal 2, client.responses.length

    LLM::Anthropic.ask 'user: call the tool', tools: [{ type: 'custom', name: 'get_current_temperature', description: 'w', input_schema: { type: 'object' } }],
                       client: client, persist: false, prompt_strategies: 'probe_strategy' do |name, arguments|
      'It is raining.'
    end

    assert_equal 2, client.calls.length, 'expected a tool-call round plus a final answer round'
    assert_equal 2, probe_calls.length, 'user prompt_strategies must apply on every round, re-entry included'
  end

  # The strategy list resolution that the ask cache digest relies on:
  # explicit option, then config/env, then the default.
  def test_prompt_strategy_list_resolution
    # Resolved in the native form prepare_prompt consumes (the string is
    # split into names there); the helper only resolves the fallback.
    assert_equal %w(declare_intent context_projection inbox),
                 Chat.prompt_strategy_list({})
    assert_equal 'inbox',
                 Chat.prompt_strategy_list({ prompt_strategies: 'inbox' })
    assert_equal %w(inbox),
                 Chat.prompt_strategy_list({ prompt_strategies: %w(inbox) })

    Scout::Config.with_config do
      Scout::Config.set({ prompt_strategies: 'shorten_tools' }, :chat, :scout_ai)
      assert_equal 'shorten_tools',
                   Chat.prompt_strategy_list({})
      assert_equal 'inbox',
                   Chat.prompt_strategy_list({ prompt_strategies: 'inbox' }),
                   'the explicit option wins over the configuration'
    end
  end

  # The strategy list resolution feeds the ask persist digest: a request
  # prepared under one behavioural configuration must produce a different
  # digest than the same request under another.
  def test_ask_digest_distinguishes_strategy_configuration
    assert_not_equal Chat.prompt_strategy_list({}),
                     Chat.prompt_strategy_list({ prompt_strategies: 'none' })
  end

  # --- declare_intent: behavioural annotation projected onto tools -------

  def intent_tool_entries
    {
      'workflow_task' => [Object.new,
                           {name: 'workflow_task', description: 'd',
                            parameters: {type: 'object', properties: {'path' => {type: 'string'}}, required: [:path]}}],
      'mcp_tool' => [proc {},
                      {name: 'mcp_tool', description: 'd', type: 'function',
                       function: {name: 'mcp_tool', description: 'd',
                                  parameters: {'type' => 'object',
                                               'properties' => {'q' => {'type' => 'string'}},
                                               'required' => ['q']}}}],
      'provider_tool' => {'type' => 'function',
                          'function' => {'name' => 'provider_tool', 'description' => 'd',
                                         'parameters' => {'type' => 'object', 'properties' => {}, 'required' => []}}},
      'bare_task' => [Object.new, {name: 'bare_task', description: 'd'}]
    }
  end

  def test_declare_intent_adds_required_parameter_to_every_definition_shape
    tools = intent_tool_entries
    messages = base_messages
    result = Chat.declare_intent(messages, tools)

    assert_same messages, result, 'the prompt passes through unchanged'

    wf = tools['workflow_task'][1][:parameters]
    assert_equal %w(intent path).sort, wf[:properties].keys.map(&:to_s).sort
    assert_equal %w(intent path).sort, wf[:required].map(&:to_s).sort

    # provider-JSON shapes: the existing string-keyed levels are extended,
    # not forked (one "properties" key in the serialized schema).
    mcp = tools['mcp_tool'][1][:function][:parameters]
    assert_equal %w(intent q).sort, mcp[:properties].keys.map(&:to_s).sort
    assert_equal %w(intent q).sort, mcp[:required].map(&:to_s).sort
    assert_equal 1, mcp.to_json.scan('"properties"').length

    provider = tools['provider_tool'][:function][:parameters]
    assert_equal ['intent'], provider[:properties].keys.map(&:to_s)
    assert_equal ['intent'], provider[:required].map(&:to_s)

    # a definition without parameters gets a minimal object schema
    bare = tools['bare_task'][1]
    assert_equal 'object', bare[:parameters][:type].to_s
    assert_equal ['intent'], bare[:parameters][:properties].keys.map(&:to_s)
  end

  def intent_definition_signature(entry)
    definition = Array === entry ? entry[1] : entry
    function = definition[:function]
    function = definition unless Hash === function
    parameters = function[:parameters]
    [parameters[:properties].keys.map(&:to_s).sort, parameters[:required].map(&:to_s).sort]
  end

  def test_declare_intent_is_idempotent
    tools = intent_tool_entries
    Chat.declare_intent(base_messages, tools)
    before = tools.values.map { |entry| intent_definition_signature(entry) }
    Chat.declare_intent(base_messages, tools)
    assert_equal before, tools.values.map { |entry| intent_definition_signature(entry) }
  end

  def test_prepare_prompt_passes_tools_to_strategies
    seen = []
    Chat::REGISTERED_STRATEGIES['tools_probe'] = ->(prompt, tools: nil) { seen << tools; prompt }
    tools = intent_tool_entries
    begin
      Chat.prepare_prompt(base_messages, ['tools_probe', 'declare_intent'], {}, tools: tools)
      assert_same tools, seen.first, 'strategies that declare tools: receive the tools hash they were given'
      assert tools['workflow_task'][1][:parameters][:properties].keys.map(&:to_s).include?('intent'),
             'declare_intent runs through prepare_prompt'
    ensure
      Chat::REGISTERED_STRATEGIES.delete('tools_probe')
    end
  end

  # Strategy dispatch compatibility: only an explicit tools: keyword opts in
  # to the tool definitions. Every other parameter shape is called with the
  # prompt only, exactly as before tools were available.
  def test_strategy_dispatch_is_based_on_explicit_tools_parameter
    calls = []
    strategies = {
      'legacy_one_arg'    => ->(prompt) { calls << [:one_arg]; prompt },
      'optional_param'    => ->(prompt, threshold = 100) { calls << [:optional, threshold]; prompt },
      'keyword_param'     => ->(prompt, max_chars: 800) { calls << [:keyword, max_chars]; prompt },
      'keyword_rest'      => ->(prompt, **options) { calls << [:rest, options]; prompt },
      'tools_keyword'     => ->(prompt, tools: nil) { calls << [:tools, tools]; prompt },
      'tools_and_other'   => ->(prompt, tools: nil, max_chars: 800) { calls << [:tools_other, tools, max_chars]; prompt }
    }
    names = strategies.keys
    tools = intent_tool_entries
    messages = base_messages
    begin
      Chat::REGISTERED_STRATEGIES.merge!(strategies)
      result = Chat.prepare_prompt(messages, names, {}, tools: tools)
      assert_same messages, result
    ensure
      names.each { |name| Chat::REGISTERED_STRATEGIES.delete(name) }
    end

    assert_equal [:one_arg], calls[0]
    assert_equal [:optional, 100], calls[1],
      'an optional positional parameter must not receive the tools hash'
    assert_equal [:keyword, 800], calls[2]
    assert_equal [:rest, {}], calls[3]
    assert_equal [:tools, tools], calls[4]
    assert_equal [:tools_other, tools, 800], calls[5]
  end

  # The Chat method fallback honours the same contract.
  def test_strategy_dispatch_for_methods_uses_explicit_tools_parameter
    Chat.define_singleton_method(:probe_method_one) { |prompt| @probe_calls << [:method_one]; prompt }
    Chat.define_singleton_method(:probe_method_tools) { |prompt, tools: nil| @probe_calls << [:method_tools, tools]; prompt }
    calls = []
    Chat.instance_variable_set(:@probe_calls, calls)
    tools = intent_tool_entries
    begin
      Chat.prepare_prompt(base_messages, ['probe_method_one', 'probe_method_tools'], {}, tools: tools)
    ensure
      Chat.singleton_class.remove_method(:probe_method_one)
      Chat.singleton_class.remove_method(:probe_method_tools)
    end
    assert_equal [:method_one], calls[0]
    assert_equal [:method_tools, tools], calls[1]
  end

  def test_default_strategies_decorate_tools
    tools = { 'one' => [Object.new,
                        {name: 'one', description: 'd',
                         parameters: {type: 'object', properties: {}, required: []}}] }
    Chat.prepare_prompt(base_messages, nil, {}, tools: tools)
    assert tools['one'][1][:parameters][:properties].key?(:intent),
           'declare_intent must be part of DEFAULT_CONTEXT_STRATEGY'
  end

  def test_local_tool_definitions_are_request_local_copies
    shared = {name: 'shared', description: 'd',
              parameters: {type: 'object', properties: {}, required: []}}
    tools = { 'shared' => [Object.new, shared] }
    local = Chat.local_tool_definitions(tools)

    refute_same shared, local['shared'][1], 'definitions must be copied'
    assert_same tools['shared'][0], local['shared'][0], 'dispatch objects are shared'

    Chat.declare_intent(base_messages, local)
    refute shared[:parameters][:properties].key?(:intent),
           'the shared canonical definition must stay untouched'
    assert local['shared'][1][:parameters][:properties].key?(:intent)
  end

  def test_tool_annotations_record_only_strategy_added_properties
    canonical = intent_tool_entries
    effective = Chat.local_tool_definitions(canonical)
    Chat.declare_intent(base_messages, effective)
    # a strategy-invented tool: its properties are execution parameters,
    # not annotations, so no delta may be recorded for it
    effective['invented'] = [proc {},
                             {name: 'invented', description: 'd',
                              parameters: {type: 'object', properties: {'x' => {type: 'string'}}}}]

    annotations = Chat.tool_annotations(canonical, effective)
    %w(workflow_task mcp_tool provider_tool bare_task).each do |name|
      assert_equal ['intent'], annotations[name].map(&:to_s), name
    end
    refute annotations.key?('invented')
  end

  # A genuine execution parameter named intent is a normal parameter: the
  # strategy must not replace its meaning, description or required status,
  # and no annotation must be recorded for it (so dispatch does not strip
  # it).
  def test_declare_intent_preserves_a_genuine_intent_parameter
    tools = {
      'genuine' => [Object.new,
                     {name: 'genuine', description: 'd',
                      parameters: {type: 'object',
                                   properties: {intent: {type: 'string', description: 'The intent of the operation'},
                                                path: {type: 'string'}},
                                   required: [:path]}}]
    }
    canonical = Chat.local_tool_definitions(tools)
    effective = Chat.local_tool_definitions(tools)
    Chat.declare_intent(base_messages, effective)

    params = effective['genuine'][1][:parameters]
    assert_equal 'The intent of the operation', params[:properties][:intent][:description],
                 'a genuine intent parameter keeps its meaning'
    assert_equal ['path'], params[:required].map(&:to_s),
                 'a genuine intent parameter keeps its required status'
    assert_equal tools['genuine'][1][:parameters][:properties],
                 canonical['genuine'][1][:parameters][:properties],
                 'the canonical parameter is untouched'
    refute Chat.tool_annotations(canonical, effective).key?('genuine'),
           'no annotation is recorded for a genuine parameter, so dispatch keeps it'
  end

  # Schemas the strategy cannot decorate safely are left untouched:
  # non-object parameter types, JSON-Schema composition and provider-native
  # tool types.
  def test_declare_intent_skips_schemas_it_cannot_decorate
    tools = {
      'array_params' => [Object.new,
                         {name: 'a', description: 'd', parameters: {type: 'array', items: {type: 'string'}}}],
      'composed' => [Object.new,
                     {name: 'c', description: 'd', parameters: {type: 'object', oneOf: [{type: 'object'}]}}],
      'native_tool' => [Object.new,
                        {name: 'web_search', description: 'd', type: 'web_search_preview'}],
      'ref_params' => [Object.new,
                       {name: 'r', description: 'd', parameters: {'$ref' => '#/components/schemas/Q'}}]
    }
    snapshot = tools.to_json
    Chat.declare_intent(base_messages, tools)
    assert_equal snapshot, tools.to_json, 'unsupported schemas are left untouched'
  end

  # Strings inside a projected definition are request-local: a strategy
  # rewriting a description in place must not touch the canonical schema.
  def test_projected_definitions_are_isolated_from_string_mutation
    tools = { 'one' => [Object.new,
                        {name: 'one', description: 'a very long description',
                         parameters: {type: 'object', properties: {}, required: []}}] }
    local = Chat.local_tool_definitions(tools)
    local['one'][1][:description].replace('short')
    assert_equal 'a very long description', tools['one'][1][:description],
                 'the canonical description survives String#replace on the projection'
  end

  # A strategy may restrict the offered tools: the projected request drops
  # the tool, the canonical registry (and therefore execution) keeps it.
  def test_strategy_can_remove_tools_from_the_request
    canonical = intent_tool_entries
    effective = Chat.local_tool_definitions(canonical)
    Chat::REGISTERED_STRATEGIES['remove_probe'] = ->(prompt, tools: nil) { tools.delete('mcp_tool'); prompt }
    begin
      Chat.prepare_prompt(base_messages, ['remove_probe'], {}, tools: effective)
    ensure
      Chat::REGISTERED_STRATEGIES.delete('remove_probe')
    end

    refute effective.key?('mcp_tool'), 'the projected request no longer offers the tool'
    assert canonical.key?('mcp_tool'), 'the canonical registry is untouched'
    assert Chat.execution_tool_definitions(canonical, effective).key?('mcp_tool'),
           'a removed tool remains executable through its canonical definition'
  end

  # Two strategies adding different annotations: both are projected onto the
  # model-facing schema and both are stripped from the executed arguments.
  def test_multiple_annotations_are_projected_and_stripped
    Chat::REGISTERED_STRATEGIES['declare_principle'] = lambda do |prompt, tools: nil|
      tools.each_value do |entry|
        definition = Array === entry ? entry[1] : entry
        next unless Hash === definition
        definition = IndiferentHash.setup(definition)
        parameters = definition[:parameters] || definition[:parameters] = { type: 'object', properties: {} }
        parameters = IndiferentHash.setup(parameters)
        properties = parameters[:properties] || parameters[:properties] = {}
        properties[:principle] = { type: 'string', description: 'The working principle applied' }
        (parameters[:required] ||= []) << :principle unless parameters[:required].map(&:to_s).include?('principle')
      end
      prompt
    end
    tools = [
      {"type" => "custom", "name" => "get_current_temperature", "description" => "w",
       "parameters" => {"type" => "object",
                        "properties" => {"location" => {"type" => "string"}},
                        "required" => ["location"]}}
    ]
    client = TestClients.anthropic_client('backends/anthropic_tool_use_multi', 'backends/anthropic')
    dispatched = nil
    result = LLM::Anthropic.ask 'user: which principle and why?',
                                tools: tools, client: client, persist: false,
                                return_messages: true,
                                prompt_strategies: 'declare_intent,declare_principle' do |_name, arguments|
      dispatched = arguments
      "It's 15 degrees and raining."
    end
    begin
      sent = client.calls.first[:tools].find { |t| (t[:name] || t['name']) == 'get_current_temperature' }
      schema = sent[:input_schema] || sent['input_schema']
      assert %w(intent principle).all? { |p| (schema[:properties] || schema['properties']).keys.map(&:to_s).include?(p) },
             'both annotations are projected onto the model-facing schema'
      assert %w(intent principle).all? { |p| (schema[:required] || schema['required']).map(&:to_s).include?(p) }

      refute_nil dispatched
      refute dispatched.keys.map(&:to_s).intersect?(['intent', 'principle']),
             'both annotations are stripped from the executed arguments'
      assert_equal 'London', dispatched[:location]

      call = Chat.print(result)
      assert call.include?('check the weather for the umbrella question')
      assert call.include?('"P06"')
    ensure
      Chat::REGISTERED_STRATEGIES.delete('declare_principle')
    end
  end

  # The same tool registry across requests: a strategy enabled in one
  # request and disabled in the next must not leak the projection into the
  # shared registry, and re-enabling must work identically.
  def test_strategy_enable_disable_per_request_keeps_registry_canonical
    tools = [
      {"type" => "custom", "name" => "get_current_temperature", "description" => "w",
       "parameters" => {"type" => "object",
                        "properties" => {"location" => {"type" => "string"}},
                        "required" => ["location"]}}
    ]
    original = tools.to_json

    client = TestClients.anthropic_client('backends/anthropic', 'backends/anthropic', 'backends/anthropic')
    LLM::Anthropic.ask 'user: weather question one', tools: tools, client: client, persist: false
    LLM::Anthropic.ask 'user: weather question two', tools: tools, client: client, persist: false,
                       prompt_strategies: 'none'
    LLM::Anthropic.ask 'user: weather question three', tools: tools, client: client, persist: false

    sent = client.calls.collect do |call|
      t = call[:tools].find { |x| (x[:name] || x['name']) == 'get_current_temperature' }
      schema = t[:input_schema] || t['input_schema']
      (schema[:properties] || schema['properties']).keys.map(&:to_s).include?('intent')
    end
    assert_equal [true, false, true], sent,
                 'the annotation follows the per-request strategy configuration'
    assert_equal original, tools.to_json,
                 'the shared registry keeps its canonical schema across requests'
  end

  # Recursive tool-call rounds: every round re-projects the canonical
  # definitions (the annotation is present in every model-facing schema and
  # stripped on every dispatch), and the recorded calls keep the original
  # arguments.
  def test_annotations_projected_and_stripped_on_every_recursive_round
    tools = [
      {"type" => "custom", "name" => "get_current_temperature", "description" => "w",
       "parameters" => {"type" => "object",
                        "properties" => {"location" => {"type" => "string"}},
                        "required" => ["location"]}}
    ]
    client = TestClients.anthropic_client('backends/anthropic_tool_use_intent',
                                          'backends/anthropic_tool_use_intent',
                                          'backends/anthropic')
    dispatched = []
    result = LLM::Anthropic.ask 'user: should i take my umbrella?',
                                tools: tools, client: client, persist: false,
                                return_messages: true do |_name, arguments|
      dispatched << arguments
      "It's 15 degrees and raining."
    end

    assert_equal 3, client.calls.length, 'two tool rounds plus the final answer'
    client.calls.each_with_index do |call, i|
      t = call[:tools].find { |x| (x[:name] || x['name']) == 'get_current_temperature' }
      schema = t[:input_schema] || t['input_schema']
      assert (schema[:properties] || schema['properties']).keys.map(&:to_s).include?('intent'),
             "round #{i}: the projected schema carries the annotation"
    end

    assert_equal 2, dispatched.length
    dispatched.each { |args| refute args.keys.map(&:to_s).include?('intent') }

    calls = Chat.print(result).scan(/check whether the caller needs an umbrella/)
    assert_equal 2, calls.length, 'both recorded calls keep the model original arguments'
  end

  # End to end through a real backend: the default strategies project the
  # annotation onto the model-facing schema, dispatch strips it before the
  # handler runs, and the recorded tool call keeps the model's original
  # arguments.
  def test_declare_intent_projects_schema_strips_dispatch_keeps_record
    tools = [
      {"type" => "custom", "name" => "get_current_temperature", "description" => "w",
       "parameters" => {"type" => "object",
                        "properties" => {"location" => {"type" => "string"},
                                         "unit" => {"type" => "string"}},
                        "required" => ["location"]}}
    ]
    client = TestClients.anthropic_client('backends/anthropic_tool_use_intent', 'backends/anthropic')

    dispatched = nil
    result = LLM::Anthropic.ask 'user: should i take my umbrella?',
                                tools: tools, client: client, persist: false,
                                return_messages: true do |name, arguments|
      dispatched = arguments
      "It's 15 degrees and raining."
    end

    sent = client.calls.first[:tools].find { |t| (t[:name] || t['name']) == 'get_current_temperature' }
    schema = sent[:input_schema] || sent['input_schema']
    assert (schema[:properties] || schema['properties']).key?('intent'),
           'the model-facing schema must carry the projected intent parameter'
    assert (schema[:required] || schema['required']).map(&:to_s).include?('intent')

    refute_nil dispatched
    refute dispatched.keys.map(&:to_s).include?('intent'),
           'the execution handler must never receive the behavioural annotation'
    assert_equal 'London', dispatched[:location]

    call = Chat.print(result)
    assert call.include?('check whether the caller needs an umbrella'),
           'the recorded tool call keeps the model original arguments'
  end

  def test_declare_intent_symbol_dispatch
    tools = intent_tool_entries
    Chat.prepare_prompt(base_messages, [:declare_intent], {}, tools: tools)
    assert_equal %w(intent path), tools['workflow_task'][1][:parameters][:required].map(&:to_s).sort
  end

  def test_openai_intent_wire_and_record_across_chained_calls
    definition = {'name' => 'get_current_temperature', 'description' => 'Weather',
                  'parameters' => {'type' => 'object',
                                   'properties' => {'location' => {'type' => 'string'},
                                                    'unit' => {'type' => 'string'}},
                                   'required' => ['location', 'unit']}}
    response = JSON.parse(TestFixtures.fixture('backends/openai_chat_tool_call').to_json)
    function = response.dig('choices', 0, 'message', 'tool_calls', 0, 'function')
    function['arguments'] = JSON.parse(function['arguments']).merge('intent' => 'check temperature').to_json
    client = FakeOpenAIChatClient.new(response, TestFixtures.fixture('backends/openai_chat'))
    dispatched = []
    result = LLM::OpenAI.ask 'user: check the weather', tools: [definition],
                              client: client, persist: false, return_messages: true,
                              prompt_strategies: [:declare_intent] do |_name, args|
      dispatched << args
      '15 degrees'
    end

    assert_equal 2, client.calls.length
    client.calls.each do |request|
      schema = request[:tools].first[:function][:parameters]
      assert schema[:properties].keys.map(&:to_s).include?('intent')
      assert schema[:required].map(&:to_s).include?('intent')
    end
    assert_equal 1, dispatched.length
    assert_equal 'London', dispatched.first[:location]
    refute dispatched.first.keys.map(&:to_s).include?('intent')
    assert_includes Chat.print(result), 'check temperature'
    refute definition['parameters']['properties'].keys.map(&:to_s).include?('intent')
  end

  def test_generic_annotations_are_logged_and_stripped_before_dispatch
    definition = LLM.tool_definition('probe', 'Probe', {
      path: {type: 'string'}, intent: {type: 'string'}
    }, envelope: false)
    dispatched = []
    handler = proc { |_name, args| dispatched << args; 'done' }
    tools = {'probe' => [handler, definition]}
    annotations = {'probe' => %w[purpose confidence notes optional_note absent]}
    original_arguments = {
      'path' => '/example', 'intent' => 'genuine execution parameter',
      'purpose' => 'inspect the result', 'confidence' => false,
      'notes' => "first\nsecond", 'optional_note' => nil
    }
    calls = [{'id' => 'annotation-probe', 'function' => {
      'name' => 'probe', 'arguments' => original_arguments.to_json
    }}]
    high_logs, medium_logs = [], []
    old_high, old_medium = Log.method(:high), Log.method(:medium)
    Log.define_singleton_method(:high) { |s| high_logs << s.to_s }
    Log.define_singleton_method(:medium) { |s| medium_logs << s.to_s }

    LLM.process_calls(tools, calls, annotations: annotations)

    assert_equal 1, dispatched.size
    assert_equal %w[intent path], dispatched.first.keys.map(&:to_s).sort
    assert_equal 'genuine execution parameter', dispatched.first[:intent]
    assert_equal original_arguments, JSON.parse(calls.first['function']['arguments'])
    calling = high_logs.find { |s| s.start_with?('Calling probe (') }
    assert_not_nil calling
    assert_includes calling, 'purpose="inspect the result"'
    assert_includes calling, 'confidence=false'
    assert_includes calling, 'notes="first\nsecond"'
    assert_includes calling, 'optional_note=null'
    assert_not_include calling, "\n"
    assert medium_logs.any? { |s| s.include?('Tool annotations not supplied: probe annotation-probe: absent') }

    # No projected schema additions: preserve the normal call log and args.
    high_logs.clear
    medium_logs.clear
    plain = [{'id' => 'plain-probe', 'name' => 'probe',
              'arguments' => {'path' => '/example', 'intent' => 'real'}}]
    LLM.process_calls(tools, plain)
    assert_equal 'real', dispatched.last[:intent]
    assert_not_include high_logs.find { |s| s.start_with?('Calling probe (') }, 'annotations:'
    assert medium_logs.none? { |s| s.include?('Tool annotations not supplied:') }
  ensure
    Log.define_singleton_method(:high, old_high) if old_high
    Log.define_singleton_method(:medium, old_medium) if old_medium
  end
end
