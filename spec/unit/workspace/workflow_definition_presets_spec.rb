require "spec_helper"
require "json"
require "digest"

# R24's guard: a definition with no import: anywhere reads exactly as it did before imports existed. Each shipped
# preset's file digest, resolved digest, checked hash (as canonical JSON), problems and warnings are pinned here;
# a change to a preset's file updates its pin on purpose.
RSpec.describe Workspace::WorkflowDefinition do
  pins = {
    "bugfix" => {sha256: "0809245135af9b3d3bb4715a8f660b4edabf7d196617bc17e8eed800a5fc532a", resolved_sha256: "0809245135af9b3d3bb4715a8f660b4edabf7d196617bc17e8eed800a5fc532a", to_h: "f67c1cfbafe5018c2f557010fd64564e667af25bb6deb8b34cfe2827d7ebe195"},
    "deliver" => {sha256: "1765ae7233429c329c0fb39186095e1d6af6ccb513e7d773930369d553c743b3", resolved_sha256: "8d71f20936aa47846bad34bc478ff0c5d747f0a1ccbdd545c475a3e04eb12568", to_h: "7b672256c736793bfdfc285ba165d441f034f6e4055289578e8da4ee76f65b4a"},
    "explore-parallel" => {sha256: "55d2085d2fd45d5caae5356c847a66f7f961ade405b507b273cd6a6b3f072e0b", resolved_sha256: "55d2085d2fd45d5caae5356c847a66f7f961ade405b507b273cd6a6b3f072e0b", to_h: "037fa990ee86f5eeab630d2a18a583b4a26545a93f99868e076b4d7d8daa0eac"},
    "explore-to-queue" => {sha256: "11d32f8991b3dd12a3daba896ca7fc3e0b40352024aeb6c23a0b427a3c055ad6", resolved_sha256: "592ea39473980866dd80c925288705533049acf3c7b5a95f1592ae076dab9e4e", to_h: "9f78daa00d029cd0e06ce3c2639b9b2f5f7b4476d3fcf04c8210b1b244ac76f7"},
    "explore" => {sha256: "0c9103d9fd3a39c92cafb2a04b11b801793ed3941f810538ba4be1a9fa02f3ae", resolved_sha256: "0c9103d9fd3a39c92cafb2a04b11b801793ed3941f810538ba4be1a9fa02f3ae", to_h: "546c52d5747ccba4ba40c3219df144c0b4ad771e89f1c0d736f2ce42fbacb17e"},
    "investigate" => {sha256: "d8f97197f6618be2d906398c9b56ddb602140d1073aa45de54f1840f3261c71f", resolved_sha256: "d8f97197f6618be2d906398c9b56ddb602140d1073aa45de54f1840f3261c71f", to_h: "2e7f41928cd67fe6de2a63b94091fb7e065cf100d151c4bdd462156746155269"},
    "pr-feedback" => {sha256: "27e91ea82aa69eb511365150c3bea1675514eca5429087e4c0291bf60ef65c0f", resolved_sha256: "27e91ea82aa69eb511365150c3bea1675514eca5429087e4c0291bf60ef65c0f", to_h: "6be46da8d4d4f11c393ba887947c58a24a925a4f7fb0287f495e852adbabe1e3"},
    "rpiv-auto-approve-v2" => {sha256: "343a4cc1f020aae34ad33e50ee7b6790a10ed45df5b863683f7b8f7224650e47", resolved_sha256: "35369d10dd616856ceb2871f5856f7ea2fab5519334cc4216ca67a7a2d51d3ae", to_h: "cfc22dabebfce0ceaff57d7f9d05d0a208f1f4af3cf84f628dc3d8a7abf5db39"},
    "rpiv-auto-approve" => {sha256: "2fa857d395e5679ac280723381e8635cbfd7baf1d78153d8ed8052760dcb1d1b", resolved_sha256: "eb40d4da3ac1051821f06053b6982b891527a2b8a9fb9f62b0dc66b014ac86f6", to_h: "e756fbf1fc1266176a363bdb66cf5ebe6e6e183e8b31d7c2bcf79231086f97ab"},
    "rpiv" => {sha256: "69edfbfa525406b80090106941b15d9020f4217099a7e66c99241a1134ece3b0", resolved_sha256: "bcb29a58f6e00a93a0af043b1cd68bef9e866438c1f3d78692eec0af39347d82", to_h: "8920bf4ea78b565f1944cc07902d20a2049536274b9a793f454ddf72bf84c828"}
  }

  def canonical(value)
    case value
    when Hash then value.sort_by { |key, _| key.to_s }.to_h { |key, each| [key.to_s, canonical(each)] }
    when Array then value.map { |each| canonical(each) }
    else value
    end
  end

  it "pins every shipped preset" do
    shipped = Dir[File.join(PresetSimulation::WORKFLOWS, "*.yml")].map { |path| File.basename(path, ".yml") }

    expect(shipped).to match_array(pins.keys)
  end

  pins.each do |id, pin|
    it "reads #{id} with the pinned digests, checked hash, no problems and no warnings" do
      definition = PresetSimulation.definition(id)

      expect(definition.sha256).to eq(pin[:sha256])
      expect(definition.resolved_sha256).to eq(pin[:resolved_sha256])
      expect(Digest::SHA256.hexdigest(JSON.generate(canonical(definition.to_h)))).to eq(pin[:to_h])
      expect(definition.warnings).to eq([])
    end
  end

  %w[rpiv rpiv-auto-approve rpiv-auto-approve-v2].each do |id|
    it "checks #{id}'s plan with the step check-ids verb and no inline Ruby" do
      plan = PresetSimulation.definition(id).to_h["steps"].find { |step| step["id"] == "plan" }
      run = plan["status"]["run"]

      expect(run).to eq("workspace step check-ids --prefix R --defined requirements.md --allow-missing --plan-details")
      expect(run).not_to include("ruby")
    end
  end

  it "checks deliver's plan for every R and every AC with two step check-ids calls and no inline Ruby" do
    plan = PresetSimulation.definition("deliver").to_h["steps"].find { |step| step["id"] == "plan" }
    run = plan["status"]["run"]

    expect(run).to eq("workspace step check-ids --prefix R --defined requirements.md --plan-details && workspace step check-ids --prefix AC --defined acceptance.md --plan-details")
    expect(run).not_to include("ruby")
  end

  it "gives deliver's code_review step no lock, check, proof or failure loop of its own" do
    step = PresetSimulation.definition("deliver").to_h["steps"].find { |each| each["id"] == "code_review" }

    expect(step.values_at("uses", "status", "require", "on_fail")).to all(satisfy { |value| value.nil? || value.empty? })
  end

  it "lets rpiv-auto-approve's plan_review continue on a repeat, and no other shipped step" do
    steps = pins.keys.to_h { |id| [id, PresetSimulation.definition(id).to_h["steps"].select { |step| step["on_repeat"] }.map { |step| [step["id"], step["on_repeat"]] }] }

    expect(steps.reject { |_, found| found.empty? }).to eq("rpiv-auto-approve" => [["plan_review", "continue"]])
  end

  it "declares needs on deliver and pr-feedback only" do
    declared = pins.keys.to_h { |id| [id, PresetSimulation.definition(id).to_h["needs"]] }.compact

    expect(declared).to eq(
      "deliver" => {"programs" => ["gh"], "remotes" => ["origin"]},
      "pr-feedback" => {"programs" => ["gh"]}
    )
  end
end
