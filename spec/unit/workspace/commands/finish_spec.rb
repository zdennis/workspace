require "tmpdir"
require "yaml"
require "json"

RSpec.describe Workspace::Commands::Finish do
  let(:tmpdir) { Dir.mktmpdir }
  let(:output) { StringIO.new }
  let(:error_output) { StringIO.new }
  let(:input) { StringIO.new }
  let(:git) { double("git") }
  let(:project_config) { double("project_config") }
  let(:kill_command) { double("kill_command") }
  let(:project_detector) { Workspace::ProjectDetector.new(state: CLITestHelpers::FakeState.new, project_config: project_config) }

  subject(:command) do
    described_class.new(
      git: git,
      project_config: project_config,
      kill_command: kill_command,
      project_detector: project_detector,
      output: output,
      error_output: error_output,
      input: input
    )
  end

  after { FileUtils.remove_entry(tmpdir) }

  let(:config_path) { File.join(tmpdir, "workspace.myproject.worktree-PROJ-123.yml") }
  let(:worktree_path) { "/path/to/worktree" }

  before do
    allow(git).to receive(:merged_into_base?).and_return(false)
    allow(kill_command).to receive(:notes_inside_worktree).and_return(nil)
    allow(kill_command).to receive(:dev_stopped).and_return(false)
    allow(kill_command).to receive(:refuse_queued_work!).and_return([])
    allow(kill_command).to receive(:force_ends_items).and_return("")
    allow(kill_command).to receive_messages(leftovers_result: nil, queue_result: nil)
    allow(project_config).to receive(:config_path_for)
      .with("myproject.worktree-PROJ-123")
      .and_return(config_path)
  end

  describe "#call" do
    it "raises error when config not found" do
      expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
        Workspace::Error, /No config found/
      )
    end

    context "with existing config" do
      before do
        File.write(config_path, YAML.dump("name" => "myproject-wt-PROJ-123", "root" => worktree_path))
      end

      it "raises error when not a worktree project" do
        allow(git).to receive(:worktree_exists?).with(worktree_path).and_return(false)

        expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
          Workspace::Error, /does not appear to be a worktree project/
        )
      end

      context "with a valid worktree" do
        before do
          allow(git).to receive(:worktree_exists?).with(worktree_path).and_return(true)
        end

        it "raises when there are changed tracked files" do
          allow(git).to receive(:changed_files_count).with(worktree_path).and_return(3)
          expect(kill_command).not_to receive(:call)

          expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
            Workspace::Error, /3 changed file\(s\)/
          )
        end

        it "raises when git cannot check status" do
          allow(git).to receive(:changed_files_count).with(worktree_path).and_return(nil)

          expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
            Workspace::Error, /couldn't read its status/
          )
        end

        context "with force: true" do
          before { allow(kill_command).to receive(:call) }

          it "finishes despite changed and unpushed work, passing force to Kill" do
            allow(git).to receive(:changed_files_count).with(worktree_path).and_return(3)
            allow(git).to receive(:worktree_branch).with(worktree_path).and_return("feature/x")
            allow(git).to receive(:upstream_branch).with(worktree_path).and_return("origin/feature/x")
            allow(git).to receive(:commits_ahead_of_upstream).with(worktree_path).and_return(2)

            command.call("myproject.worktree-PROJ-123", force: true, working_dir: tmpdir)

            expect(kill_command).to have_received(:call).with("myproject.worktree-PROJ-123",
              confirm: false, force: true, quiet: false, working_dir: tmpdir, outcome: "discarded")
          end

          it "records pushed when every commit is on its upstream" do
            allow(git).to receive(:changed_files_count).with(worktree_path).and_return(0)
            allow(git).to receive(:worktree_branch).with(worktree_path).and_return("feature/x")
            allow(git).to receive(:upstream_branch).with(worktree_path).and_return("origin/feature/x")
            allow(git).to receive(:commits_ahead_of_upstream).with(worktree_path).and_return(0)

            command.call("myproject.worktree-PROJ-123", force: true, json: true, working_dir: tmpdir)

            expect(JSON.parse(output.string)).to include("ok" => true, "outcome" => "pushed")
          end

          it "records merged when the branch is on the default branch" do
            allow(git).to receive(:changed_files_count).with(worktree_path).and_return(1)
            allow(git).to receive(:worktree_branch).with(worktree_path).and_return("feature/x")
            allow(git).to receive(:merged_into_base?).with(worktree_path, "feature/x").and_return(true)

            command.call("myproject.worktree-PROJ-123", force: true, json: true, working_dir: tmpdir)

            expect(JSON.parse(output.string)).to include("outcome" => "merged")
          end

          it "records discarded when the branch has no upstream" do
            allow(git).to receive(:changed_files_count).with(worktree_path).and_return(0)
            allow(git).to receive(:worktree_branch).with(worktree_path).and_return("feature/x")
            allow(git).to receive(:upstream_branch).with(worktree_path).and_return(nil)

            command.call("myproject.worktree-PROJ-123", force: true, json: true, working_dir: tmpdir)

            expect(JSON.parse(output.string)).to include("outcome" => "discarded")
          end

          it "records discarded on a detached HEAD instead of raising" do
            allow(git).to receive(:changed_files_count).with(worktree_path).and_return(0)
            allow(git).to receive(:worktree_branch).with(worktree_path).and_return(nil)
            allow(git).to receive(:merged_into_base?).with(worktree_path, nil).and_return(nil)
            allow(git).to receive(:upstream_branch).with(worktree_path).and_return(nil)

            command.call("myproject.worktree-PROJ-123", force: true, json: true, working_dir: tmpdir)

            expect(JSON.parse(output.string)).to include("outcome" => "discarded")
          end

          it "does not let an existing PR turn unpushed work into pushed" do
            pr = double("pull_request", find_or_create: {"outcome" => "existing", "url" => "https://github.com/org/repo/pull/1"})
            forced = described_class.new(git: git, project_config: project_config, kill_command: kill_command,
              project_detector: project_detector, pull_request: pr, output: output, error_output: error_output, input: input)
            allow(git).to receive(:changed_files_count).with(worktree_path).and_return(1)
            allow(git).to receive(:worktree_branch).with(worktree_path).and_return("feature/x")
            allow(git).to receive(:upstream_branch).with(worktree_path).and_return("origin/feature/x")
            allow(git).to receive(:commits_ahead_of_upstream).with(worktree_path).and_return(2)

            forced.call("myproject.worktree-PROJ-123", pr: true, force: true, json: true, working_dir: tmpdir)

            expect(JSON.parse(output.string)).to include("outcome" => "discarded", "pr_url" => "https://github.com/org/repo/pull/1")
          end
        end

        context "when clean" do
          before do
            allow(git).to receive(:changed_files_count).with(worktree_path).and_return(0)
            allow(git).to receive(:worktree_branch).with(worktree_path).and_return("feature/x")
          end

          it "tells the user to check out a branch when HEAD is detached" do
            allow(git).to receive(:worktree_branch).with(worktree_path).and_return(nil)
            expect(kill_command).not_to receive(:call)

            expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
              Workspace::Error, /detached HEAD.*Check out a branch first.*rerun with --force/m
            )
          end

          it "raises when the branch has no upstream, with a push hint" do
            allow(git).to receive(:upstream_branch).with(worktree_path).and_return(nil)
            expect(kill_command).not_to receive(:call)

            expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
              Workspace::Error, /push -u origin feature\/x.*rerun with --force/m
            )
          end

          context "with an upstream" do
            before do
              allow(git).to receive(:upstream_branch).with(worktree_path).and_return("origin/feature/x")
            end

            it "raises when ahead of the upstream" do
              allow(git).to receive(:commits_ahead_of_upstream).with(worktree_path).and_return(2)
              expect(kill_command).not_to receive(:call)

              expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
                Workspace::Error, /2 commit\(s\) ahead of origin\/feature\/x.*rerun with --force/m
              )
            end

            it "raises when git cannot compare with the upstream" do
              allow(git).to receive(:commits_ahead_of_upstream).with(worktree_path).and_return(nil)

              expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
                Workspace::Error, /couldn't compare/
              )
            end

            it "reports unsaved work Kill finds at removal time without suggesting --force" do
              allow(git).to receive(:commits_ahead_of_upstream).with(worktree_path).and_return(0)
              unsaved = {changed_files: 1, unpushed_commits: 0, branch: "feature/x"}
              allow(kill_command).to receive(:call)
                .and_raise(Workspace::UnsavedWorkError.new("rerun with --force", unsaved: unsaved))

              expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(Workspace::Error) { |e|
                expect(e.message).to include("1 changed file(s) and 0 unpushed commit(s) on feature/x")
                expect(e.message).not_to include("--force")
              }
            end

            it "passes quiet: true to Kill under --json" do
              allow(git).to receive(:commits_ahead_of_upstream).with(worktree_path).and_return(0)
              expect(kill_command).to receive(:call).with("myproject.worktree-PROJ-123", confirm: false, force: false, quiet: true, working_dir: tmpdir, outcome: "pushed")

              command.call("myproject.worktree-PROJ-123", json: true, working_dir: tmpdir)
            end

            it "reuses Kill for cleanup when clean and pushed" do
              allow(git).to receive(:commits_ahead_of_upstream).with(worktree_path).and_return(0)
              expect(kill_command).to receive(:call).with("myproject.worktree-PROJ-123", confirm: false, force: false, quiet: false, working_dir: tmpdir, outcome: "pushed")

              result = command.call("myproject.worktree-PROJ-123", working_dir: tmpdir)
              expect(result).to eq("myproject.worktree-PROJ-123")
            end

            context "when deciding between pushed and merged" do
              before do
                allow(git).to receive(:commits_ahead_of_upstream).with(worktree_path).and_return(0)
                allow(kill_command).to receive(:call)
              end

              it "reports merged when the branch is on the default branch" do
                allow(git).to receive(:merged_into_base?).with(worktree_path, "feature/x").and_return(true)

                command.call("myproject.worktree-PROJ-123", json: true, working_dir: tmpdir)

                expect(kill_command).to have_received(:call).with(anything, hash_including(outcome: "merged"))
                expect(JSON.parse(output.string)["outcome"]).to eq("merged")
              end

              it "reports pushed, without asking git, when HEAD turns out detached" do
                allow(git).to receive(:worktree_branch).with(worktree_path).and_return("feature/x", nil)
                expect(git).not_to receive(:merged_into_base?)

                command.call("myproject.worktree-PROJ-123", json: true, working_dir: tmpdir)

                expect(JSON.parse(output.string)["outcome"]).to eq("pushed")
              end

              it "reports pushed when the branch is not on the default branch" do
                allow(git).to receive(:merged_into_base?).with(worktree_path, "feature/x").and_return(false)

                command.call("myproject.worktree-PROJ-123", json: true, working_dir: tmpdir)

                expect(kill_command).to have_received(:call).with(anything, hash_including(outcome: "pushed"))
                expect(JSON.parse(output.string)["outcome"]).to eq("pushed")
              end

              it "reports pushed when git cannot tell (nil)" do
                allow(git).to receive(:merged_into_base?).with(worktree_path, "feature/x").and_return(nil)

                command.call("myproject.worktree-PROJ-123", json: true, working_dir: tmpdir)

                expect(JSON.parse(output.string)["outcome"]).to eq("pushed")
              end
            end

            it "has no override to skip the clean/pushed check" do
              expect { command.call("myproject.worktree-PROJ-123", discard_unpushed: true, working_dir: tmpdir) }
                .to raise_error(ArgumentError, /discard_unpushed/)
            end

            context "with --pr" do
              let(:pr_status) { instance_double(Workspace::PullRequestStatus, call: {"available" => true, "found" => false}) }
              let(:runner_calls) { [] }
              let(:runner_reply) { ["https://github.com/org/repo/pull/2\n", "", true] }
              let(:pull_request) do
                reply = runner_reply
                calls = runner_calls
                Workspace::Commands::PullRequest.new(
                  git: git, project_config: project_config, project_detector: project_detector, output: output, status: pr_status,
                  runner: ->(argv, chdir:, timeout:) {
                    calls << [argv, chdir]
                    raise Errno::ENOENT if reply.first == :missing
                    reply
                  }
                )
              end

              subject(:command) do
                described_class.new(git: git, project_config: project_config, kill_command: kill_command, project_detector: project_detector,
                  pull_request: pull_request, output: output, error_output: error_output, input: input)
              end

              before do
                allow(git).to receive(:commits_ahead_of_upstream).with(worktree_path).and_return(0)
                allow(kill_command).to receive(:call)
              end

              it "skips PR creation with a note when gh is missing" do
                allow(pr_status).to receive(:call).and_return({"available" => false, "reason" => "gh_missing"})

                command.call("myproject.worktree-PROJ-123", pr: true, working_dir: tmpdir)

                expect(output.string).to include("gh is not installed")
                expect(kill_command).to have_received(:call)
              end

              it "reuses an existing PR without creating a new one" do
                allow(pr_status).to receive(:call).with(worktree_path)
                  .and_return({"available" => true, "found" => true, "number" => 1, "url" => "https://github.com/org/repo/pull/1"})

                command.call("myproject.worktree-PROJ-123", pr: true, working_dir: tmpdir)

                expect(output.string).to include("PR already exists: https://github.com/org/repo/pull/1")
                expect(runner_calls).to be_empty
                expect(kill_command).to have_received(:call)
              end

              it "keeps the outcome pushed and reports the PR url under --json" do
                command.call("myproject.worktree-PROJ-123", pr: true, json: true, working_dir: tmpdir)

                doc = JSON.parse(output.string)
                expect(doc).to include("outcome" => "pushed", "pr_url" => "https://github.com/org/repo/pull/2")
                expect(kill_command).to have_received(:call).with(anything, hash_including(outcome: "pushed"))
              end

              it "creates a PR when none exists, without pushing" do
                command.call("myproject.worktree-PROJ-123", pr: true, working_dir: tmpdir)

                expect(output.string).to include("https://github.com/org/repo/pull/2")
                expect(runner_calls).to eq([[%w[gh pr create --fill], worktree_path]])
                expect(kill_command).to have_received(:call)
              end

              it "raises and does not clean up when gh pr create fails" do
                allow(pr_status).to receive(:call).and_return({"available" => false, "reason" => "error", "detail" => "x"})
                runner_reply.replace(["", "boom", false])

                expect { command.call("myproject.worktree-PROJ-123", pr: true, working_dir: tmpdir) }.to raise_error(
                  Workspace::Error, /Could not open a PR for 'myproject.worktree-PROJ-123': boom/
                )
                expect(kill_command).not_to have_received(:call)
              end

              it "raises with gh's own words and does not clean up when gh is not logged in" do
                runner_reply.replace(["", "gh: not authenticated\nrun gh auth login", false])

                expect { command.call("myproject.worktree-PROJ-123", pr: true, working_dir: tmpdir) }.to raise_error(
                  Workspace::Error, /Could not open a PR for 'myproject.worktree-PROJ-123': gh: not authenticated/
                )
                expect(kill_command).not_to have_received(:call)
              end

              it "skips with a note when gh vanishes between the lookup and the create" do
                allow(pr_status).to receive(:call).and_return({"available" => false, "reason" => "timeout"})
                runner_reply.replace([:missing])

                command.call("myproject.worktree-PROJ-123", pr: true, working_dir: tmpdir)

                expect(output.string).to include("gh is not installed; skipping PR creation.")
                expect(kill_command).to have_received(:call)
              end

              it "raises other errors from the pull request step as they are" do
                allow(pr_status).to receive(:call).and_return({"available" => true, "found" => false})
                allow(pull_request).to receive(:find_or_create).and_raise(Workspace::Error, "something else")

                expect { command.call("myproject.worktree-PROJ-123", pr: true, working_dir: tmpdir) }.to raise_error(Workspace::Error, "something else")
              end

              it "reports pr_url in --json for a created PR" do
                command.call("myproject.worktree-PROJ-123", pr: true, json: true, working_dir: tmpdir)

                expect(JSON.parse(output.string)).to include("pr_url" => "https://github.com/org/repo/pull/2")
              end

              it "reports pr_url in --json for an existing PR" do
                allow(pr_status).to receive(:call)
                  .and_return({"available" => true, "found" => true, "number" => 1, "url" => "https://github.com/org/repo/pull/1"})

                command.call("myproject.worktree-PROJ-123", pr: true, json: true, working_dir: tmpdir)

                expect(JSON.parse(output.string)).to include("pr_url" => "https://github.com/org/repo/pull/1")
              end

              it "reports a null pr_url in --json when gh is missing" do
                allow(pr_status).to receive(:call).and_return({"available" => false, "reason" => "gh_missing"})

                command.call("myproject.worktree-PROJ-123", pr: true, json: true, working_dir: tmpdir)

                expect(JSON.parse(output.string)).to include("pr_url" => nil)
              end

              it "reports a null pr_url in --json without --pr" do
                command.call("myproject.worktree-PROJ-123", json: true, working_dir: tmpdir)

                expect(JSON.parse(output.string)).to include("pr_url" => nil)
                expect(runner_calls).to be_empty
              end
            end
          end
        end
      end
    end

    context "with marker file auto-detection" do
      it "detects project from .workspace-project in current directory" do
        marker_dir = File.join(tmpdir, "worktree-dir")
        Dir.mkdir(marker_dir)
        File.write(File.join(marker_dir, ".workspace-project"), "myproject.worktree-PROJ-123")

        File.write(config_path, YAML.dump("name" => "myproject-wt-PROJ-123", "root" => worktree_path))
        allow(git).to receive(:worktree_exists?).with(worktree_path).and_return(true)
        allow(git).to receive(:changed_files_count).with(worktree_path).and_return(0)
        allow(git).to receive(:worktree_branch).with(worktree_path).and_return("main")
        allow(git).to receive(:upstream_branch).with(worktree_path).and_return("origin/main")
        allow(git).to receive(:commits_ahead_of_upstream).with(worktree_path).and_return(0)
        allow(kill_command).to receive(:call)

        command.call(nil, working_dir: marker_dir)

        expect(kill_command).to have_received(:call).with("myproject.worktree-PROJ-123", confirm: false, force: false, quiet: false, working_dir: marker_dir, outcome: "pushed")
      end

      it "finishes the active workspace whose root holds the directory when there is no marker" do
        state = CLITestHelpers::FakeState.new
        state["myproject.worktree-PROJ-123"] = {}
        allow(project_config).to receive(:project_root_for).with("myproject.worktree-PROJ-123").and_return(tmpdir)
        detector = Workspace::ProjectDetector.new(state: state, project_config: project_config)
        finish = described_class.new(git: git, project_config: project_config, kill_command: kill_command, project_detector: detector, output: output, error_output: error_output, input: input)
        sub_dir = File.join(tmpdir, "src").tap { |dir| Dir.mkdir(dir) }

        File.write(config_path, YAML.dump("name" => "myproject-wt-PROJ-123", "root" => worktree_path))
        allow(git).to receive(:worktree_exists?).with(worktree_path).and_return(true)
        allow(git).to receive(:changed_files_count).with(worktree_path).and_return(0)
        allow(git).to receive(:worktree_branch).with(worktree_path).and_return("main")
        allow(git).to receive(:upstream_branch).with(worktree_path).and_return("origin/main")
        allow(git).to receive(:commits_ahead_of_upstream).with(worktree_path).and_return(0)
        allow(kill_command).to receive(:call)

        finish.call(nil, working_dir: sub_dir)

        expect(kill_command).to have_received(:call).with("myproject.worktree-PROJ-123", confirm: false, force: false, quiet: false, working_dir: sub_dir, outcome: "pushed")
      end

      it "raises not_in_workspace when no workspace holds the directory and no project is given" do
        expect { command.call(nil, working_dir: tmpdir) }.to raise_error(Workspace::Error, /No workspace found for/) { |e|
          expect(e.code).to eq("not_in_workspace")
        }
      end
    end

    context "with corrupt config" do
      before { File.write(config_path, "{{invalid yaml") }

      it "raises a friendly error" do
        expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
          Workspace::Error, /Corrupt config file/
        )
      end
    end

    context "with a config containing a disallowed YAML class" do
      before { File.write(config_path, "root: !ruby/object {}\n") }

      it "raises a friendly error instead of Psych::DisallowedClass" do
        expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
          Workspace::Error, /Corrupt config file/
        )
      end
    end

    context "with --json" do
      before do
        File.write(config_path, YAML.dump("name" => "myproject-wt-PROJ-123", "root" => worktree_path))
        allow(git).to receive(:worktree_exists?).with(worktree_path).and_return(true)
      end

      it "emits a success envelope on stdout and exit_code 0" do
        allow(git).to receive(:changed_files_count).with(worktree_path).and_return(0)
        allow(git).to receive(:worktree_branch).with(worktree_path).and_return("main")
        allow(git).to receive(:upstream_branch).with(worktree_path).and_return("origin/main")
        allow(git).to receive(:commits_ahead_of_upstream).with(worktree_path).and_return(0)
        allow(kill_command).to receive(:call)

        result = command.call("myproject.worktree-PROJ-123", json: true, working_dir: tmpdir)

        expect(result).to eq({exit_code: 0})
        parsed = JSON.parse(output.string)
        expect(parsed).to eq({"schema_version" => 1, "ok" => true, "project" => "myproject.worktree-PROJ-123", "outcome" => "pushed", "pr_url" => nil})
      end

      context "when kill stopped the worktree's dev environment" do
        before do
          allow(git).to receive(:changed_files_count).with(worktree_path).and_return(0)
          allow(git).to receive(:worktree_branch).with(worktree_path).and_return("main")
          allow(git).to receive(:upstream_branch).with(worktree_path).and_return("origin/main")
          allow(git).to receive(:commits_ahead_of_upstream).with(worktree_path).and_return(0)
          allow(kill_command).to receive(:call)
          allow(kill_command).to receive(:dev_stopped).and_return(true)
        end

        it "leaves dev_stopped out when kill stopped nothing" do
          allow(kill_command).to receive(:dev_stopped).and_return(false)

          command.call("myproject.worktree-PROJ-123", json: true, working_dir: tmpdir)

          expect(JSON.parse(output.string)).not_to have_key("dev_stopped")
        end

        it "adds dev_stopped: true at the top level" do
          command.call("myproject.worktree-PROJ-123", json: true, working_dir: tmpdir)

          expect(JSON.parse(output.string)).to eq({"schema_version" => 1, "ok" => true, "project" => "myproject.worktree-PROJ-123", "outcome" => "pushed", "pr_url" => nil, "dev_stopped" => true})
        end
      end

      context "when the notes directory was inside the worktree and held files" do
        let(:held) { {"dir" => "#{worktree_path}/tmp/workspace-notes", "files" => 3} }

        before do
          allow(git).to receive(:changed_files_count).with(worktree_path).and_return(0)
          allow(git).to receive(:worktree_branch).with(worktree_path).and_return("main")
          allow(git).to receive(:upstream_branch).with(worktree_path).and_return("origin/main")
          allow(git).to receive(:commits_ahead_of_upstream).with(worktree_path).and_return(0)
          allow(kill_command).to receive(:call)
          allow(kill_command).to receive(:notes_inside_worktree).and_return(held)
        end

        it "adds notes_inside_worktree and a sentence in warnings, and the exit code stays 0" do
          result = command.call("myproject.worktree-PROJ-123", json: true, working_dir: tmpdir)

          expect(result).to eq({exit_code: 0})
          parsed = JSON.parse(output.string)
          expect(parsed["notes_inside_worktree"]).to eq(held)
          expect(parsed["warnings"]).to eq([Workspace::Commands::Kill.notes_sentence(held)])
          expect(parsed).to include("ok" => true, "project" => "myproject.worktree-PROJ-123")
        end

        it "leaves the plain-text output to Kill, which says it before removing" do
          command.call("myproject.worktree-PROJ-123", working_dir: tmpdir)

          expect(output.string).not_to include("notes")
        end
      end

      context "when kill ended work queue items" do
        let(:own) { {"workspace" => "myproject.worktree-PROJ-123"} }
        let(:queue) do
          {items: [{"id" => "aaaa1111", "what" => "rpiv", "outcome" => "skipped", "reason" => "workspace_gone", "run_id" => "wr_1", "queue" => own}],
           runs_going: [{"run_id" => "wr_1", "workspace" => "myproject.worktree-y", "id" => "aaaa1111", "queue" => own}], warnings: ["left one"]}
        end

        before do
          allow(git).to receive_messages(changed_files_count: 0, worktree_branch: "main", upstream_branch: "origin/main", commits_ahead_of_upstream: 0)
          allow(kill_command).to receive(:call)
          allow(kill_command).to receive(:leftovers_result).and_return({inbox: 0, asks: 0, warnings: [], queue: queue})
        end

        it "adds them, the run left going and the queue's warnings at the top level, every warning a sentence" do
          held = {"dir" => "/notes", "files" => 1}
          allow(kill_command).to receive(:notes_inside_worktree).and_return(held)

          command.call("myproject.worktree-PROJ-123", json: true, force: true, working_dir: tmpdir)

          document = JSON.parse(output.string)
          expect(document["queue_cancelled"]).to eq([{"id" => "aaaa1111", "outcome" => "skipped", "reason" => "workspace_gone", "run_id" => "wr_1", "queue" => own}])
          expect(document["next_actions"]).to eq([{"action" => "workflow cancel", "args" => ["wr_1"], "needs" => []}])
          expect(document["warnings"]).to eq([Workspace::Commands::Kill.notes_sentence(held),
            "Run wr_1 of work queue item aaaa1111 is still going in 'myproject.worktree-y'; it was left alone.", "left one"])
        end

        it "still gives the queue's warnings when no item was ended, and no other key" do
          queue.merge!(items: [], runs_going: [])

          command.call("myproject.worktree-PROJ-123", json: true, working_dir: tmpdir)

          document = JSON.parse(output.string)
          expect(document["warnings"]).to eq(["left one"])
          expect(document).not_to include("queue_cancelled", "next_actions")
        end
      end

      it "emits an error envelope on stdout and exit_code 1, without raising" do
        allow(git).to receive(:changed_files_count).with(worktree_path).and_return(1)

        result = command.call("myproject.worktree-PROJ-123", json: true, working_dir: tmpdir)

        expect(result).to eq({exit_code: 1})
        parsed = JSON.parse(output.string)
        expect(parsed["schema_version"]).to eq(1)
        expect(parsed["error"]).to match(/changed file\(s\)/)
      end
    end
  end
