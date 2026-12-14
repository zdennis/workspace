# Workspace.build_cli resolves its caller from the real process tree. When rspec runs inside a coding
# agent that agent is an ancestor of every example, so each example's build_cli gets a fixed person
# unless the spec passes its own caller_identity: or is tagged :real_caller.
RSpec.configure do |config|
  config.before do |example|
    next if example.metadata[:real_caller]
    allow(Workspace).to receive(:build_cli).and_wrap_original do |original, **keywords|
      original.call(caller_identity: FixedCaller.person, **keywords)
    end
  end
end
