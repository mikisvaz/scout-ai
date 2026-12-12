require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')

class TestToolExceptionEnvelope < Test::Unit::TestCase
  def exception_at_depth(depth)
    RuntimeError.new('example failure').tap do |error|
      error.set_backtrace(['workflow.rb:12'] + Array.new(depth, 'default.rb:364:in chain_tools'))
    end
  end

  def call_for(handler)
    definition = LLM.tool_definition('probe', 'Probe', {}, envelope: false)
    calls = [{'id' => 'call_probe', 'name' => 'probe', 'arguments' => {}}]
    result = LLM.process_calls({'probe' => [handler, definition]}, calls)
    JSON.parse(result.last[:content])
  end

  def test_exception_envelope_does_not_grow_with_depth
    short = call_for(proc { exception_at_depth(2) })
    deep = call_for(proc { exception_at_depth(2000) })
    assert_equal 'error', deep['error']
    assert_equal short['content'], deep['content']
    refute deep.key?('stack')
    body = JSON.parse(deep['content'])
    assert_equal 'example failure', body['exception']
    assert_equal 'RuntimeError', body['exception_class']
    assert_match(/workflow.rb:12/, body['exception_line'])
    assert_operator deep.to_json.bytesize, :<, 1024
  end

  def test_legacy_callback_error_is_bounded
    result = LLM.tool_response({'id' => 'call_probe', 'name' => 'probe', 'arguments' => {}}) do
      raise exception_at_depth(2000)
    end
    body = JSON.parse(result[:content])
    assert_equal 'example failure', body['exception']
    refute body.key?('stack')
    assert_operator result.to_json.bytesize, :<, 1024
  end

  def test_oversized_success_does_not_generate_backtrace
    previous = LLM.max_content_length
    LLM.max_content_length = 1024
    result = call_for(proc { 'x' * 4096 })
    assert_equal 'truncated', result['error']
    refute result.key?('stack')
    body = JSON.parse(result['content'])
    refute body.key?('stack')
    assert_match(/executed successfully/, body['exception'])
  ensure
    LLM.max_content_length = previous
  end
end
