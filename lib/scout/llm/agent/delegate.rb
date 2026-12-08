module LLM
  class Agent

    # Load one immutable template per specialist. Conversations clone this
    # template so that their current chats and start chats remain independent.
    # This is the template-resolution step of Agent#open_conversation; it is
    # kept public because callers (and tests) use it directly.
    def load_agent(agent_name, options = {})
      agent_name = normalize_social_agent_name(agent_name)
      @society ||= {}
      @society[agent_name] ||= begin
                                 agent = LLM.load_agent(agent_name, social_agent_options(options))
                                 agent
                               end
    end

    # Return a persistent specialist conversation. Conversation identifiers are
    # scoped by specialist, so Worker/work_A and Critic/work_A cannot collide.
    # `inherit` is only used when the conversation is first created.
    def load_chat(agent_name, options = {}, conversation = nil, inherit: 'tools')
      open_conversation(agent_name, conversation: conversation, inherit: inherit,
                                        options: options)
    end

    # Ask a specialist using a plain-text prompt.
    #
    # Omit the identifier to use the specialist's persistent 'default' slot.
    # Reuse an identifier to continue; use a new name for independent work.
    # The inheritance policy seeds a new conversation after the specialist's
    # own start_chat:
    #
    # - none:         no caller chat context
    # - tools:        declarative tooling from the caller's whole current chat
    # - conversation: caller context beyond its own start_chat
    # - clear_tools:  seeds like conversation; on continuation, omits earlier
    #                 tool-call/output messages from the model context
    #
    # ScoutCoder: Agent#prompt parses String input as Scout chat-file syntax.
    # Delegated prompts must instead be appended with Agent#user so role-looking
    # text such as "tool:" cannot turn into a control message or grant tools.
    def ask_agent(agent_name, prompt, conversation: nil, inherit: 'tools', options: {})
      ask_conversation(agent_name, prompt, conversation: conversation,
                                          inherit: inherit, options: options)
    end

    # Expose a deliberately narrow `ask` tool to this agent. The model can send
    # only a specialist name, a plain-text prompt, an optional persistent
    # conversation identifier, and an inheritance policy. It never receives or
    # edits the specialist's Chat object.
    def socialize(options = {})
      @other_options[:tools] ||= {}
      @society ||= {}
      social_options = social_duplicate(options || {})

      task_name = :ask
      block = Proc.new do |_name, parameters|
        begin
          agent_name, prompt, conversation, inherit = social_tool_parameters(parameters)
          ask_agent(agent_name, prompt,
                    conversation: conversation,
                    inherit: inherit,
                    options: social_options)
        rescue ScoutException => e
          e
        end
      end

      properties = {
        agent: {
          type: 'string',
          description: 'Name of the specialist agent to ask'
        },
        prompt: {
          type: 'string',
          description: 'Plain-text prompt sent as one user message to the specialist'
        },
        conversation: {
          type: 'string',
          pattern: '^[A-Za-z0-9][A-Za-z0-9_.-]*$',
          description: 'Conversation name, scoped to this caller and specialist. Omit to use the persistent default slot, not a fresh conversation. Use a new name for independent work; reuse a name to continue. Only one ask per conversation in a round: a collision rejects the delegation batch.'
        },
        inherit: {
          type: 'string',
          enum: SOCIAL_INHERIT_MODES,
          default: 'tools',
          description: "At creation: 'none' uses the specialist start_chat without caller chat context; 'tools' (default) adds declarative tooling from the caller's whole current chat; 'conversation' adds caller context beyond its start_chat. 'clear_tools' seeds like 'conversation' if new. On continuation, only 'clear_tools' changes context: it omits earlier tool-call/output messages from the model view, not the saved chat. Other modes do not reseed or update tools."
        }
      }

      description = <<-EOF
Ask a specialist and receive its text answer with delegation provenance.
Choose a new conversation name for independent work, or reuse a name for a
follow-up. Omitted names use the same persistent 'default' slot per specialist.
Use 'none' for a self-contained assignment, 'tools' to share declarative tooling,
or 'conversation' when the specialist needs the caller's investigation history.
Continue with 'clear_tools' after a completed phase when its earlier tool traces
are no longer needed; keep them when diagnosing or reviewing prior operations.
The specialist's start_chat comes first. Inheritance does not continuously sync
chats, guarantee identical runtime tools, or grant access to referenced files.
      EOF

      definition = LLM.tool_definition(task_name, description, properties,
                                       required: [:agent, :prompt])
      @other_options[:tools][task_name] = [block, definition]
    end

    # Delegate work to a specialist through a `hand_off_to_<name>` tool.
    #
    # `agent` may be any object that answers `user` (duck-typed); only
    # LLM::Agent instances can go through the conversation pipeline.
    #
    # Registration: an LLM::Agent passed here is pre-registered in
    # `@society[name] ||= agent`. @society is ALSO socialize's template
    # cache, so a pre-registered live agent becomes the template for that
    # name; the clone copies only its start_chat (plus any adopted delta),
    # so drift between the two objects is contained to their chats.
    def delegate(agent, name, description, task_name = nil, &block)
      @other_options[:tools] ||= {}
      task_name = "hand_off_to_#{name}".to_sym if task_name.nil?
      @society ||= {}
      @society[name] ||= agent if LLM::Agent === agent

      block ||= Proc.new do |_name, parameters|
        message = parameters[:message]
        new_conversation = parameters[:new_conversation]
        Log.medium "Delegated to #{agent}: " + Log.fingerprint(message)

        begin
          if LLM::Agent === agent
            # The conversation slot is derived from the delegated name and
            # sanitized like a society conversation key, so any name that can
            # name a tool can name a conversation (save.rb's conservative
            # `[^a-zA-Z0-9_-]` sanitizer, never a raise).
            slot = name.to_s.gsub(/[^a-zA-Z0-9_-]/, '_')
            slot = '_' if slot.empty?
            slot = '_' + slot unless slot =~ /\A[a-z0-9]/i

            ask_conversation(name, message,
                             conversation: slot,
                             inherit: 'none',
                             template: agent,
                             adopt: :current,
                             restart: new_conversation)
          else
            # Duck-typed objects keep the legacy direct-mutation behavior
            agent.start if new_conversation
            agent.user message
            agent
          end
        rescue ScoutException => e
          e
        end
      end

      properties = {
        message: {
          "type": :string,
          "description": "Message to pass to the agent"
        },
        new_conversation: {
          "type": :boolean,
          "description": "Erase conversation history and start a new conversation with this message",
          "default": false
        }
      }

      definition = LLM.tool_definition(task_name, description, properties,
                                       required: [:message])

      @other_options[:tools][task_name] = [block, definition]
    end
  end
end
