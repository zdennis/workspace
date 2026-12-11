# frozen_string_literal: true

require "spec_helper"
require_relative "../../../lib/workspace/review_branch_moved"

RSpec.describe Workspace::ReviewBranchMoved do
  describe ".call" do
    def moved(stored:, fresh:)
      described_class.call(stored: stored, fresh: fresh)
    end

    def reading(remote: "origin", ref: "refs/heads/main", sha: "a" * 40)
      {"remote" => remote, "ref" => ref, "sha" => sha}
    end

    it "sees no move when both readings are the same" do
      expect(moved(stored: reading, fresh: reading)).to eq(
        moved: false, before: "a" * 40, after: "a" * 40, remote: "origin", ref: "refs/heads/main", problem: nil
      )
    end

    it "checks nothing when the stored reading is absent, as an attempt older than record_remote has none" do
      answer = moved(stored: nil, fresh: reading(sha: "b" * 40))
      expect(answer).to eq(
        moved: false, before: nil, after: "b" * 40, remote: "origin", ref: "refs/heads/main", problem: nil
      )
    end

    it "checks nothing when the stored reading is unread" do
      answer = moved(stored: {"unread" => "unreachable"}, fresh: reading(sha: "b" * 40))
      expect(answer).to eq(
        moved: false, before: nil, after: "b" * 40, remote: "origin", ref: "refs/heads/main", problem: nil
      )
    end

    it "answers a problem, never a move, when the fresh read is unread" do
      answer = moved(stored: reading(sha: "a" * 40), fresh: {"unread" => "unreachable"})
      expect(answer).to eq(
        moved: false, before: "a" * 40, after: nil, remote: "origin", ref: "refs/heads/main",
        problem: "the remote could not be read (unreachable)"
      )
    end

    it "carries the unread reason of the fresh read into the problem" do
      answer = moved(stored: reading(sha: "a" * 40), fresh: {"unread" => "no_remote"})
      expect(answer.fetch(:problem)).to eq("the remote could not be read (no_remote)")
      expect(answer.fetch(:moved)).to be(false)
    end

    it "sees a move when the readings name a different remote" do
      answer = moved(stored: reading(remote: "origin"), fresh: reading(remote: "upstream"))
      expect(answer.fetch(:moved)).to be(true)
      expect(answer).to include(before: "a" * 40, after: "a" * 40, remote: "upstream", ref: "refs/heads/main", problem: nil)
    end

    it "sees a move when the readings name a different ref" do
      answer = moved(stored: reading(ref: "refs/heads/main"), fresh: reading(ref: "refs/heads/pu"))
      expect(answer.fetch(:moved)).to be(true)
      expect(answer).to include(remote: "origin", ref: "refs/heads/pu")
    end

    it "sees a move when the sha differs" do
      answer = moved(stored: reading(sha: "a" * 40), fresh: reading(sha: "b" * 40))
      expect(answer.fetch(:moved)).to be(true)
      expect(answer).to include(before: "a" * 40, after: "b" * 40)
    end

    it "sees a move when the remote gained a head where the stored reading had none" do
      answer = moved(stored: reading(sha: nil), fresh: reading(sha: "b" * 40))
      expect(answer.fetch(:moved)).to be(true)
      expect(answer).to include(before: nil, after: "b" * 40)
    end

    it "sees a move when the remote lost its head" do
      expect(moved(stored: reading(sha: "a" * 40), fresh: reading(sha: nil)).fetch(:moved)).to be(true)
    end

    it "checks nothing when the stored reading is junk, never raising" do
      ["", "origin", 42, [], {"remote" => "origin"}].each do |junk|
        expect(moved(stored: junk, fresh: reading(sha: "b" * 40)).fetch(:moved)).to be(false)
      end
    end

    it "checks nothing when the fresh reading is junk, never raising" do
      [nil, "", "origin", 42, [], {"sha" => "b" * 40}].each do |junk|
        answer = moved(stored: reading(sha: "a" * 40), fresh: junk)
        expect(answer.fetch(:moved)).to be(false)
        expect(answer.fetch(:problem)).to be_nil
      end
    end

    it "checks nothing when both readings are junk, carrying what it can" do
      expect(moved(stored: "origin", fresh: 42)).to eq(
        moved: false, before: nil, after: nil, remote: nil, ref: nil, problem: nil
      )
    end

    it "treats an unread stored reading as no baseline even when the fresh read is unread too" do
      answer = moved(stored: {"unread" => "unreachable"}, fresh: {"unread" => "unreachable"})
      expect(answer).to eq(
        moved: false, before: nil, after: nil, remote: nil, ref: nil, problem: nil
      )
    end

    it "checks nothing when a fresh unread read has no baseline either" do
      answer = moved(stored: nil, fresh: {"unread" => "unreachable"})
      expect(answer.fetch(:moved)).to be(false)
      expect(answer.fetch(:problem)).to be_nil
    end

    it "carries the stored reading's remote and ref when the fresh one cannot be read as a reading" do
      answer = moved(stored: reading(remote: "origin", ref: "refs/heads/main"), fresh: [])
      expect(answer).to include(remote: "origin", ref: "refs/heads/main", before: "a" * 40, after: nil)
    end
  end
end
