# Callers for specs: values whose #current answers the same Workspace::CallerIdentity::Caller a real
# CallerIdentity would, without reading the process tree, so a spec never takes the agent that runs
# rspec for the caller.
module FixedCaller
  Fixed = Struct.new(:current)

  # @return [#current] a person with no `via`
  def self.person
    Fixed.new(Workspace::CallerIdentity::PERSON)
  end

  # @return [#current] an agent of the given kind in the given pane and session
  def self.agent(kind: "claude", pane: "%1", session: nil)
    via = {"kind" => kind, "pane" => pane, "session" => session}.freeze
    Fixed.new(Workspace::CallerIdentity::Caller.new(actor: "agent", via: via).freeze)
  end
end
