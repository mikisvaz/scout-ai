require 'scout/workflow'
require 'fileutils'
require_relative '../request_context'
require_relative '../sandbox'
module LLM
  # Present located paths as ordinary filesystem paths, not resource-map
  # identities. Only paths inside this working project become relative.
  def self.present_path(path, root: Dir.pwd)
    root = File.expand_path(root.to_s)
    absolute = File.expand_path(path.to_s, root)
    prefix = root.end_with?('/') ? root : root + '/'
    absolute.start_with?(prefix) ? absolute.delete_prefix(prefix) : absolute
  end

  # The export option is a tool capability, not a task input. A task which
  # already declares save_as keeps its own input contract.
  def self.workflow_save_as_option?(task_info)
    !task_info[:inputs].any? { |input| input.to_s == 'save_as' }
  end

  # Exports are confined to the current project, even if a broader grant
  # exists. Do not resolve the destination through Scout resource maps.
  def self.workflow_save_destination(value, persisted:)
    unless String === value && !value.empty? && !value.start_with?('/', '~') &&
           !value.end_with?('/') && !value.include?("\0") &&
           (value.split('/') & %w[. ..]).empty?
      raise ParameterException, 'save_as must be a project-relative filename'
    end
    root = File.realpath(Dir.pwd)
    destination = File.join(root, value)
    targets = [destination]
    targets.concat(%w[.info .files .save_as.lock].map { |suffix| destination + suffix }) if persisted
    targets.each do |target|
      decision = Sandbox.authorize_path(target, root: root, mode: :write)
      unless decision.allowed && Sandbox.inside?(decision.canonical_path, root)
        raise ParameterException, "save_as outside working project: #{value}"
      end
      if File.exist?(target) || File.symlink?(target)
        raise ParameterException, "save_as destination already exists: #{target}"
      end
    end
    destination
  end

  # Live exports have no persisted Step or sidecars. Keep their usual
  # return_path serialization when save_as is absent; named structured
  # results use JSON, and text/TSV/chat keep their native representation.
  def self.save_workflow_value(result, destination)
    bytes = case result
            when Chat then Chat.print(result)
            when TSV, String then result.to_s
            when Hash, Array, Numeric, TrueClass, FalseClass, NilClass then result.to_json
            else
              raise ParameterException, "save_as does not support live result type #{result.class}"
            end
    FileUtils.mkdir_p(File.dirname(destination))
    created = false
    begin
      File.open(destination, File::WRONLY | File::CREAT | File::EXCL, 0600) do |io|
        created = true
        io.binmode
        io.write(bytes)
      end
    rescue Exception
      File.unlink(destination) if created && File.exist?(destination)
      raise
    end
    Path.setup(destination)
  end

  # Recheck at publication, not just at dispatch: several calls in one
  # inference round can request the same name. The Step export also refuses
  # collisions and symlinks in the source tree.
  def self.save_workflow_step(job, destination)
    target = workflow_save_destination(destination, persisted: true)
    Chat.allow_read_job(job)
    job.save_as(target)
  end

  def self.scout_to_tool_input_type(type)
    type = type.to_sym
    type = :text if type == :chat
    type = :text if type == :json
    type = :string if type == :text
    type = :string if type == :select
    type = :string if type == :path
    type = :string if type == :file
    type = :number if type == :float
    type = :array if type.to_s.end_with?('_array')
    type
  end

  def self.task_tool_definition(workflow, task_name, inputs = nil)
    task_info = workflow.task_info(task_name)
    return nil if task_info.nil?

    if inputs
      names = []
      defaults = {}

      inputs.each do |i|
        if String === i && i.include?('=')
          name,_ , value = i.partition("=")
          defaults[name] = value
        else
          names << i.to_sym
        end
      end

    end


    inputs = task_info[:inputs]
    properties = inputs.inject({}) do |acc,input|
      next acc if names and not names.include?(input)
      type = task_info[:input_types][input]
      description = task_info[:input_descriptions][input]
      options = task_info[:input_options][input] || {}
      next acc if ! (names && names.include?(input)) && options && options.include?(:hidden) && options[:hidden].to_s.downcase == 'true'
      required = options[:required]
      default = task_info[:input_defaults][input]

      json_input = type.to_s == 'json'
      type = scout_to_tool_input_type(type)
      type = :array if type.to_s.end_with?('_array')

      acc[input] = if json_input
                     {oneOf: [{type: :object}, {type: :array, items: {}}, {type: :string}],
                      description: (description || '') + ' Supply a JSON object or array directly, or an encoded JSON string.'}
                   else
                     {type: type, description: description || ''}
                   end

      acc[input][:default] = default unless default.nil?

      if type == :array
        acc[input]['items'] = {type: :string}
      end

      if input_options = task_info[:input_options][input]
        if select_options = input_options[:select_options]
          select_options = select_options.values if Hash === select_options
          acc[input]["enum"] = select_options
        end
      end

      if !json_input && options && options[:file].to_s == 'true'
        acc[input] = {
          oneOf: [
            acc[input],
            {
              type: :string,
              description: 'Path to a file containing the input values'
            }
          ],
          description: description || ''
        }
      end

      acc
    end

    if workflow_save_as_option?(task_info)
      properties[:save_as] = {
        type: 'string',
        description: 'Optional project-relative filename for retaining the result. Persisted jobs include their .info and .files; live results are serialized. The destination must not exist. The original job and cache identity are unchanged.'
      }
    end

    if not workflow.exec_exports.include?(task_name.to_sym)
      properties[:return_path] = {
        type: 'boolean',
        description: 'Return the result file location instead of its contents. With save_as, return the named export. Files within the project are presented relative to it.',
        default: false
      }
      properties[:refresh] = {
        type: 'string',
        enum: ['false', 'refresh', 'deep_refresh'],
        description: 'Control whether cached results may be reused. Use "refresh" to recompute this task; use "deep_refresh" when results used by this task may also be stale and should be refreshed.',
        default: 'false'
      }
    else
      properties[:return_path] = {
        type: 'boolean',
        description: 'Return a file containing the result instead of its contents. With save_as, return the named file; otherwise use a temporary file.',
        default: false
      }
    end

    required_inputs = task_info[:inputs].select do |input|
      next false if names and not names.include?(input.to_sym)
      task_info[:input_options].include?(input) && task_info[:input_options][input][:required]
    end

    LLM.tool_definition(task_name, task_info[:description] || '', properties,
                        required: required_inputs, defaults: defaults, envelope: false)
  end

  def self.workflow_tools(workflow, tasks = nil)
    if Array === workflow
      workflow.inject({}){|tool_definitions,wf| tool_definitions.merge(workflow_tools(wf, tasks)) }

    else
      tasks = workflow.all_exports if tasks.nil?
      tasks = workflow.all_tasks if tasks.empty? && workflow.all_tasks
      tasks = [] if tasks.nil?

      tasks.inject({}){|tool_definitions,task_name|
        definition = self.task_tool_definition(workflow, task_name)
        next if definition.nil?
        tool_definitions.merge(task_name => [workflow, definition])
      }
    end
  end

  # result_options is supplied only by process_calls. It holds per-call
  # presentation/export options, never state on a memoized Step. Direct
  # Ruby callers retain the original located Path/Step return contract.
  def self.call_workflow(workflow, task_name, parameters={}, request_context: nil, result_options: nil, **keyword_parameters)
    parameters = IndiferentHash.setup((parameters || {}).merge(keyword_parameters))

    # Some models use '' for optional parameters
    parameters = IndiferentHash.setup(parameters.reject{|k,v| v == ''})

    jobname, return_path, exec_type, allow_recursive, refresh = IndiferentHash.process_options parameters, :jobname, :return_path, :exec_type, :allow_recursive, :refresh
    return_path = return_path == true || return_path.to_s == 'true'
    begin
      save_as = parameters.delete(:save_as) if parameters.include?(:save_as) && workflow_save_as_option?(workflow.task_info(task_name.to_sym))
      live = workflow.exec_exports.include?(task_name.to_sym) || exec_type.to_s == 'exec'
      destination = workflow_save_destination(save_as, persisted: !live) unless save_as.nil?
      # Native JSON inputs have historically been exposed as strings. Accept
      # structured tool arguments without changing Task#assign_inputs, ordinary
      # Ruby job calls, or non-JSON inputs. Do not double-encode old callers.
      workflow.task_info(task_name.to_sym)[:input_types].each do |name, type|
        next unless type.to_s == 'json'
        value = parameters[name]
        parameters[name] = JSON.generate(value) if Hash === value || Array === value
      end
      # Live execution must bind the current arguments, not a memoized Step
      # belonging to a content-identical file at another location.
      job = live ? workflow.job(task_name.to_sym, jobname, parameters, false) :
                   workflow.job(task_name.to_sym, jobname, parameters)
      if live
        if request_context
          job.extend(RequestContext::StepExtension)
          job.register_request_context(request_context)
        end
        result = job.exec
        return result if Exception === result
        if destination
          file = save_workflow_value(result, workflow_save_destination(save_as, persisted: false))
          result_options[:saved_as] = file if result_options
        elsif return_path
          file = TmpFile.tmp_file
          case result
          when Chat
            Open.write(file, Chat.print(result))
          else
            Open.write(file, result.to_s)
          end
        end
        if return_path
          result_options[:present_path] = true if result_options
          file
        else
          result
        end
      else
        case refresh
        when 'refresh'
          job.clean
        when 'deep_refresh'
          job.recursive_clean
        end
        raise ScoutException, 'Potential recursive call' if allow_recursive.to_s != 'true' &&
          (job.running? and job.info[:pid] == Process.pid)
        if request_context
          job.extend(RequestContext::StepExtension)
          job.register_request_context(request_context)
        end
        if result_options
          result_options[:return_path] = return_path
          result_options[:destination] = save_as unless destination.nil?
          job
        elsif destination
          job.produce
          job.join
          saved = save_workflow_step(job, save_as)
          return_path ? saved : job
        elsif return_path
          # A path is a materialized product, not a streaming result.
          job.run(:no_load)
          job.join
          Chat.allow_read_job job
          job.path
        else
          job
        end
      end
    rescue ScoutException, SystemCallError => e
      return e
    end
  end
end
