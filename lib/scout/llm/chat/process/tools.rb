require_relative '../../request_context'
require_relative '../../sandbox'
require_relative '../../tools/error'

module Chat

  def self.allow_path(path)
    LLM::Sandbox.allow_path(path)
  end

  def self.allow_read_path(path)
    LLM::Sandbox.allow_read_path(path)
  end

  def self.allow_job(job)
    LLM::Sandbox.allow_job(job)
  end

  def self.allow_read_job(job)
    LLM::Sandbox.allow_read_job(job)
  end


  def self.load_workflow(workflow)
    workflow = begin
                 Kernel.const_get workflow
               rescue
                 if Scout.chats.Agent[workflow]['workflow.rb'].exists?
                   wf = Workflow.require_workflow Scout.chats.Agent[workflow]['workflow.rb'].find
                   return wf if wf.name == workflow
                   Workflow.main || Workflow.workflows.last
                 else
                   Workflow.require_workflow(workflow)
                 end
               end
  end

  def self.tasks(messages, original = nil, request_context: nil)
    jobs =  []
    new = messages.collect do |message|
      if message[:role] == 'task' || message[:role] == 'inline_task' || message[:role] == 'exec_task' || message[:role] == 'reload_task'
        info = message[:content].strip

        workflow, task  = info.split(" ").values_at 0, 1

        options = IndiferentHash.parse_options info
        jobname = options.delete :jobname

        if String === workflow
          workflow = Chat.load_workflow workflow
        end

        job = workflow.job(task, jobname, options)
        context = request_context || (original && LLM::RequestContext.fields_from(original))
        if context
          job.extend(LLM::RequestContext::StepExtension)
          job.register_request_context(context)
        end

        jobs << job unless message[:role] == 'exec_task'

        if message[:role] == 'exec_task'
          result = job.exec
          result = result.to_s if TSV === result
          result = result.to_json unless String === result
          {role: 'user', content: result}
        elsif message[:role] == 'inline_task'
          {role: 'inline_job', content: job.path.find}
        elsif message[:role] == 'reload_task'
          job.recursive_clean
          {role: 'job', content: job.path.find}
        else
          {role: 'job', content: job.path.find}
        end
      else
        message
      end
    end.flatten

    Workflow.produce(jobs) if jobs.any?

    new
  end

  def self.jobs(messages, original = nil)
    messages.collect do |message|
      if message[:role] == 'job' || message[:role] == 'inline_job'
        file = message[:content].strip

        step = Step.load file

        id = Log.truncate_string(step.short_path.sub('Default_', ''), 40)
        id = id.gsub('/','-')

        if message[:role] == 'inline_job'
          path = step.path
          path = path.find if Path === path
          {role: 'file', content: step.path}
        else

          function_name = step.full_task_name.sub('#', '-')
          function_name = step.task_name
          tool_call = {
            name: function_name,
            arguments: step.provided_inputs,
            id: id,
          }

          content = if step.done?
                      Open.read(step.path)
                    elsif step.streaming?
                      step.join
                      step.load
                    elsif step.error?
                      Log.warn "Error in job #{step.path}"
                      e = step.exception
                      if ENV['SCOUT_CHAT_JOB_EXCEPTION'] == 'true'
                        LLM.tool_exception_content(e)
                      else
                        raise e
                      end
                    end

          tool_output = {
            id: id,
            content: content
          }

          [
            {role: 'function_call', content: tool_call.to_json},
            {role: 'function_call_output', content: tool_output.to_json},
          ]
        end
      else
        message
      end
    end.flatten
  end

  def self.tools(messages)
    tool_definitions = IndiferentHash.setup({})
    introduced_workflows = []
    new = messages.collect do |message|
      role = message[:role]
      if role == 'mcp'
        url, *tools = content_tokens(message)

        if url == 'stdio'
          command = tools.shift
          mcp_tool_definitions = LLM.mcp_tools(url, command: command, url: nil, type: :stdio)
        else
          mcp_tool_definitions = LLM.mcp_tools(url)
        end

        if tools.any?
          tools.each do |tool|
            tool_definitions[tool] = mcp_tool_definitions[tool]
          end
        else
          tool_definitions.merge!(mcp_tool_definitions)
        end
        next
      elsif role == 'tool' && !message['tool_call_id']
        workflow_name, task_name, *inputs = content_tokens(message)
        workflow = require_workflow workflow_name

        inputs = nil if inputs.empty?
        inputs = [] if inputs == ['none'] || inputs == ['noinputs']

        if task_name
          definition = LLM.task_tool_definition workflow, task_name, inputs
          tool_definitions[task_name] = [workflow, definition]
        else
          tool_definitions.merge!(LLM.workflow_tools(workflow))
        end
        next
      elsif role == 'introduce'
        workflow_name = message[:content].to_s
        next if introduced_workflows.include? workflow_name
        introduced_workflows << workflow_name
        introduce_workflow workflow_name
      elsif role == 'kb'
        knowledge_base_name, *databases = content_tokens(message)
        databases = nil if databases.empty?

        knowledge_base = KnowledgeBase.load knowledge_base_name

        if knowledge_base.all_databases.empty?
          agent = LLM.load_agent knowledge_base_name
          knowledge_base = agent.knowledge_base if agent.knowledge_base && agent.knowledge_base.all_databases.any?
        end

        knowledge_base_definition = LLM.knowledge_base_tool_definition(knowledge_base, databases)
        tool_definitions.merge!(knowledge_base_definition)
        next
      elsif role == 'path_kind'
        next
      elsif role == 'clear_tools'
        tool_definitions = {}
      else
        message
      end
    end.compact.flatten
    messages.replace new
    tool_definitions
  end

  def self.require_workflow(workflow_name)
    begin
      workflow = Kernel.const_get workflow_name
      raise unless Workflow === workflow
      workflow
    rescue
      if Open.remote? workflow_name
        require 'rbbt'
        require 'scout/offsite/ssh'
        require 'rbbt/workflow/remote_workflow'
        RemoteWorkflow.new workflow_name
      else
        Workflow.require_workflow workflow_name
      end
    end
  end

  def self.introduce_workflow(workflow_name)
    workflow = require_workflow workflow_name
    raise ScoutException, "Workflow '#{workflow_name}' not found" if workflow.nil?

    user_doc = workflow.libdir.doc.user['README.md']
    skills = workflow.libdir.skills.glob('*')
    documentation = workflow.documentation

    if user_doc.exists?
      content = user_doc.read
    elsif documentation[:description]
      header = "Documentation for #{workflow_name}"
      header += ': ' + documentation[:title] if documentation[:title]

      content = <<-EOF
