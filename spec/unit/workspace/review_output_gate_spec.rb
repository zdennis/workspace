# frozen_string_literal: true

require "spec_helper"
require_relative "../../../lib/workspace/review_output_gate"

RSpec.describe Workspace::ReviewOutputGate do
  describe ".call" do
    def gate(verdict:, text:)
      described_class.call(verdict: verdict, text: text)
    end

    it "passes an approve verdict through untouched" do
      expect(gate(verdict: "approve", text: "some reasons")).to eq(verdict: "approve", findings: [], problem: nil)
    end

    it "keeps a comment verdict whose blocking findings are kept" do
      text = "verdict text\n\n## Blocking\n\n- The login button is gone. Ask: bring it back."
      expect(gate(verdict: "comment", text: text)).to eq(
        verdict: "comment", findings: ["- The login button is gone. Ask: bring it back."], problem: nil
      )
    end

    it "resolves a comment verdict with nothing actionable to approve" do
      expect(gate(verdict: "comment", text: "I like it")).to eq(verdict: "approve", findings: [], problem: nil)
    end

    it "resolves a comment verdict whose blocking entries all lack a marker to approve" do
      text = "## Blocking\n\n- The naming is odd\n- There may be a race somewhere"
      expect(gate(verdict: "comment", text: text)).to eq(verdict: "approve", findings: [], problem: nil)
    end

    it "answers a problem for nil text, never an approval" do
      expect(gate(verdict: "approve", text: nil)).to eq(verdict: "approve", findings: nil, problem: "no_text")
      expect(gate(verdict: "comment", text: nil)).to eq(verdict: "comment", findings: nil, problem: "no_text")
    end

    it "answers a problem for text that is not valid UTF-8, never an approval" do
      text = "## Blocking\n\n- broken \xFF entry".b.force_encoding(Encoding::UTF_8)
      expect(gate(verdict: "comment", text: text)).to eq(verdict: "comment", findings: nil, problem: "bad_encoding")
      expect(gate(verdict: "approve", text: text).fetch(:problem)).to eq("bad_encoding")
    end

    it "answers a problem for a verdict word it does not know" do
      expect(gate(verdict: "reject", text: "## Blocking\n\n- Ask: fix it")).to eq(
        verdict: "reject", findings: nil, problem: "bad_verdict"
      )
    end

    describe "heading parsing" do
      matcher :keep_finding do |expected|
        match { |actual| actual.fetch(:findings).join.include?(expected) }
      end

      it "reads a markdown heading's section" do
        text = "## Blocking\n\n- Ask: fix the off-by-one\n\n## Not blocking\n\n- a note"
        expect(gate(verdict: "comment", text: text)).to keep_finding("Ask: fix the off-by-one")
      end

      it "reads a plain-line heading" do
        text = "Blocking:\n\n- Ask: fix the off-by-one\n\n## Not blocking\n\n- a note"
        expect(gate(verdict: "comment", text: text)).to keep_finding("Ask: fix the off-by-one")
      end

      it "reads a bold heading and a bold plain-line heading, without case" do
        bold = "## **Blocking**\n\n- Ask: fix the off-by-one\n\n## Not blocking\n\n- a note"
        expect(gate(verdict: "comment", text: bold)).to keep_finding("Ask: fix the off-by-one")
        plain = "**BLOCKING**\n\n- Ask: fix the off-by-one"
        expect(gate(verdict: "comment", text: plain)).to keep_finding("Ask: fix the off-by-one")
      end

      it "runs a markdown heading's section past a deeper heading" do
        text = "## Blocking\n\n### The off-by-one\n\n- Ask: fix it\n\n## Not blocking\n\n- a note"
        expect(gate(verdict: "comment", text: text)).to keep_finding("Ask: fix it")
      end

      it "ends a markdown heading's section at a heading of its own level" do
        text = "## Blocking\n\n- Ask: fix the off-by-one\n\n## Something else\n\n- Ask: not a finding"
        expect(gate(verdict: "comment", text: text)).to keep_finding("Ask: fix the off-by-one")
        expect(gate(verdict: "comment", text: text).fetch(:findings).size).to eq(1)
      end

      it "ends a plain-line heading's section at a heading of any level" do
        text = "Blocking:\n\n- Ask: fix the off-by-one\n\n### Something else\n\n- Ask: not a finding"
        expect(gate(verdict: "comment", text: text).fetch(:findings).size).to eq(1)
      end

      it "reads no findings when there is no heading" do
        text = "Blocking is a word in a sentence\n\n- Ask: not a finding"
        expect(gate(verdict: "comment", text: text)).to eq(verdict: "approve", findings: [], problem: nil)
      end

      it "ends the section at any markdown heading, even one that looks like pasted content" do
        text = "## Blocking\n\n- Ask: fix the off-by-one\n\n# frozen_string_literal: true\n\n- Ask: fix the race"
        findings = gate(verdict: "comment", text: text).fetch(:findings)
        expect(findings).to eq(["- Ask: fix the off-by-one"])
      end
    end

    describe "entries" do
      it "splits bulleted items into one finding each" do
        text = "## Blocking\n\n- Ask: fix the off-by-one\n- Ask: rename the flag\n\n## Not blocking\n\n- a note"
        findings = gate(verdict: "comment", text: text).fetch(:findings)
        expect(findings).to eq(["- Ask: fix the off-by-one", "- Ask: rename the flag"])
      end

      it "splits numbered items into one finding each, in both number styles and indented" do
        text = "## Blocking\n\n1. Ask: fix the off-by-one\n2. Ask: rename the flag"
        findings = gate(verdict: "comment", text: text).fetch(:findings)
        expect(findings).to eq(["1. Ask: fix the off-by-one", "2. Ask: rename the flag"])
        paren = "## Blocking\n\n  1) Ask: fix the off-by-one\n  2) Ask: rename the flag"
        expect(gate(verdict: "comment", text: paren).fetch(:findings)).to eq(
          ["1) Ask: fix the off-by-one", "2) Ask: rename the flag"]
        )
      end

      it "resolves a comment verdict with an empty Blocking section to approve" do
        text = "## Blocking\n\n## Not blocking\n\n- a note"
        expect(gate(verdict: "comment", text: text)).to eq(verdict: "approve", findings: [], problem: nil)
      end

      it "matches a marker inside a word, so a line that merely contains one keeps its entry" do
        text = "## Blocking\n\n- UnPleased with the naming, rename the flag"
        expect(gate(verdict: "comment", text: text).fetch(:findings).size).to eq(1)
      end

      it "keeps a finding whose continuation line carries the marker" do
        text = "## Blocking\n\n- The login button is gone\n  from the header. Ask: bring it back"
        findings = gate(verdict: "comment", text: text).fetch(:findings)
        expect(findings.size).to eq(1)
        expect(findings.first).to include("Ask: bring it back")
      end

      it "keeps an entry with an Ask: marker" do
        text = "## Blocking\n\n- Ask: fix the off-by-one"
        expect(gate(verdict: "comment", text: text).fetch(:findings).size).to eq(1)
      end

      it "keeps an entry with a Suggestion: marker" do
        text = "## Blocking\n\n- Suggestion: extract the loop into a method"
        expect(gate(verdict: "comment", text: text).fetch(:findings).size).to eq(1)
      end

      it "keeps an entry with a Fix: marker" do
        text = "## Blocking\n\n- Fix: the nil deref in gate.rb"
        expect(gate(verdict: "comment", text: text).fetch(:findings).size).to eq(1)
      end

      it "keeps an entry with a Change: marker" do
        text = "## Blocking\n\n- Change: the flag name to match the other step"
        expect(gate(verdict: "comment", text: text).fetch(:findings).size).to eq(1)
      end

      it "keeps an entry with a Please marker" do
        text = "## Blocking\n\n- Please handle the empty case"
        expect(gate(verdict: "comment", text: text).fetch(:findings).size).to eq(1)
      end

      it "keeps an entry with a fenced suggestion" do
        text = "## Blocking\n\n- The loop reads badly\n\n```suggestion\n- keep\n```\n"
        expect(gate(verdict: "comment", text: text).fetch(:findings).size).to eq(1)
      end

      it "does not keep an entry whose fence line names something else" do
        text = "## Blocking\n\n- The loop reads badly\n\n```suggestions\n- drop\n```"
        expect(gate(verdict: "comment", text: text)).to eq(verdict: "approve", findings: [], problem: nil)
      end

      it "keeps an entry whose marker sits mid-sentence" do
        text = "## Blocking\n\n- The flag lies about its name. Fix: rename it"
        expect(gate(verdict: "comment", text: text).fetch(:findings).size).to eq(1)
      end
    end

    it "never keeps free text outside the section" do
      text = "Ask: fix the off-by-one\n\n## Not blocking\n\n- Ask: a note"
      expect(gate(verdict: "comment", text: text)).to eq(verdict: "approve", findings: [], problem: nil)
    end

    it "never keeps free text inside the section but outside a list item" do
      text = "## Blocking\n\nAsk: not in a list item\n\n- Ask: fix the off-by-one"
      findings = gate(verdict: "comment", text: text).fetch(:findings)
      expect(findings).to eq(["- Ask: fix the off-by-one"])
    end
  end
end
