require_relative '../../request_context'
require_relative '../../sandbox'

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
                        {exception: e.message, stack: e.backtrace }.to_json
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

  def tooling
    self.select{|msg| [:introduce, :tool, :mcp, :kb, :path_kind].include?(msg[:role].to_sym) }
  end
end
