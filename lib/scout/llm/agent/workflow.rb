require 'scout/workflow'

module AgentWorkflow
  extend Workflow

  # Job-directory pinning (path-map leak fix, hypothesis H2).
  #
  # Workflow.directory defaults to Path.setup('var/jobs') — a RELATIVE,
  # unlocated Scout path. Task directories derived from it
  # (lib/scout/workflow/definition.rb: `directory: directory[name]`) and any
  # later Path#find on the resulting job path resolve lazily through Scout's
  # map_order, which ends at :user (~/.scout) whenever the target does not
  # exist under :current first. That sent agent-run workflow jobs to
  # ~/.scout/var/jobs while the checkout var/jobs stayed empty.
  #
  # chat_task is scout-ai's own task-declaration DSL and the single point
  # where this library derives a job directory for agent-run tasks, so the
  # pin happens here, once per workflow module, before `directory[name]`
  # is evaluated. Only the unlocated default is upgraded in place; any
  # caller that already set Workflow.directory (tests, CLI, other repos)
  # keeps its setting untouched.
  #
  # THIS IS PROBABLY WRONG
  #
  #def self.pin_workflow_job_directory!(workflow)
  #  dir = workflow.directory rescue nil
  #  return dir if dir.nil? || dir.to_s.start_with?(File::SEPARATOR)

  #  global = Workflow.directory
  #  if global.nil? || global.to_s.empty?
  #    Workflow.directory = global = Path.setup(Scout.root.find(:current))['var']['jobs']
  #  elsif !global.to_s.start_with?(File::SEPARATOR)
  #    Workflow.directory = global = Path.setup(Scout.root.find(:current))[global.to_s]
  #  end
  #  workflow.directory = global[workflow.name]
  #  workflow.directory
  #end

  helper :chat do |chat=nil|
    @chat ||= begin
                chat = recursive_inputs[:chat]
                chat = Chat.parse(chat) if String === chat
                chat = [] if chat.nil?
                Chat.setup(chat)
                chat
              end
  end

  helper :options do
    @options ||= LLM.options self.chat
  end

  helper :agent_options do |options|
    IndiferentHash.setup options.except(:agent, 'agent', :chat, 'chat')
  end

  helper :tooling do
    @tooling ||= begin
                   chat = self.chat
                   chat.remove_role(:tool) +
                     chat.remove_role(:kb) +
                     chat.remove_role(:mcp) +
                     chat.remove_role(:introduce)
                 end
  end

  helper :tooling_intro do
    self.tooling.select { |msg| msg[:role] == 'introduce' }
  end

  # Build the workflow job's own agent, anchored at creation. The layout rule
  # (`Agent.canonical_chat_file`, same as `log_agent`) and the `job` wiring
  # both happen BEFORE the first chat/start call, so the per-round auto-save
  # in Agent#chat and the restart snapshots in Agent#start are in effect from
  # the very first round, and any specialist socialized mid-round derives
  # its society layout from a real parent anchor instead of nil. The
  # `job_path_message` chooses to add a messages that informs the agent
  # about the location of the job path and it's files_directory, a useful
  # message in multi-step inference workflows but which may interfere with
  # cache mechanisms.
  helper :agent do |name = nil, chat: nil, options: nil, tooling: nil, job_path_message: true, files: nil, **kwargs|
    options = self.options if options.nil?
    tooling = self.tooling if tooling.nil?
    options = IndiferentHash.add_defaults kwargs, options

    # Resolve the workflow template, then use the same independent clone
    # mechanics as social conversations. The seed additions below remain
    # workflow policy (tooling, job messages, files, and dependent chat).
    template = LLM.load_agent name, agent_options(options)
    agent = LLM::Agent::Construction.clone_agent(template)
    agent.job = self
    agent.start_chat.follow tooling if tooling && !tooling.empty?
    agent.save_file = LLM::Agent.canonical_chat_file(files_dir, name)

    if job_path_message
      # ScoutCoder: agent.start_chat.system ... in this helper runs in the
      # JOB process (fork), not the caller's process, so any test observing
      # the system prompt must read the persisted <job>.files/<name>.chat
      # after produce, or stub the helper; in-process instrumentation placed
      # around job.produce never sees these lines.
      agent.start_chat.system <<-EOF
