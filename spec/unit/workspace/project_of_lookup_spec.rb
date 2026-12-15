# frozen_string_literal: true

require "spec_helper"

RSpec.describe Workspace::ProjectOfLookup do
  let(:member_class) { Struct.new(:workspace) }
  let(:project_class) { Struct.new(:name, :members) }
  let(:now) { [0.0] }
  let(:clock) { -> { now.first } }
  let(:projects) { [project_class.new("app", [member_class.new("app"), member_class.new(nil)])] }
  let(:builds) { [] }
  let(:factory) do
    lambda do
      builds << true
      snapshot = projects.dup
      Struct.new(:all).new(snapshot)
    end
  end

  def add_worktree
    projects.first.members << member_class.new("app.worktree-x")
  end

  it "resolves a workspace to its project and an unknown one to nil" do
    lookup = described_class.new(catalog_factory: factory, clock: clock)

    expect(lookup.call("app")).to eq("app")
    expect(lookup.call("other")).to be_nil
  end

  it "never reads again without max_age" do
    lookup = described_class.new(catalog_factory: factory, clock: clock)
    lookup.call("app")
    add_worktree
    now[0] = 1000.0

    expect(lookup.call("app.worktree-x")).to be_nil
    expect(builds.size).to eq(1)
  end

  it "reads again only once the clock passes max_age" do
    lookup = described_class.new(catalog_factory: factory, max_age: 2, clock: clock)
    lookup.call("app")
    add_worktree
    now[0] = 2.0

    expect(lookup.call("app.worktree-x")).to be_nil
    now[0] = 2.5

    expect(lookup.call("app.worktree-x")).to eq("app")
    expect(builds.size).to eq(2)
  end
end