end

RSpec.describe Workspace::Commands::Finish, "work queue items" do
  let(:tmpdir) { Dir.mktmpdir }
  let(:name) { "app.worktree-x" }
  let(:config_path) { File.join(tmpdir, "workspace.#{name}.yml") }
  let(:project_config) { double("project_config", remove: nil, config_path_for: config_path) }
  let(:git) do
    double("git", worktree_exists?: true, unsaved_work: nil, remove_worktree: nil, changed_files_count: 0, worktree_branch: "x",
      upstream_branch: "origin/x", commits_ahead_of_upstream: 0, merged_into_base?: false)
  end
  let(:own) { {"workspace" => name} }
  let(:found) { {items: [], starting: [], unreadable: []} }
  let(:ended) { {items: [], runs_going: [], warnings: []} }
  let(:leftovers) { double("leftovers", clear: {inbox: 0, asks: 0, warnings: []}, queued_work: found, cancel_queued: ended) }
  let(:settings) { double("settings", remove: nil) }
  let(:pull_request) { double("pull_request", find_or_create: {"outcome" => "created", "url" => "https://example.test/pull/1"}) }
  let(:out) { StringIO.new }

  subject(:command) do
    kill = Workspace::Commands::Kill.new(git: git, project_config: project_config, project_settings: settings, stop_command: double("stop", call: []),
      project_detector: double("detector"), leftovers: leftovers, output: out, input: StringIO.new)
    described_class.new(git: git, project_config: project_config, kill_command: kill, project_detector: double("detector"), pull_request: pull_request, output: out, error_output: StringIO.new)
  end

  before { File.write(config_path, YAML.dump("root" => "/path/to/worktree")) }

  after { FileUtils.remove_entry(tmpdir) }

  def item(id, state: "queued", **extra) = {"id" => id, "state" => state, "what" => "rpiv", "queue" => own}.merge(extra.transform_keys(&:to_s))

  def refusal(**options)
    command.call(name, **options)
    nil
  rescue Workspace::Error => e
    e
  end

  it "refuses before any pull request is made, and says what finish --force skips" do
    found[:items] = [item("aaaa1111")]
    error = refusal(pr: true)

    expect(error).to have_attributes(code: "queued_work", retry: {"flags" => ["--force"], "destructive" => true})
    expect(error.message).to include("aaaa1111 (rpiv) is queued", "  workspace work-queue rm aaaa1111 --name #{name}\n")
    expect(error.message).to end_with("--force also skips the clean-and-pushed checks, so changed or unpushed work is removed with the worktree.")
    expect(pull_request).not_to have_received(:find_or_create)
    expect(git).not_to have_received(:remove_worktree)
    expect(out.string).to eq("")
  end

  {"changed files" => {changed_files_count: 1}, "a detached HEAD" => {worktree_branch: nil}, "no upstream" => {upstream_branch: nil}, "unpushed commits" => {commits_ahead_of_upstream: 1}}.each do |what, answer|
    it "refuses over #{what} first, and says that --force would end the items too only when there are any" do
      allow(git).to receive_messages(answer)

      expect(refusal.message).to end_with("rerun with --force to finish anyway.")

      found[:items] = [item("aaaa1111"), item("bbbb2222")]
      expect(refusal).to have_attributes(code: "error", message: end_with("rerun with --force to finish anyway. That also ends its work queue items: aaaa1111, bbbb2222."))
    end
  end

  it "names the run of an item that goes on in its own worktree" do
    found[:items] = [item("aaaa1111", state: "active", run_id: "wr_1", run_workspace: "app.worktree-y")]

    expect(refusal).to have_attributes(code: "queued_work", message: include("its run wr_1 is going in 'app.worktree-y'"))
  end

  [false, true].each do |force|
    it "refuses over a start under way #{force ? "with" : "without"} force, before any pull request is made" do
      found[:starting] = [item("aaaa1111", state: "starting")]

      expect(refusal(pr: true, force: force).code).to eq("item_starting")
      expect(pull_request).not_to have_received(:find_or_create)
    end
  end

  it "ends the items with force and names each" do
    found[:items] = [item("aaaa1111")]
    ended[:items] = [{"id" => "aaaa1111", "what" => "rpiv", "outcome" => "cancelled", "reason" => "workspace_gone", "run_id" => nil, "queue" => own}]

    expect(command.call(name, force: true)).to eq(name)
    expect(out.string).to include("Ended work queue item aaaa1111 (rpiv) as cancelled.")
  end

  it "refuses in its own words over an item added while the pull request was made" do
    late = {items: [item("bbbb2222")], starting: [], unreadable: []}
    answers = [found, late]
    allow(leftovers).to receive(:queued_work) { answers.shift }
    error = refusal(pr: true)

    expect(error).to have_attributes(code: "queued_work", message: include("bbbb2222", "--force also skips the clean-and-pushed checks"))
    expect(error.details).to include("items" => late[:items], "pr_url" => "https://example.test/pull/1")
    expect(error.message).to end_with("\nA pull request exists: https://example.test/pull/1. Rerun finish without --pr to go on from here.")
    expect(error.retry["flags"]).to eq(["--force"])
    expect(pull_request).to have_received(:find_or_create)
    expect(git).not_to have_received(:remove_worktree)
  end

  it "names the pull request in the JSON of a refusal over a start made, or work left unsaved, after it" do
    answers = [found, {items: [], starting: [item("aaaa1111", state: "starting")], unreadable: []}]
    allow(leftovers).to receive(:queued_work) { answers.shift || found }
    command.call(name, pr: true, json: true)
    allow(git).to receive(:unsaved_work).and_return(changed_files: 1, unpushed_commits: 0, branch: "x")
    command.call(name, pr: true, json: true)

    starting, unsaved = out.string.lines.map { |line| JSON.parse(line) }
    expect(starting).to include("code" => "item_starting", "details" => include("id" => "aaaa1111", "pr_url" => "https://example.test/pull/1"))
    expect(unsaved).to include("error" => include("has unsaved work", "Rerun finish without --pr"), "details" => {"pr_url" => "https://example.test/pull/1"})
  end

  it "says nothing of a pull request when none was asked for" do
    answers = [found, {items: [item("bbbb2222")], starting: [], unreadable: []}]
    allow(leftovers).to receive(:queued_work) { answers.shift }

    error = refusal
    expect(error.message).not_to include("pull request")
    expect(error.details).not_to have_key("pr_url")
  end

  describe "the JSON of a kill that fails after it ended the items" do
    before do
      ended[:items] = [{"id" => "aaaa1111", "what" => "rpiv", "outcome" => "skipped", "reason" => "workspace_gone", "run_id" => "wr_1", "queue" => own}]
      ended[:runs_going] = [{"run_id" => "wr_1", "workspace" => "app.worktree-y", "id" => "aaaa1111", "queue" => own}]
      ended[:warnings] = ["left one"]
    end

    let(:said) do
      {"worktree_removed" => true,
       "queue_cancelled" => [{"id" => "aaaa1111", "outcome" => "skipped", "reason" => "workspace_gone", "run_id" => "wr_1", "queue" => own}],
       "next_actions" => [{"action" => "workflow cancel", "args" => ["wr_1"], "needs" => []}],
       "warnings" => ["Run wr_1 of work queue item aaaa1111 is still going in 'app.worktree-y'; it was left alone.", "left one"]}
    end

    it "says what was removed and ended, beside the error's own details" do
      allow(settings).to receive(:remove).and_raise(Workspace::Error.new("late", code: "lock_timeout", details: {"path" => "/x"}))

      expect(command.call(name, json: true)).to eq({exit_code: 1})
      expect(JSON.parse(out.string)).to eq("schema_version" => 1, "ok" => false, "error" => "late", "code" => "lock_timeout", "details" => {"path" => "/x"}.merge(said))
    end

    [Errno::EACCES.new("settings"), IOError.new("closed stream")].each do |error|
      it "says so for #{error.class} too" do
        allow(settings).to receive(:remove).and_raise(error)

        expect(command.call(name, json: true)).to eq({exit_code: 1})
        expect(JSON.parse(out.string)).to eq("schema_version" => 1, "ok" => false, "error" => error.message, "code" => "error", "details" => said)
      end
    end

    it "has only worktree_removed when the queue held nothing" do
      ended.merge!(items: [], runs_going: [], warnings: [])
      allow(settings).to receive(:remove).and_raise(Workspace::Error, "late")

      command.call(name, json: true)

      expect(JSON.parse(out.string)["details"]).to eq("worktree_removed" => true)
    end

    it "still raises a system error when nothing was removed" do
      allow(git).to receive(:remove_worktree).and_raise(Errno::EACCES)

      expect { command.call(name, json: true) }.to raise_error(Errno::EACCES)
      expect(out.string).to eq("")
    end

    it "says nothing of an earlier call's removal in a refusal that comes before the kill" do
      allow(settings).to receive(:remove).and_raise(Workspace::Error, "late")
      command.call(name, json: true)
      allow(git).to receive(:changed_files_count).and_return(1)

      command.call(name, json: true)

      expect(out.string.lines.map { |line| JSON.parse(line).key?("details") }).to eq([true, false])
    end
  end

  it "puts the refusal in the JSON envelope, with the commands that clear the way" do
    found[:items] = [item("aaaa1111")]

    expect(command.call(name, json: true)).to eq({exit_code: 1})
    expect(JSON.parse(out.string)).to include("ok" => false, "code" => "queued_work", "retry" => {"flags" => ["--force"], "destructive" => true},
      "details" => include("next_actions" => [{"action" => "work-queue rm", "args" => ["aaaa1111", "--name", name], "needs" => []}]))
  end
end
