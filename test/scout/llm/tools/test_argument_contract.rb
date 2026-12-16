require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/llm/tools'
require 'json'

class TestLLMArgumentContract < Test::Unit::TestCase
  module ContractFixture
    extend Workflow
    input :spec, :json, 'JSON payload', '{}', nofile: true
    input :label, :string, 'Label', 'default', nofile: true
    task :inspect_json => :json do |spec, label|
      {payload: JSON.parse(spec), label: label, input_class: spec.class.name}
    end
    export_exec :inspect_json
  end

  def call(id, args)
    {'id' => id, 'name' => 'inspect_json', 'arguments' => args}
  end

  def dispatch(calls, definition = LLM.task_tool_definition(ContractFixture, :inspect_json), **options)
    LLM.process_calls({'inspect_json' => [ContractFixture, definition]}, calls, **options)
      .select { |m| m[:role].to_s == 'function_call_output' }
      .map { |m| JSON.parse(m[:content]) }
  end

  def test_structured_json_and_legacy_strings_reach_same_native_contract
    definition = LLM.task_tool_definition(ContractFixture, :inspect_json)
    assert_equal %w[array object string], definition[:parameters][:properties][:spec][:oneOf].map { |s| s[:type].to_s }.sort
    result = dispatch([call('1', {'spec' => {'x' => [1, false]}}),
                       call('2', {'spec' => '{"x":[1,false]}'}),
                       call('3', {'spec' => [1, 2]})], definition)
    assert result.none? { |r| r['error'] }, result.inspect
    assert_equal JSON.parse(result[0]['content']), JSON.parse(result[1]['content'])
    assert_equal 'String', JSON.parse(result[0]['content'])['input_class']
    assert_equal [1, 2], JSON.parse(result[2]['content'])['payload']
  end

  def test_unknown_argument_is_a_per_call_error_not_a_workflow_error
    failed, good = dispatch([call('1', {'specs' => {}}), call('2', {'spec' => {'x' => 3}})])
    assert failed['error'], failed.inspect
    assert_match(/Unexpected argument.*specs/, failed['content'])
    assert_match(/Accepted arguments:.*spec/, failed['content'])
    assert_nil failed['step']
    assert_nil good['error'], good.inspect
    assert_equal({'x' => 3}, JSON.parse(good['content'])['payload'])
  end

  def test_annotations_and_pinned_defaults_keep_their_contract
    definition = LLM.task_tool_definition(ContractFixture, :inspect_json, ['spec', 'label=pinned'])
    result = dispatch([call('1', {'spec' => [], 'label' => 'override', 'intent' => 'inspect'})],
                      definition, annotations: {'inspect_json' => ['intent']}).first
    assert_nil result['error'], result.inspect
    assert_equal 'pinned', JSON.parse(result['content'])['label']
  end

  def test_non_object_and_malformed_json_do_not_abort_siblings
    results = dispatch([call('1', '[1]'), call('2', '{broken'), call('3', '{}')])
    assert results[0]['error']
    assert results[1]['error']
    assert_nil results[2]['error']
  end

  def test_open_schema_is_not_treated_as_closed
    assert_nil LLM.tool_argument_error('open', {'additional' => 2}, {parameters: {properties: {}}})
  end

  def test_native_job_still_ignores_extra_parameters
    result = ContractFixture.job(:inspect_json, spec: '{"x":1}', unrelated: 'ok').exec
    assert_equal({'x' => 1}, result[:payload])
  end
end
