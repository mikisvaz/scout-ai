require 'json'

module LLM
  # The canonical chat is working history, not an exception log. In
  # particular, recursive tool chaining must not make an error grow with
  # conversation depth. Full traces belong in job diagnostics or logs.
  def self.tool_exception_content(exception)
    {exception: exception.message,
     exception_class: exception.class.name,
     exception_line: exception.backtrace&.first}.to_json
  end

  # Step#exception may decode to an Exception, a legacy string or a Hash.
  # Preserve the same error envelope as ordinary workflow tool calls.
  def self.workflow_failure_content(step, fallback = nil)
    exception = step.exception || fallback
    case exception
    when Exception then tool_exception_content(exception)
    when Hash then exception
    when String then {exception: exception}.to_json
    else
      {exception: "Job #{step.short_path} #{step.status}; no exception recorded"}.to_json
    end
  end
end
