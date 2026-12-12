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
end
