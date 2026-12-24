require_relative "../lib/platform"
require_relative "../lib/output"
require_relative "../lib/cli"
require_relative "../lib/store"
require_relative "../lib/summary"
require_relative "../lib/agents"
require_relative "../lib/codex"
require_relative "../lib/capture"
require_relative "../lib/watch"
require_relative "../lib/layout"
require_relative "../lib/restore"

app = Rz.new
begin
  app.run(ARGV)
rescue StandardError => error
  app.box("ERROR", [error.message], true)
  exit 1
end
