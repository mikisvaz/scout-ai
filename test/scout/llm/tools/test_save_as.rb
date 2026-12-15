require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/llm/tools/call'
require 'scout/llm/tools/workflow'
require 'tmpdir'

class TestWorkflowSaveAs < Test::Unit::TestCase
  def call_for(id, name, args)
    IndiferentHash.setup('id' => id, 'type' => 'function',
                          'function' => {'name' => name, 'arguments' => args.to_json})
  end

  def receipts(wf, name, calls)
    tools = {name => [wf, LLM.task_tool_definition(wf, name.to_sym)]}
    LLM.process_calls(tools, calls).select { |m| m[:role] == 'function_call_output' }
       .map { |m| JSON.parse(m[:content]) }
  end

  def test_named_persisted_results_and_relative_paths
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        wf = Module.new do
          extend Workflow
          self.name = 'NamedResultFixture'
          self.directory = Path.setup(File.join(dir, 'var/jobs/NamedResultFixture'))
          input :value, :integer
          task :analysis => :string do |value|
            Open.write(file('table.tsv'), "#ID\tValue\nx\t#{value}\n")
            value.to_s
          end
          export :analysis
        end
        job = wf.job(:analysis, nil, value: 7)
        assert !job.done?
        calls = [call_for('a', 'analysis', value: 7, save_as: 'results/a.txt'),
                 call_for('b', 'analysis', value: 7, save_as: 'results/b.txt', return_path: true)]
        a, b = receipts(wf, 'analysis', calls)
        assert_nil a['error'], a.inspect
        assert_nil b['error'], b.inspect
        assert_equal '7', a['content']
        assert_equal 'results/a.txt', a['saved_as']
        assert_equal 'results/b.txt', b['content']
        assert_equal 'results/b.txt', b['saved_as']
        assert_equal job.short_path, a['step']
        assert_equal a['step'], b['step']
        %w[a b].each do |name|
          target = "results/#{name}.txt"
          assert_equal File.binread(job.path), File.binread(target)
          assert_equal File.binread(job.info_file), File.binread(target + '.info')
          assert_equal File.binread(job.file('table.tsv')), File.binread(target + '.files/table.tsv')
          assert_equal job.load, Step.load(target).load
        end
        reply = receipts(wf, 'analysis', [call_for('c', 'analysis', value: 7, return_path: true)]).first
        assert_equal LLM.present_path(job.path), reply['content']
        assert_equal job.short_path, reply['step']
        assert_equal File.binread(job.path), File.binread(reply['content'])
        # Direct Ruby callers still obtain the original located Path.
        assert_equal job.path, LLM.call_workflow(wf, :analysis, value: 7, return_path: true)
        denied = receipts(wf, 'analysis', [call_for('d', 'analysis', value: 7, save_as: '../escape.txt')]).first
        assert denied['error'], denied.inspect
        assert_nil denied['saved_as']
        collision = receipts(wf, 'analysis', [call_for('e', 'analysis', value: 8, save_as: 'results/a.txt')]).first
        assert collision['error'], collision.inspect
        assert_equal '7', File.read('results/a.txt')
      end
    end
  end

  def test_failed_result_retention_reports_original_exception
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        wf = Module.new do
          extend Workflow
          self.name = 'FailedRetentionFixture'
          self.directory = Path.setup(File.join(dir, 'var/jobs/FailedRetentionFixture'))
          input :value, :integer
          task :analysis => :string do |value|
            raise ParameterException, 'fixture: invalid scientific input' if value < 0
            value.to_s
          end
          export :analysis
        end
        # Include a successful sibling in the same round. The failed Step
        # must preserve its own exception, not poison another result.
        first, sibling = receipts(wf, 'analysis', [
          call_for('a', 'analysis', value: -1, return_path: true),
          call_for('b', 'analysis', value: 7, return_path: true)
        ])
        assert_nil sibling['error'], sibling.inspect
        assert_equal '7', File.read(sibling['content'])
        assert first['error'], first.inspect
        assert_include first['content'], 'fixture: invalid scientific input'
        assert_include first['content'], 'ParameterException'
        assert_nil first['result_path']
        assert_nil first['saved_as']

        # A previously failed job must report the same diagnostic whether
        # the caller asks for a named copy, a path, or both.
        [false, true].each do |return_path|
          target = "results/failed-#{return_path}.txt"
          reply = receipts(wf, 'analysis', [call_for('c', 'analysis', value: -1,
                             save_as: target, return_path: return_path)]).first
          assert reply['error'], reply.inspect
          assert_include reply['content'], 'fixture: invalid scientific input'
          assert_include reply['content'], 'ParameterException'
          assert_equal first['step'], reply['step']
          assert_nil reply['result_path']
          assert_nil reply['saved_as']
          [target, target + '.info', target + '.files'].each do |path|
            refute File.exist?(path), "failed call published #{path}"
          end
        end
      end
    end
  end

  def test_live_export_is_json_without_step_metadata
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        wf = Module.new do
          extend Workflow
          self.name = 'NamedLiveFixture'
          self.directory = Path.setup(File.join(dir, 'var/jobs/NamedLiveFixture'))
          task :live => :json do
            {'value' => 3}
          end
          export_exec :live
        end
        reply = receipts(wf, 'live', [call_for('a', 'live', save_as: 'results/live.json', return_path: true)]).first
        assert_nil reply['error'], reply.inspect
        assert_equal 'results/live.json', reply['content']
        assert_equal 'results/live.json', reply['saved_as']
        assert_equal({'value' => 3}, JSON.parse(File.read('results/live.json')))
        assert_nil reply['step']
        assert !File.exist?('results/live.json.info')
        assert !File.exist?('results/live.json.files')
      end
    end
  end
end
