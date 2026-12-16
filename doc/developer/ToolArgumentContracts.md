# Tool argument contracts

The model-facing effective schema is the contract at `LLM.process_calls`.
After removing strategy annotations and before dispatch, unknown keys in a
closed schema (`additionalProperties: false`) yield an ordinary per-call
ParameterException. Other calls in the round are unaffected. A filtered
schema remains filtered; pinned defaults remain accepted and override an
explicit value, as before. Open schemas and handlers without schemas are
not closed by the adapter. Native Workflow job construction is unchanged:
shared input hashes may contain parameters irrelevant to an individual job.

A workflow input declared `:json` is advertised as a JSON object, array or
legacy encoded string. The workflow tool adapter JSON-encodes Hash and Array
values before building the job; strings pass unchanged. For an input whose
body parses JSON text, declare `nofile: true` so Task does not interpret it as
a filename. The adapter does not infer a nested JSON schema, reinterpret
ordinary text inputs or change native Ruby calls. Existing JSON-string
invocations remain supported. Provider compatibility with union schemas
should be covered by endpoint tests; no provider-specific coercion is added.