Your current working directory is #{Dir.pwd}. Use project-relative paths for files within it.
You are working through a workflow inference job with path #{LLM.present_path(self.path)} and files_dir #{LLM.present_path(self.files_dir)}.
      EOF

      if dependencies.any?
        agent.start_chat.system <<-EOF
This workflow job has the following dependencies:

#{rec_dependencies.collect { |dependency| LLM.present_path(dependency.path) } * "\n"}

Their input should already be incorporated, but they might have artifacts
        EOF
      end
    end

    if chat && !chat.empty?
      chat = LLM.chat(chat.dup)
      other_jobs = chat.jobs
      if other_jobs.any?
        agent.start_chat.system <<-EOF
There are other jobs found in this chat:

#{other_jobs * "\n"}
        EOF
      end
    end

    files.each do |path|
      target = file(path)
      if File.exist?(target.find)
        agent.start_chat.file target
      elsif File.exist?(path.find)
        agent.start_chat.file path
      end
    end if files

    if chat && !chat.empty?
      chat = LLM.chat(chat)
      chat.reject! { |msg| msg[:content].to_s.start_with? 'You have been assigned' }
      chat.reject! { |msg| msg[:content].to_s.start_with? 'This workflow job has the following' }
      chat.reject! { |msg| msg[:content].to_s.start_with? 'There are other jobs found in this chat' }
      agent.start_chat.follow chat
    end

    agent
  end

  helper :log_agent do |agent, agent_name=nil|
    # Delegate to the Agent#save machinery so every path that saves an agent
    # (chat_task jobs, CLI, plain agent.save) writes the identical canonical
    # layout: this agent's FULL chat at <files_dir>/<agent_name>.chat and
    # every nested conversation under
    # <files_dir>/<agent_name>.society/<agent>/<conversation>/agent.chat.
    #
    # The `agent` helper anchors the agents it builds at creation time
    # (save_file assigned there), so per-round auto-saves and restart
    # snapshots already write through it by the time we get here. This is
    # the end-of-task sweep for such agents and the fallback anchor for any
    # agent constructed directly inside the block (LLM::Agent.new), which
    # has no save_file yet. `agent_name` defaults to 'agent' and names the
    # file, never a directory: worker.chat -> worker.society, no log/ level.
    agent.save_file = LLM::Agent.canonical_chat_file(files_dir, agent_name) if agent.save_file.nil?
    agent.save

    update_info :dependencies, dependencies.collect { |dependency| dependency.path.find }
    agent
  end
end

module Workflow
  def chat_task(task_name, &block)
    # Pin the job directory of this workflow module before `directory[name]`
    # is evaluated inside `task` (see AgentWorkflow.pin_workflow_job_directory!).
    AgentWorkflow.pin_workflow_job_directory!(self) if AgentWorkflow.respond_to?(:pin_workflow_job_directory!)
    input :chat, :text, 'Chat in Scout-AI chat-file format'
    task task_name => :chat do |chat|
      begin
        # No eager mkdir: directories appear lazily when the save machinery
        # (or any other writer) actually produces a file under files_dir.
        Chat.allow_path files_dir
        response = self.instance_exec(&block)

        result = if LLM::Agent === response
          agent = response
          if agent.current_chat.last[:role].to_s != 'assistant' && !Chat.inference_limit_reached?(agent.current_chat)
            agent.chat(return_messages: true)
          else
            agent.current_chat - agent.start_chat
          end.tap { log_agent(agent) }
        elsif Hash === response
          [response]
        else
          response
        end

        Chat.project(self.short_path, result)
      rescue ScoutException
        error = { role: :assistant, content: { exception: $!, job: self.short_path }.to_json }
        Chat.project(self.short_path, [error])
      end
    end
  end

  class << self
    alias require_workflow_old require_workflow
  end

  def self.require_workflow(name, ...)
    begin
      require_workflow_old(name, ...)
    rescue => e
      begin
        wf = LLM.load_agent(name).workflow
        raise e unless wf.name.to_s == name.to_s
        wf
      rescue
        raise e
      end
    end
  end
end

class LLM::Agent
  attr_accessor :job
end
