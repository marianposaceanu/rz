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

Rz.new.run(ARGV)
