require "spec_helper"

RSpec.describe Workspace::BundleYaml do
  def messages(text) = described_class.read(text).problems.map { |each| [each["key"], each["message"]] }

  it "reads a plain mapping" do
    result = described_class.read("a: {b: [1, off]}\n")
    expect(result.data).to eq("a" => {"b" => [1, false]})
    expect(result.problems).to eq([])
  end

  it "reads empty text as nothing, with no problem" do
    expect(described_class.read("").to_h).to eq(data: nil, problems: [])
  end

  it "refuses a key written twice, at any depth" do
    expect(messages("a:\n  - {x: 1, x: 2}\n")).to eq([["x", "is written 2 times in one mapping"]])
  end

  it "sees a key written once plain and once quoted with an escape as the same key" do
    expect(messages("hooks: 1\n\"h\\x6foks\": 2\n")).to eq([["hooks", "is written 2 times in one mapping"]])
  end

  it "refuses a merge key, bare or quoted, with a mapping or a list" do
    ["<<: {a: 1}\n", "'<<': {a: 1}\n", "<<: [{a: 1}, {b: 1}]\n"].each do |text|
      expect(messages(text)).to match([["<<", /merge keys/]])
    end
  end

  it "refuses an alias" do
    expect(messages("a: &x {b: 1}\nc: *x\n")).to match([[nil, /can't be read as YAML.*[Aa]lias/]])
  end

  it "refuses a key that is a list or has a tag" do
    expect(messages("? [hooks]\n: 1\n")).to match([[nil, /line 1: a key must be plain text/]])
    expect(messages("a: 1\n!!binary aG9va3M=: 1\n")).to match([[nil, /line 2: a key must be plain text/]])
  end

  it "refuses a second document" do
    expect(messages("a: 1\n...\nhooks: 1\n")).to match([[nil, /can't be read as YAML/]])
    expect(messages("a: 1\n...\n---\nhooks: 1\n")).to match([[nil, /more than one YAML document/]])
    expect(messages("a: 1\n---\nhooks: 1\n")).to match([[nil, /more than one YAML document/]])
  end

  it "refuses text that is not UTF-8 and text that is not YAML" do
    expect(messages("a: \xFF\n")).to eq([[nil, "is not valid UTF-8 text"]])
    expect(messages("a: [1\n")).to match([[nil, /\Acan't be read as YAML \(did not find/]])
    expect(messages("a: 1\n".encode("UTF-16LE").b)).to match([[nil, /can't be read as YAML/]])
  end
end