# #{header}

#{documentation[:description]}
      EOF
    else
      content = nil
    end

    LLM::Sandbox.allow_path(workflow.libdir.doc.user) if workflow.libdir.doc.user.exists?

    if skills.any?
      content +=<<-EOF

# Skills for #{workflow_name}

The following skill directories are made readable in the sandbox:

      EOF

      LLM::Sandbox.allow_path(workflow.libdir.skills)
      skills.each do |skill_path|
        description = begin
                        front_matter = Open.read(skill_path['SKILL.md']).scan(/^---(.*)^---/m).flatten.first.strip
                        yaml = YAML.load front_matter
                        yaml['description']
                      rescue
                        Log.exception $!
                        nil
                      end
        name = skill_path.basename.sub(/\.md$/, '')
        LLM::Sandbox.allow_read_path(skill_path)
        canonical_path = skill_path
        if description
          content += <<-EOF
- #{name} [#{skill_path}]: #{description}
          EOF
        else
          content += <<-EOF
- #{name} [#{skill_path}]
          EOF
        end
      end
    end

    {role: :user, content: content}
  end

  def self.associations(messages, kb = nil)
    tool_definitions = {}
    new = messages.collect do |message|
      role = message[:role]
      if role == 'association'
        name, path, *_ = content_tokens(message)
        kb ||= KnowledgeBase.new Scout.var.Agent.Chat.knowledge_base

        options = IndiferentHash.parse_options(message[:content])
        options[:fields] = options[:fields].split(/,\s*/) if String === options[:fields]
        options[:type] = options[:type].to_sym if String === options[:type]

        kb.register name, Path.setup(path), options

        tool_definitions.merge!(LLM.knowledge_base_tool_definition( kb, [name]))
        next
      elsif role == 'clear_associations'
        tool_definitions = {}
      else
        message
      end
    end.compact.flatten
    messages.replace new
    tool_definitions
  end

  # Property names a projected tool definition added relative to the
  # canonical one, per tool name: the behavioural annotations prompt
  # strategies put on the model-facing schema (declare_intent and kin).
  # Dispatch strips these from the model's arguments before execution
  # (LLM.process_calls, `annotations:`); the recorded tool call keeps the
  # model's original arguments for provenance and retention. Tools present
  # only in the projection are a strategy's own invention: their properties
  # are execution parameters, not annotations, so no delta is recorded.
  def self.tool_annotations(canonical, effective)
    canonical = IndiferentHash.setup(canonical || {})
    effective = IndiferentHash.setup(effective || {})
    annotations = IndiferentHash.setup({})
    effective.each do |name, entry|
      next unless canonical.key?(name)
      added = tool_property_keys(entry) - tool_property_keys(canonical[name])
      annotations[name] = added if added.any?
    end
    annotations
  end

  # Key-tolerant read of a schema level (definitions mix symbol keys from
  # the Ruby constructors with string keys from provider JSON). Deliberately
  # non-mutating: this runs on the canonical, shared definitions too.
  def self.schema_lookup(hash, key)
    return nil unless Hash === hash
    value = hash[key]
    value = hash[key.to_s] if value.nil? && hash.key?(key.to_s)
    value
  end

  def self.tool_property_keys(entry)
    definition = Array === entry ? entry[1] : entry
    return [] unless Hash === definition

    function = schema_lookup(definition, :function)
    function = definition unless Hash === function

    parameters = schema_lookup(function, :parameters)
    properties = Hash === parameters ? schema_lookup(parameters, :properties) : nil
    (Hash === properties ? properties.keys : []).map(&:to_s)
  end

  # Request-local ownership of the assembled tool definitions.
  #
  # The extracted hash mixes freshly built definitions with shared,
  # long-lived ones (the MCP server cache, the agent's tool registry).
  # Prompt strategies project the model-facing schema and are allowed to
  # mutate it, so they receive deep copies: the canonical definitions keep
  # their execution contract, and the copies are discarded with the request.
  def self.local_tool_definitions(tools)
    return tools if tools.nil?
    tools.collect do |name, entry|
      definition = Array === entry ? entry[1] : entry
      if Hash === definition
        copied = local_copy definition
        [name, Array === entry ? [entry[0], copied] : copied]
      else
        [name, entry]
      end
    end.to_h
  end

  # Full structural copy of a definition: hashes, arrays and strings are
  # copied (strings because strategies may shorten descriptions with
  # String#replace/#gsub! and the canonical must stay pristine); numbers,
  # symbols and booleans are immutable and shared. An IndiferentHash source
  # keeps its indifferent access on the copy, so consumers that rely on it
  # see the same behaviour as the canonical definition.
  def self.local_copy(value)
    case value
    when Hash
      copied = value.each_with_object({}) { |(key, item), acc| acc[key] = local_copy(item) }
      IndiferentHash.setup(copied) if value.is_a?(IndiferentHash)
      copied
    when Array
      value.map { |item| local_copy(item) }
    when String
      value.dup
    else
      value
    end
  end

  # The execution registry for a request: the canonical definitions, with
  # strategy-invented tools (present only in the projection) added. For
  # tools offered from the canonical registry, execution keeps the canonical
  # schema: strategies project the model-facing representation, not the
  # execution contract (parameter defaults, required lists and friends stay
  # authoritative in the registry). Strategy-invented tools have no canonical
  # form, so their projected definition is their execution definition.
  def self.execution_tool_definitions(canonical, effective)
    canonical = canonical || {}
    effective = effective || {}
    merged = {}
    canonical.each { |name, entry| merged[name] = entry }
    effective.each { |name, entry| merged[name] = entry unless merged.key?(name) }
    merged
  end

  def tooling
    self.select{|msg| [:introduce, :tool, :mcp, :kb, :path_kind].include?(msg[:role].to_sym) }
  end
end
