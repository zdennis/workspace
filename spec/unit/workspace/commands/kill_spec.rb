require "tmpdir"
require "yaml"

RSpec.describe Workspace::Commands::Kill do
  let(:tmpdir) { Dir.mktmpdir }
  let(:output) { StringIO.new }
  let(:input) { StringIO.new }
  let(:git) { double("git") }
  let(:project_config) { double("project_config") }
  let(:project_settings) { double("project_settings") }
  let(:stop_command) { double("stop_command") }
  let(:project_detector) { Workspace::ProjectDetector.new(state: CLITestHelpers::FakeState.new, project_config: project_config) }
  let(:notes) { nil }
  let(:dev) { nil }
  let(:pr_status) { nil }
  let(:window_positions) { Workspace::WindowPositions.new(dir: File.join(tmpdir, "positions")) }

  subject(:command) do
    described_class.new(
      git: git,
      project_config: project_config,
      project_settings: project_settings,
      stop_command: stop_command,
      project_detector: project_detector,
      window_positions: window_positions,
      notes: notes,
      dev: dev,
      pr_status: pr_status,
      locks: locks,
      output: output,
      input: input
    )
  end
  let(:locks) { nil }

  after { FileUtils.remove_entry(tmpdir) }

  let(:config_path) { File.join(tmpdir, "workspace.myproject.worktree-PROJ-123.yml") }

  before do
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
        File.write(config_path, YAML.dump("name" => "myproject-wt-PROJ-123", "root" => "/path/to/worktree"))
      end

      it "raises error when not a worktree project" do
        allow(git).to receive(:worktree_exists?).with("/path/to/worktree").and_return(false)

        expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
          Workspace::Error, /does not appear to be a worktree project/
        )
      end

      it "suggests workspace stop for non-worktree projects" do
        allow(git).to receive(:worktree_exists?).with("/path/to/worktree").and_return(false)

        expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
          Workspace::Error, /workspace stop/
        )
      end

      context "with valid worktree" do
        before do
          allow(git).to receive(:worktree_exists?).with("/path/to/worktree").and_return(true)
          allow(git).to receive(:unsaved_work).with("/path/to/worktree").and_return(nil)
        end

        context "when the notes directory is inside the worktree and holds files" do
          let(:notes) { double("notes") }
          let(:held) { {"dir" => "/path/to/worktree/tmp/workspace-notes", "files" => 3} }
          let(:sentence) { "The notes directory /path/to/worktree/tmp/workspace-notes holds 3 files and is inside the worktree; removing the worktree deletes them." }

          before do
            allow(notes).to receive(:files_inside_worktree).with(name: "myproject.worktree-PROJ-123").and_return(held)
            allow(git).to receive(:remove_worktree)
            allow(stop_command).to receive(:call).and_return([])
            allow(project_config).to receive(:remove)
            allow(project_settings).to receive(:remove)
          end

          it "says so before it asks to remove, and keeps the answer for the caller" do
            input.puts "n"
            input.rewind

            command.call("myproject.worktree-PROJ-123")

            expect(output.string.index("Warning: #{sentence}")).to be < output.string.index("[y/N]")
            expect(output.string).to include("Warning: #{sentence}")
            expect(command.notes_inside_worktree).to eq(held)
            expect(described_class.notes_sentence(held)).to eq(sentence)
          end

          it "says it with force too, and prints nothing in quiet mode" do
            command.call("myproject.worktree-PROJ-123", force: true, quiet: true)

            expect(output.string).to eq("")
            expect(command.notes_inside_worktree).to eq(held)
          end

          it "speaks of one file in the singular" do
            allow(notes).to receive(:files_inside_worktree).and_return("dir" => "/n", "files" => 1)

            command.call("myproject.worktree-PROJ-123", force: true)

            expect(output.string).to include("holds 1 file and is")
          end

          it "forgets the answer on the next call" do
            command.call("myproject.worktree-PROJ-123", force: true)
            allow(notes).to receive(:files_inside_worktree).and_return(nil)
            command.call("myproject.worktree-PROJ-123", force: true)

            expect(command.notes_inside_worktree).to be_nil
          end
        end

        context "with delete_branch: true" do
          let(:order) { [] }
          let(:name) { "myproject.worktree-PROJ-123" }
          let(:marked) { true }
          let(:deletion) { [true, ""] }

          before do
            allow(git).to receive(:remove_worktree) { order << :remove }
            allow(stop_command).to receive(:call).and_return([])
            allow(project_config).to receive(:remove)
            allow(project_settings).to receive(:remove)
            allow(git).to receive(:worktree_branch).with("/path/to/worktree").and_return("PROJ-123")
            allow(git).to receive(:common_dir_from_files).with("/path/to/worktree").and_return("/repos/main.git")
            allow(git).to receive(:workspace_created_branch?).with("/repos/main.git", "PROJ-123").and_return(marked)
            allow(git).to receive(:delete_branch) { |*_args, **_kw|
              order << :delete
              deletion
            }
          end

          it "deletes a branch start made, after the worktree is removed, from the main checkout" do
            command.call(name, force: true, delete_branch: true)

            expect(git).to have_received(:delete_branch).with("/repos/main.git", "PROJ-123", force: true)
            expect(order).to eq([:remove, :delete])
            expect(output.string).to include("Deleted branch PROJ-123")
            expect(command.branch_result).to eq("name" => "PROJ-123", "deleted" => true, "kept_reason" => nil)
          end

          it "uses -d without force" do
            input.puts "y"
            input.rewind

            command.call(name, delete_branch: true)

            expect(git).to have_received(:delete_branch).with("/repos/main.git", "PROJ-123", force: false)
          end

          describe "the confirmation prompt" do
            before do
              input.puts "n"
              input.rewind
            end

            it "names the branch start made" do
              command.call(name, delete_branch: true)

              expect(output.string).to include("Remove worktree, delete branch PROJ-123, and kill session? [y/N]")
            end

            context "when start did not make the branch" do
              let(:marked) { false }

              it "keeps today's wording" do
                command.call(name, delete_branch: true)

                expect(output.string).to include("Remove worktree and kill session? [y/N]")
              end
            end

            it "keeps today's wording for a detached HEAD" do
              allow(git).to receive(:worktree_branch).with("/path/to/worktree").and_return(nil)

              command.call(name, delete_branch: true)

              expect(output.string).to include("Remove worktree and kill session? [y/N]")
            end

            it "keeps today's wording without delete_branch" do
              command.call(name)

              expect(output.string).to include("Remove worktree and kill session? [y/N]")
              expect(git).not_to have_received(:worktree_branch)
            end
          end

          context "when start did not make the branch" do
            let(:marked) { false }

            it "keeps it" do
              command.call(name, force: true, delete_branch: true)

              expect(git).not_to have_received(:delete_branch)
              expect(output.string).to include("Kept branch PROJ-123 (it existed before start)")
              expect(command.branch_result).to eq("name" => "PROJ-123", "deleted" => false, "kept_reason" => "existed_before_start")
            end
          end

          context "when -d refuses an unmerged branch" do
            let(:deletion) { [false, "error: The branch 'PROJ-123' is not fully merged."] }

            it "warns, keeps the branch and still kills" do
              expect(command.call(name, force: true, delete_branch: true)).to eq(name)

              expect(output.string).to include("Warning: kept branch PROJ-123: not fully merged. Delete it with: git branch -D PROJ-123")
              expect(command.branch_result["kept_reason"]).to eq("not_merged")
              expect(stop_command).to have_received(:call)
            end
          end

          context "when git fails for another reason" do
            let(:deletion) { [false, "fatal: boom\n"] }

            it "reports an error and still kills" do
              expect(command.call(name, force: true, delete_branch: true)).to eq(name)

              expect(output.string).to include("Warning: kept branch PROJ-123: git could not delete it: fatal: boom")
              expect(command.branch_result).to eq("name" => "PROJ-123", "deleted" => false, "kept_reason" => "error")
            end
          end

          context "with delete_remote: true" do
            let(:pr_status) { double("pr_status", call: {"available" => true, "found" => false}) }
            let(:has_remotes) { true }
            let(:upstream) { ["origin", "refs/heads/PROJ-123"] }
            let(:remote_delete) { [:deleted, ""] }

            before do
              allow(git).to receive(:remotes?).with("/path/to/worktree").and_return(has_remotes)
              allow(git).to receive(:upstream_config).with("/path/to/worktree", "PROJ-123").and_return(upstream)
              allow(git).to receive(:default_branch_name).with("/path/to/worktree").and_return("main")
              allow(git).to receive(:unsaved_work).and_return(nil)
              allow(git).to receive(:merged_into_base?).and_return(true)
              allow(git).to receive(:ancestor?).with("/path/to/worktree", "refs/remotes/origin/PROJ-123", "refs/heads/PROJ-123").and_return(true)
              allow(git).to receive(:delete_remote_branch) { |*_args|
                order << :delete_remote
                remote_delete
              }
            end

            def kill_remote(**opts)
              command.call(name, delete_branch: true, delete_remote: true, confirm: false, **opts)
            end

            it "deletes the upstream branch after the local delete" do
              kill_remote

              expect(git).to have_received(:delete_remote_branch).with("/repos/main.git", "origin", "PROJ-123")
              expect(order).to eq([:remove, :delete, :delete_remote])
              expect(output.string).to include("Deleted remote branch origin/PROJ-123")
              expect(command.remote_branch_result).to eq("name" => "PROJ-123", "remote" => "origin", "deleted" => true, "kept_reason" => nil)
            end

            it "names both branches in the confirmation prompt" do
              input.puts "n"
              input.rewind

              command.call(name, delete_branch: true, delete_remote: true)

              expect(output.string).to include("Remove worktree, delete branch PROJ-123 and remote branch origin/PROJ-123, and kill session? [y/N]")
              expect(git).not_to have_received(:delete_remote_branch)
            end

            it "names only the local branch when the remote one is kept" do
              allow(git).to receive(:upstream_config).and_return([nil, nil])
              input.puts "n"
              input.rewind

              command.call(name, delete_branch: true, delete_remote: true)

              expect(output.string).to include("Remove worktree, delete branch PROJ-123, and kill session? [y/N]")
            end

            it "keeps an upstream of another name, even with force" do
              allow(git).to receive(:upstream_config).and_return(["origin", "refs/heads/main"])

              [false, true].each do |force|
                expect(kill_remote(force: force)).to eq(name)
                expect(command.remote_branch_result).to eq("name" => "main", "remote" => "origin", "deleted" => false, "kept_reason" => "upstream_mismatch")
              end

              expect(pr_status).not_to have_received(:call)
              expect(git).not_to have_received(:delete_remote_branch)
              expect(output.string).to include("Warning: kept remote branch origin/main: it is the upstream of PROJ-123, not a branch of the same name")
            end

            it "keeps the default branch, even with force" do
              allow(git).to receive(:default_branch_name).with("/path/to/worktree").and_return("PROJ-123")

              kill_remote(force: true)

              expect(git).not_to have_received(:delete_remote_branch)
              expect(command.remote_branch_result).to include("deleted" => false, "kept_reason" => "default_branch")
              expect(output.string).to include("Warning: kept remote branch origin/PROJ-123: it is the default branch")
            end

            context "when the branch is not merged into the default branch" do
              before { allow(git).to receive(:merged_into_base?).with("/path/to/worktree", "PROJ-123").and_return(false) }

              it "keeps the remote branch, without a pull request check or a mention in the prompt" do
                input.puts "n"
                input.rewind
                command.call(name, delete_branch: true, delete_remote: true)
                expect(output.string).to include("Remove worktree, delete branch PROJ-123, and kill session? [y/N]")
                expect(output.string).not_to include("origin/PROJ-123,")

                expect(kill_remote).to eq(name)

                expect(pr_status).not_to have_received(:call)
                expect(git).not_to have_received(:delete_remote_branch)
                expect(command.remote_branch_result).to eq("name" => "PROJ-123", "remote" => "origin", "deleted" => false, "kept_reason" => "not_merged")
                expect(output.string).to include("Warning: kept remote branch origin/PROJ-123: it is not merged into the default branch, or has commits the local branch lacks (rerun with --force to delete it)")
              end

              it "deletes it with force, without a merge check" do
                kill_remote(force: true)

                expect(git).not_to have_received(:merged_into_base?)
                expect(git).to have_received(:delete_remote_branch).with("/repos/main.git", "origin", "PROJ-123")
              end
            end

            it "keeps the remote branch when it has commits the local branch lacks" do
              allow(git).to receive(:ancestor?).with("/path/to/worktree", "refs/remotes/origin/PROJ-123", "refs/heads/PROJ-123").and_return(false)

              kill_remote

              expect(git).not_to have_received(:delete_remote_branch)
              expect(command.remote_branch_result).to include("deleted" => false, "kept_reason" => "not_merged")
            end

            it "keeps the remote branch when whether it is merged is unknown" do
              allow(git).to receive(:merged_into_base?).and_return(nil)

              kill_remote

              expect(git).not_to have_received(:delete_remote_branch)
              expect(command.remote_branch_result).to include("deleted" => false, "kept_reason" => "not_merged")
            end

            context "when start did not make the branch" do
              let(:marked) { false }

              it "keeps the remote branch without asking about pull requests" do
                expect(kill_remote).to eq(name)

                expect(pr_status).not_to have_received(:call)
                expect(git).not_to have_received(:delete_remote_branch)
                expect(command.remote_branch_result).to include("deleted" => false, "kept_reason" => "existed_before_start")
                expect(output.string).to include("Kept remote branch origin/PROJ-123 (the branch existed before start; rerun with --force to delete it)")
              end

              it "deletes it with force" do
                kill_remote(force: true)

                expect(git).to have_received(:delete_remote_branch).with("/repos/main.git", "origin", "PROJ-123")
              end
            end

            it "keeps the remote branch, without asking about pull requests, when the git directory cannot be read" do
              allow(git).to receive(:common_dir_from_files).and_return(nil)

              expect(kill_remote).to eq(name)

              expect(pr_status).not_to have_received(:call)
              expect(git).not_to have_received(:delete_remote_branch)
              expect(command.remote_branch_result).to include("name" => "PROJ-123", "deleted" => false, "kept_reason" => "error")
              expect(output.string).to include("Warning: could not find the repository of branch PROJ-123, so its remote branch was kept")
            end

            it "does not ask about pull requests when HEAD is detached" do
              allow(git).to receive(:worktree_branch).with("/path/to/worktree").and_return(nil)
              allow(pr_status).to receive(:call).and_return({"available" => false, "reason" => "error"})

              expect(kill_remote).to eq(name)

              expect(pr_status).not_to have_received(:call)
              expect(command.remote_branch_result).to include("deleted" => false, "kept_reason" => "detached_head")
            end

            it "makes no remote calls by default" do
              command.call(name, force: true, delete_branch: true)

              expect(pr_status).not_to have_received(:call)
              expect(git).not_to have_received(:delete_remote_branch)
              expect(command.remote_branch_result).to be_nil
            end

            context "with an open pull request" do
              let(:pr_status) { double("pr_status", call: {"available" => true, "found" => true, "state" => "OPEN", "number" => 7, "url" => "https://x/pull/7"}) }

              it "refuses before the prompt, with nothing removed" do
                expect { command.call(name, delete_branch: true, delete_remote: true) }.to raise_error(Workspace::Error) { |e|
                  expect(e.code).to eq("open_pull_request")
                  expect(e.details).to eq("branch" => "PROJ-123", "number" => 7, "url" => "https://x/pull/7")
                  expect(e.retry).to eq("flags" => ["--force"], "destructive" => true)
                }

                expect(git).not_to have_received(:remove_worktree)
                expect(output.string).not_to include("Remove worktree")
              end

              it "is skipped by force" do
                kill_remote(force: true)

                expect(pr_status).not_to have_received(:call)
                expect(git).to have_received(:delete_remote_branch)
              end
            end

            context "with a pull request status that cannot be read" do
              let(:pr_status) { double("pr_status", call: {"available" => false, "reason" => "error", "detail" => "boom"}) }

              it "refuses" do
                expect { kill_remote }.to raise_error(Workspace::Error) { |e|
                  expect(e.code).to eq("pull_request_status_unknown")
                  expect(e.details).to eq("branch" => "PROJ-123", "reason" => "error", "detail" => "boom")
                  expect(e.retry).to eq("flags" => ["--force"], "destructive" => true)
                  expect(e.message).to include("(error)", "Rerun with --force")
                  expect(e.message).not_to include("to retry")
                }
                expect(git).not_to have_received(:remove_worktree)
              end

              ["gh_missing", "unavailable"].each do |reason|
                it "refuses with only the --force way out when the reason is #{reason}" do
                  allow(pr_status).to receive(:call).and_return({"available" => false, "reason" => reason})

                  expect { kill_remote }.to raise_error(Workspace::Error) { |e|
                    expect(e.code).to eq("pull_request_status_unknown")
                    expect(e.details).to eq("branch" => "PROJ-123", "reason" => reason)
                    expect(e.message).to include("(#{reason})", "Rerun with --force")
                    expect(e.message).not_to include("to retry")
                  }
                end
              end

              it "says a timeout can simply be retried" do
                allow(pr_status).to receive(:call).and_return({"available" => false, "reason" => "timeout"})

                expect { kill_remote }.to raise_error(Workspace::Error) { |e|
                  expect(e.code).to eq("pull_request_status_unknown")
                  expect(e.details).to eq("branch" => "PROJ-123", "reason" => "timeout")
                  expect(e.retry).to eq("flags" => [], "destructive" => false)
                  expect(e.message).to include("gh did not answer in time", "Run the same command again to retry, or rerun with --force")
                }
                expect(git).not_to have_received(:remove_worktree)
              end
            end

            it "keeps the remote branch of a missing checkout without asking, force or not" do
              allow(project_config).to receive(:remove)

              [false, true].each do |force|
                expect(kill_remote(missing_ok: true, force: force)).to eq(name)
                expect(command.remote_branch_result).to include("deleted" => false, "kept_reason" => "checkout_missing")
              end

              expect(pr_status).not_to have_received(:call)
              expect(git).not_to have_received(:delete_remote_branch)
              expect(output.string).to include("Kept remote branch: the checkout was already gone")
            end

            it "has no pull request answer to read without a pr_status" do
              cmd = described_class.new(git: git, project_config: project_config, project_settings: project_settings,
                stop_command: stop_command, project_detector: project_detector, output: output, input: input)

              expect { cmd.call(name, delete_branch: true, delete_remote: true, confirm: false) }.to raise_error(Workspace::Error) { |e|
                expect(e.code).to eq("pull_request_status_unknown")
                expect(e.details).to eq("branch" => "PROJ-123", "reason" => "unavailable")
              }
            end

            ["MERGED", "CLOSED"].each do |state|
              it "goes on when the pull request is #{state}" do
                allow(pr_status).to receive(:call).and_return({"available" => true, "found" => true, "state" => state, "number" => 7, "url" => "u"})

                kill_remote

                expect(git).to have_received(:delete_remote_branch)
              end
            end

            it "does nothing remote without delete_branch" do
              expect(command.call(name, delete_branch: false, delete_remote: true, confirm: false)).to eq(name)

              expect(pr_status).not_to have_received(:call)
              expect(git).not_to have_received(:delete_remote_branch)
              expect(git).not_to have_received(:delete_branch)
              expect(command.remote_branch_result).to be_nil
              expect(command.branch_result).to be_nil
            end

            it "goes on when there is no pull request" do
              kill_remote

              expect(git).to have_received(:delete_remote_branch)
            end

            context "without a remote" do
              let(:has_remotes) { false }

              it "warns and keeps going" do
                expect(kill_remote).to eq(name)

                expect(output.string).to include("Warning: kept remote branch PROJ-123: the repository has no remote")
                expect(command.remote_branch_result["kept_reason"]).to eq("no_remote")
                expect(git).not_to have_received(:delete_remote_branch)
              end
            end

            context "without an upstream" do
              let(:upstream) { nil }

              it "warns and keeps going, without asking about pull requests" do
                allow(pr_status).to receive(:call).and_return({"available" => false, "reason" => "error"})

                expect(kill_remote).to eq(name)

                expect(pr_status).not_to have_received(:call)
                expect(output.string).to include("Warning: kept remote branch PROJ-123: it has no upstream")
                expect(command.remote_branch_result["kept_reason"]).to eq("no_upstream")
                expect(git).not_to have_received(:delete_remote_branch)
              end
            end

            context "when the push fails" do
              let(:remote_delete) { [:error, "remote: denied\n"] }

              it "warns and still kills" do
                expect(kill_remote).to eq(name)

                expect(output.string).to include("Warning: could not delete remote branch origin/PROJ-123: remote: denied")
                expect(command.remote_branch_result).to include("deleted" => false, "kept_reason" => "error")
              end
            end

            context "when the push times out" do
              let(:remote_delete) { [:timeout, ""] }

              it "warns and still kills" do
                expect(kill_remote).to eq(name)

                expect(output.string).to include("Warning: could not delete remote branch origin/PROJ-123: the remote did not answer in time")
                expect(command.remote_branch_result["kept_reason"]).to eq("timeout")
              end
            end

            context "when the remote no longer has the branch" do
              let(:remote_delete) { [:not_found, "remote ref does not exist"] }

              it "says so without a warning" do
                kill_remote

                expect(output.string).to include("Remote branch origin/PROJ-123 was already gone (nothing to delete)")
                expect(output.string).not_to include("Warning: could not delete remote")
                expect(command.remote_branch_result).to include("deleted" => false, "kept_reason" => "not_found")
              end
            end
          end

          it "makes no branch git calls by default" do
            command.call(name, force: true)

            expect(git).not_to have_received(:worktree_branch)
            expect(git).not_to have_received(:workspace_created_branch?)
            expect(git).not_to have_received(:delete_branch)
            expect(command.branch_result).to be_nil
          end

          it "forgets the result on the next call" do
            command.call(name, force: true, delete_branch: true)
            command.call(name, force: true)

            expect(command.branch_result).to be_nil
          end

          it "keeps the branch and says so when the checkout is already gone" do
            command.call(name, force: true, delete_branch: true, missing_ok: true)

            expect(git).not_to have_received(:delete_branch)
            expect(output.string).to include("Kept branch: the checkout was already gone")
            expect(command.branch_result).to eq("name" => nil, "deleted" => false, "kept_reason" => "checkout_missing")
          end

          it "names the branch from the task record when the checkout is gone" do
            task_store = double("task_store", active_for: {"branch" => "PROJ-123"}, archive: nil)
            cmd = described_class.new(git: git, project_config: project_config, project_settings: project_settings,
              stop_command: stop_command, project_detector: project_detector, task_store: task_store, output: output, input: input)

            cmd.call(name, force: true, delete_branch: true, missing_ok: true)

            expect(output.string).to include("Kept branch PROJ-123: the checkout was already gone")
            expect(cmd.branch_result).to eq("name" => "PROJ-123", "deleted" => false, "kept_reason" => "checkout_missing")
          end

          it "keeps the branch when HEAD is detached" do
            allow(git).to receive(:worktree_branch).with("/path/to/worktree").and_return(nil)

            command.call(name, force: true, delete_branch: true)

            expect(git).not_to have_received(:delete_branch)
            expect(output.string).to include("Kept branch: the worktree's HEAD is detached")
            expect(command.branch_result).to eq("name" => nil, "deleted" => false, "kept_reason" => "detached_head")
          end

          it "warns and keeps the branch when the git directory cannot be read" do
            allow(git).to receive(:common_dir_from_files).and_return(nil)

            expect(command.call(name, force: true, delete_branch: true)).to eq(name)

            expect(git).not_to have_received(:delete_branch)
            expect(output.string).to include("Warning: could not find the repository of branch PROJ-123")
            expect(command.branch_result).to eq("name" => "PROJ-123", "deleted" => false, "kept_reason" => "error")
          end
        end

        context "with a dev command wired" do
          let(:dev) { double("dev") }
          let(:order) { [] }

          before do
            allow(git).to receive(:remove_worktree) { order << :remove }
            allow(stop_command).to receive(:call).and_return([])
            allow(project_config).to receive(:remove)
            allow(project_settings).to receive(:remove)
          end

          it "stops the dev environment the worktree holds before it removes the worktree" do
            allow(dev).to receive(:down_when_held).with(working_dir: "/path/to/worktree") {
              order << :dev_down
              {exit_code: 0, stopped: true}
            }

            command.call("myproject.worktree-PROJ-123", force: true)

            expect(order).to eq([:dev_down, :remove])
            expect(command.dev_stopped).to be(true)
          end

          it "reports no stop when the worktree holds nothing, and forgets an earlier stop" do
            allow(dev).to receive(:down_when_held).and_return({exit_code: 0, stopped: true}, {exit_code: 0, stopped: false})
            command.call("myproject.worktree-PROJ-123", force: true)
            command.call("myproject.worktree-PROJ-123", force: true)

            expect(command.dev_stopped).to be(false)
            expect(output.string).not_to include("dev environment")
          end

          it "warns and still removes the worktree when the environment could not be stopped" do
            allow(dev).to receive(:down_when_held).and_return({exit_code: 1, stopped: false})

            command.call("myproject.worktree-PROJ-123", force: true)

            expect(output.string).to include("Warning: the dev environment could not be stopped; it is still running")
            expect(order).to eq([:remove])
            expect(command.dev_stopped).to be(false)
          end

          it "does not touch the dev environment when it is cancelled at the prompt" do
            input.puts "n"
            input.rewind
            expect(dev).not_to receive(:down_when_held)

            command.call("myproject.worktree-PROJ-123")
          end

          it "does not ask when the checkout is already gone" do
            expect(dev).not_to receive(:down_when_held)

            command.call("myproject.worktree-PROJ-123", force: true, missing_ok: true)

            expect(command.dev_stopped).to be(false)
          end
        end

        it "has nothing to say about notes when none are wired or none are inside" do
          allow(git).to receive(:remove_worktree)
          allow(stop_command).to receive(:call).and_return([])
          allow(project_config).to receive(:remove)
          allow(project_settings).to receive(:remove)

          command.call("myproject.worktree-PROJ-123", force: true)

          expect(command.notes_inside_worktree).to be_nil
          expect(output.string).not_to include("notes")
        end

        it "cancels when user declines confirmation" do
          input.puts "n"
          input.rewind

          command.call("myproject.worktree-PROJ-123")

          expect(output.string).to include("Cancelled")
          expect(stop_command).not_to have_received(:call) if stop_command.respond_to?(:have_received)
        end

        context "when input is off" do
          let(:input) { Workspace::PromptInput.new(StringIO.new("y\n"), no_input: true) }

          it "refuses with confirmation_required and offers --force" do
            expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(Workspace::Error) { |e|
              expect(e.code).to eq("confirmation_required")
              expect(e.details).to eq({"prompt" => "Remove worktree and kill session? [y/N]"})
              expect(e.retry).to eq({"flags" => ["--force"], "destructive" => true})
            }
            expect(output.string).not_to include("[y/N]")
          end
        end

        it "cancels on empty input" do
          input.puts ""
          input.rewind

          command.call("myproject.worktree-PROJ-123")

          expect(output.string).to include("Cancelled")
        end

        it "removes worktree, kills session, and cleans up config on confirmation" do
          input.puts "y"
          input.rewind

          allow(git).to receive(:remove_worktree)
          allow(stop_command).to receive(:call).and_return(["myproject.worktree-PROJ-123"])
          allow(project_config).to receive(:remove)
          allow(project_settings).to receive(:remove)

          command.call("myproject.worktree-PROJ-123")

          expect(git).to have_received(:remove_worktree).with("/path/to/worktree", force: false)
          expect(stop_command).to have_received(:call).with(["myproject.worktree-PROJ-123"], quiet: false, warn_inactive: true, save_position: false, session_names: {}, socket_arguments: {})
          expect(project_config).to have_received(:remove).with("myproject.worktree-PROJ-123", quiet: false)
          expect(project_settings).to have_received(:remove).with("myproject.worktree-PROJ-123")
          expect(output.string).to include("Killing session...")
        end

        it "deletes the saved window position and does not ask stop to save a new one" do
          window_positions.write("myproject.worktree-PROJ-123", {x: 1, y: 2, width: 3, height: 4})
          allow(git).to receive(:remove_worktree)
          allow(stop_command).to receive(:call).and_return([])
          allow(project_config).to receive(:remove)
          allow(project_settings).to receive(:remove)

          command.call("myproject.worktree-PROJ-123", force: true)

          expect(window_positions.read("myproject.worktree-PROJ-123")).to be_nil
          expect(stop_command).to have_received(:call).with(anything, hash_including(save_position: false))
        end

        context "with the startup locks" do
          let(:locks) { RecordingStartupLocks.new }

          it "deletes the config inside the workspace's startup lock, so template apply never writes it back" do
            held_at_remove = nil
            allow(git).to receive(:remove_worktree)
            allow(stop_command).to receive(:call).and_return([])
            allow(project_config).to receive(:remove) { |_name, **| held_at_remove = locks.held }
            allow(project_settings).to receive(:remove)

            command.call("myproject.worktree-PROJ-123", force: true)

            expect(held_at_remove).to eq("myproject.worktree-PROJ-123")
          end
        end

        it "removes worktree before killing session" do
          input.puts "y"
          input.rewind

          order = []
          allow(git).to receive(:remove_worktree) { order << :remove_worktree }
          allow(stop_command).to receive(:call) {
            order << :kill
            []
          }
          allow(project_config).to receive(:remove) { order << :remove_config }
          allow(project_settings).to receive(:remove) { order << :remove_settings }

          command.call("myproject.worktree-PROJ-123")

          expect(order).to eq([:remove_worktree, :remove_config, :remove_settings, :kill])
        end

        it "reads the custom socket before the config is removed and hands it to stop" do
          tmux = double("tmux", session_name_for: "myproject-wt-PROJ-123")
          kill = described_class.new(git: git, project_config: project_config, project_settings: project_settings,
            stop_command: stop_command, project_detector: project_detector, window_positions: window_positions,
            tmux: tmux, output: output, input: input)
          order = []
          allow(tmux).to receive(:socket_arguments).with("myproject.worktree-PROJ-123") {
            order << :read_socket
            ["-L", "mysock"]
          }
          allow(git).to receive(:remove_worktree)
          allow(project_config).to receive(:remove) { order << :remove_config }
          allow(project_settings).to receive(:remove)
          allow(stop_command).to receive(:call).and_return([])

          kill.call("myproject.worktree-PROJ-123", force: true)

          expect(order).to eq([:read_socket, :remove_config])
          expect(stop_command).to have_received(:call).with(
            ["myproject.worktree-PROJ-123"],
            hash_including(socket_arguments: {"myproject.worktree-PROJ-123" => ["-L", "mysock"]})
          )
        end

        it "reads the session name before the config is removed and hands it to stop" do
          tmux = double("tmux", socket_arguments: nil)
          kill = described_class.new(git: git, project_config: project_config, project_settings: project_settings,
            stop_command: stop_command, project_detector: project_detector, window_positions: window_positions,
            tmux: tmux, output: output, input: input)
          order = []
          allow(tmux).to receive(:session_name_for).with("myproject.worktree-PROJ-123") {
            order << :read_session
            "myproject-wt-PROJ-123"
          }
          allow(git).to receive(:remove_worktree)
          allow(project_config).to receive(:remove) { order << :remove_config }
          allow(project_settings).to receive(:remove)
          allow(stop_command).to receive(:call) { |*, **|
            order << :kill
            []
          }

          kill.call("myproject.worktree-PROJ-123", force: true)

          expect(order).to eq([:read_session, :remove_config, :kill])
          expect(stop_command).to have_received(:call).with(
            ["myproject.worktree-PROJ-123"],
            hash_including(session_names: {"myproject.worktree-PROJ-123" => "myproject-wt-PROJ-123"})
          )
        end

        it "skips confirmation with force flag" do
          allow(git).to receive(:remove_worktree)
          allow(stop_command).to receive(:call).and_return([])
          allow(project_config).to receive(:remove)
          allow(project_settings).to receive(:remove)

          command.call("myproject.worktree-PROJ-123", force: true)

          expect(output.string).not_to include("[y/N]")
          expect(git).to have_received(:remove_worktree).with("/path/to/worktree", force: true)
          expect(output.string).to include("Killing session")
        end

        it "with confirm: false, skips the prompt but still has git re-check before removing" do
          allow(git).to receive(:remove_worktree)
          allow(stop_command).to receive(:call).and_return([])
          allow(project_config).to receive(:remove)
          allow(project_settings).to receive(:remove)

          command.call("myproject.worktree-PROJ-123", confirm: false)

          expect(output.string).not_to include("[y/N]")
          expect(git).to have_received(:unsaved_work).with("/path/to/worktree")
          expect(git).to have_received(:remove_worktree).with("/path/to/worktree", force: false)
        end

        it "with quiet: true, prints nothing and asks Stop to be quiet too" do
          allow(git).to receive(:remove_worktree)
          allow(stop_command).to receive(:call).and_return([])
          allow(project_config).to receive(:remove)
          allow(project_settings).to receive(:remove)

          command.call("myproject.worktree-PROJ-123", force: true, quiet: true)

          expect(output.string).to eq("")
          expect(project_config).to have_received(:remove).with("myproject.worktree-PROJ-123", quiet: true)
          expect(stop_command).to have_received(:call).with(["myproject.worktree-PROJ-123"], quiet: true, warn_inactive: true, save_position: false, session_names: {}, socket_arguments: {})
        end

        it "yields the project after removing the worktree and before removing config or stopping" do
          order = []
          allow(git).to receive(:remove_worktree) { order << :remove_worktree }
          allow(stop_command).to receive(:call) { order << :stop }
          allow(project_config).to receive(:remove) { order << :remove_config }
          allow(project_settings).to receive(:remove) { order << :remove_settings }

          command.call("myproject.worktree-PROJ-123", force: true) { |p| order << [:yield, p] }

          expect(order).to eq([:remove_worktree, [:yield, "myproject.worktree-PROJ-123"], :remove_config, :remove_settings, :stop])
        end

        it "refuses, touching nothing else, when git's re-check finds unsaved work at removal time" do
          input.puts "y"
          input.rewind
          unsaved = {changed_files: 1, unpushed_commits: 0, branch: "feature/x"}
          allow(git).to receive(:remove_worktree).and_raise(Workspace::UnsavedWorkError.new("x", unsaved: unsaved))
          expect(project_config).not_to receive(:remove)
          expect(stop_command).not_to receive(:call)

          expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
            Workspace::UnsavedWorkError, /1 changed file\(s\) and 0 unpushed commit\(s\) on feature\/x.*--force/m
          )
        end

        it "passes force to remove_worktree" do
          allow(git).to receive(:remove_worktree)
          allow(stop_command).to receive(:call).and_return([])
          allow(project_config).to receive(:remove)
          allow(project_settings).to receive(:remove)

          command.call("myproject.worktree-PROJ-123", force: true)

          expect(git).to have_received(:remove_worktree).with("/path/to/worktree", force: true)
        end

        it "ignores missing_ok while the checkout exists" do
          allow(File).to receive(:directory?) { |path| path == "/path/to/worktree" }
          allow(git).to receive(:remove_worktree)
          allow(stop_command).to receive(:call).and_return([])
          allow(project_config).to receive(:remove)
          allow(project_settings).to receive(:remove)

          command.call("myproject.worktree-PROJ-123", confirm: false, missing_ok: true)

          expect(git).to have_received(:unsaved_work)
          expect(git).to have_received(:remove_worktree).with("/path/to/worktree", force: false)
        end
      end

      context "when the checkout directory is gone" do
        let(:order) { [] }

        before do
          allow(git).to receive(:worktree_exists?).with("/path/to/worktree").and_return(false)
          allow(stop_command).to receive(:call) { order << :stop }
          allow(project_config).to receive(:remove) { order << :remove_config }
          allow(project_settings).to receive(:remove) { order << :remove_settings }
        end

        it "still raises without missing_ok" do
          expect { command.call("myproject.worktree-PROJ-123", confirm: false) }.to raise_error(Workspace::Error, /does not appear to be a worktree project/)
          expect(order).to be_empty
        end

        it "with missing_ok, skips the worktree removal and unsaved check but removes everything else" do
          expect(git).not_to receive(:remove_worktree)
          expect(git).not_to receive(:unsaved_work)

          result = command.call("myproject.worktree-PROJ-123", confirm: false, missing_ok: true) { |p| order << [:yield, p] }

          expect(result).to eq("myproject.worktree-PROJ-123")
          expect(order).to eq([[:yield, "myproject.worktree-PROJ-123"], :remove_config, :remove_settings, :stop])
          expect(output.string).to include("Checkout already gone; skipping worktree removal.")
        end
      end
    end

    context "with marker file auto-detection" do
      it "detects project from .workspace-project in current directory" do
        marker_dir = File.join(tmpdir, "worktree-dir")
        Dir.mkdir(marker_dir)
        File.write(File.join(marker_dir, ".workspace-project"), "myproject.worktree-PROJ-123")

        File.write(config_path, YAML.dump("name" => "myproject-wt-PROJ-123", "root" => "/path/to/worktree"))
        allow(git).to receive(:worktree_exists?).with("/path/to/worktree").and_return(true)
        allow(git).to receive(:unsaved_work).with("/path/to/worktree").and_return(nil)
        allow(git).to receive(:remove_worktree)
        allow(stop_command).to receive(:call).and_return([])
        allow(project_config).to receive(:remove)
        allow(project_settings).to receive(:remove)

        cmd = described_class.new(
          git: git, project_config: project_config, project_settings: project_settings,
          stop_command: stop_command, project_detector: project_detector, output: output, input: input
        )
        cmd.call(nil, force: true, working_dir: marker_dir)

        expect(stop_command).to have_received(:call).with(["myproject.worktree-PROJ-123"], quiet: false, warn_inactive: true, save_position: false, session_names: {}, socket_arguments: {})
        expect(output.string).to include("Killing session...")
      end

      it "walks up directories to find .workspace-project" do
        marker_dir = File.join(tmpdir, "worktree-dir")
        sub_dir = File.join(marker_dir, "src", "lib")
        FileUtils.mkdir_p(sub_dir)
        File.write(File.join(marker_dir, ".workspace-project"), "myproject.worktree-PROJ-123")

        File.write(config_path, YAML.dump("name" => "myproject-wt-PROJ-123", "root" => "/path/to/worktree"))
        allow(git).to receive(:worktree_exists?).with("/path/to/worktree").and_return(true)
        allow(git).to receive(:unsaved_work).with("/path/to/worktree").and_return(nil)
        allow(git).to receive(:remove_worktree)
        allow(stop_command).to receive(:call).and_return([])
        allow(project_config).to receive(:remove)
        allow(project_settings).to receive(:remove)

        cmd = described_class.new(
          git: git, project_config: project_config, project_settings: project_settings,
          stop_command: stop_command, project_detector: project_detector, output: output, input: input
        )
        cmd.call(nil, force: true, working_dir: sub_dir)

        expect(stop_command).to have_received(:call).with(["myproject.worktree-PROJ-123"], quiet: false, warn_inactive: true, save_position: false, session_names: {}, socket_arguments: {})
      end

      it "kills the active workspace whose root holds the directory when there is no marker" do
        state = CLITestHelpers::FakeState.new
        state["myproject.worktree-PROJ-123"] = {}
        allow(project_config).to receive(:project_root_for).with("myproject.worktree-PROJ-123").and_return(tmpdir)
        detector = Workspace::ProjectDetector.new(state: state, project_config: project_config)
        sub_dir = File.join(tmpdir, "src").tap { |dir| Dir.mkdir(dir) }

        File.write(config_path, YAML.dump("name" => "myproject-wt-PROJ-123", "root" => "/path/to/worktree"))
        allow(git).to receive(:worktree_exists?).with("/path/to/worktree").and_return(true)
        allow(git).to receive(:remove_worktree)
        allow(stop_command).to receive(:call).and_return([])
        allow(project_config).to receive(:remove)
        allow(project_settings).to receive(:remove)

        cmd = described_class.new(
          git: git, project_config: project_config, project_settings: project_settings,
          stop_command: stop_command, project_detector: detector, output: output, input: input
        )
        cmd.call(nil, force: true, working_dir: sub_dir)

        expect(stop_command).to have_received(:call).with(["myproject.worktree-PROJ-123"], quiet: false, warn_inactive: true, save_position: false, session_names: {}, socket_arguments: {})
      end

      it "raises not_in_workspace when no workspace holds the directory and no project is given" do
        cmd = described_class.new(
          git: git, project_config: project_config, project_settings: project_settings,
          stop_command: stop_command, project_detector: project_detector, output: output, input: input
        )

        expect { cmd.call(nil, working_dir: tmpdir) }.to raise_error(Workspace::Error, /No workspace found for/) { |e|
          expect(e.code).to eq("not_in_workspace")
        }
      end
    end

    context "with unsaved work" do
      before do
        File.write(config_path, YAML.dump("name" => "myproject-wt-PROJ-123", "root" => "/path/to/worktree"))
        allow(git).to receive(:worktree_exists?).with("/path/to/worktree").and_return(true)
      end

      it "refuses to remove a dirty or unpushed worktree before touching anything" do
        allow(git).to receive(:unsaved_work).with("/path/to/worktree")
          .and_return(changed_files: 2, unpushed_commits: 1, branch: "feature/x")
        expect(git).not_to receive(:remove_worktree)
        expect(stop_command).not_to receive(:call)

        expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
          Workspace::Error, /2 changed file\(s\) and 1 unpushed commit\(s\) on feature\/x/
        )
      end

      it "refuses when git cannot answer" do
        allow(git).to receive(:unsaved_work).with("/path/to/worktree").and_return(:unknown)
        expect(git).not_to receive(:remove_worktree)

        expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
          Workspace::Error, /git couldn't answer/
        )
      end

      it "mentions --force as the way out" do
        allow(git).to receive(:unsaved_work).with("/path/to/worktree")
          .and_return(changed_files: 2, unpushed_commits: 1, branch: "feature/x")

        expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
          Workspace::Error, /--force/
        )
      end

      it "proceeds without checking when --force is given" do
        allow(git).to receive(:unsaved_work).with("/path/to/worktree")
          .and_return(changed_files: 2, unpushed_commits: 1, branch: "feature/x")
        allow(git).to receive(:remove_worktree)
        allow(stop_command).to receive(:call).and_return([])
        allow(project_config).to receive(:remove)
        allow(project_settings).to receive(:remove)

        command.call("myproject.worktree-PROJ-123", force: true)

        expect(git).to have_received(:remove_worktree).with("/path/to/worktree", force: true)
      end
    end

    context "with corrupt config" do
      before do
        File.write(config_path, "{{invalid yaml")
      end

      it "raises a friendly error" do
        expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
          Workspace::Error, /Corrupt config file/
        )
      end
    end

    context "with a config containing a disallowed YAML class" do
      before do
        File.write(config_path, "root: !ruby/object {}\n")
      end

      it "raises a friendly error instead of Psych::DisallowedClass" do
        expect { command.call("myproject.worktree-PROJ-123") }.to raise_error(
          Workspace::Error, /Corrupt config file/
        )
      end
    end
  end

  describe "recording worktree_finished" do
    let(:order) { [] }
    let(:event_log) { OrderRecordingEventLog.new(order: order) }
    let(:name) { "myproject.worktree-PROJ-123" }

    subject(:command) do
      described_class.new(git: git, project_config: project_config, project_settings: project_settings,
        stop_command: stop_command, project_detector: project_detector, event_log: event_log, output: output, input: input)
    end

    before do
      File.write(config_path, YAML.dump("name" => "myproject-wt-PROJ-123", "root" => "/path/to/worktree"))
      allow(git).to receive(:worktree_exists?).with("/path/to/worktree").and_return(true)
      allow(git).to receive(:unsaved_work).and_return(nil)
      allow(git).to receive(:remove_worktree)
      allow(stop_command).to receive(:call).and_return([])
      allow(project_config).to receive(:remove)
      allow(project_settings).to receive(:remove)
    end

    it "records the outcome under the workspace once the worktree is removed, with no path" do
      command.call(name, confirm: false)

      expect(event_log.events).to eq([{"type" => "worktree_finished", "project" => name, "data" => {"workspace" => name, "outcome" => "abandoned"}}])
    end

    it "records the event only after the worktree, config and settings are removed, and before the session stops" do
      allow(git).to receive(:remove_worktree) { order << :worktree }
      allow(project_config).to receive(:remove) { order << :config }
      allow(project_settings).to receive(:remove) { order << :settings }
      allow(stop_command).to receive(:call) {
        order << :stop
        []
      }

      command.call(name, confirm: false)

      expect(order).to eq(%i[worktree config settings event stop])
    end

    it "records discarded for a forced kill and the caller's outcome otherwise" do
      command.call(name, force: true)
      command.call(name, confirm: false, outcome: "merged")

      expect(event_log.events.map { |e| e["data"]["outcome"] }).to eq(%w[discarded merged])
    end

    it "records nothing when the user cancels" do
      input.puts "n"
      input.rewind

      command.call(name)

      expect(event_log.events).to be_empty
    end

    it "records nothing when git refuses to remove the worktree" do
      allow(git).to receive(:remove_worktree).and_raise(Workspace::UnsavedWorkError.new("x", unsaved: {changed_files: 1, unpushed_commits: 0, branch: "b"}))

      expect { command.call(name, confirm: false) }.to raise_error(Workspace::UnsavedWorkError)

      expect(event_log.events).to be_empty
    end

    it "still removes the config and stops the session when the log can't be written" do
      broken = described_class.new(git: git, project_config: project_config, project_settings: project_settings,
        stop_command: stop_command, project_detector: project_detector,
        event_log: CLITestHelpers.unwritable_event_log(tmpdir), output: output, input: input)

      expect(broken.call(name, force: true)).to eq(name)

      expect(project_config).to have_received(:remove)
      expect(stop_command).to have_received(:call)
    end
  end
end

RSpec.describe Workspace::Commands::Kill, "task archiving" do
  let(:tmpdir) { Dir.mktmpdir }
  let(:project_config) { double("project_config", remove: nil) }
  let(:git) { double("git", worktree_exists?: true, unsaved_work: nil, remove_worktree: nil) }
  let(:stop_command) { double("stop_command", call: []) }
  let(:task_store) { double("task_store", archive: nil) }
  let(:name) { "myproject.worktree-PROJ-123" }
  let(:config_path) { File.join(tmpdir, "workspace.#{name}.yml") }

  subject(:command) do
    described_class.new(git: git, project_config: project_config, project_settings: double("settings", remove: nil),
      stop_command: stop_command, project_detector: double("detector"), task_store: task_store,
      output: StringIO.new, input: StringIO.new)
  end

  before do
    File.write(config_path, YAML.dump("root" => "/path/to/worktree"))
    allow(project_config).to receive(:config_path_for).with(name).and_return(config_path)
  end

  after { FileUtils.remove_entry(tmpdir) }

  it "ends the project's workflow runs once the worktree is removed, before the session stops, and says which" do
    order = []
    out = StringIO.new
    runs = double("workflow_runs")
    allow(runs).to receive(:workspace_killed) do |workspace, actor:, via:|
      order << [:runs, workspace, actor, via]
      {"cancelled" => %w[wr_1 wr_2], "failed" => ["wr_3"]}
    end
    allow(git).to receive(:remove_worktree) { order << :remove }
    allow(stop_command).to receive(:call) { order << :stop }
    with_runs = described_class.new(git: git, project_config: project_config, project_settings: double("settings", remove: nil),
      stop_command: stop_command, project_detector: double("detector"), workflow_runs: runs, output: out, input: StringIO.new)

    with_runs.call(name, confirm: false)

    expect(order).to eq([:remove, [:runs, name, "person", nil], :stop])
    expect(out.string).to include("Cancelled workflow run wr_1.\nCancelled workflow run wr_2.\n" \
      "Warning: workflow run wr_3 could not be ended (its run file may be malformed). If it holds a lock, free it with `workspace lock clear NAME`.\n")
  end

  it "hands the resolved agent caller to the runs it ends" do
    runs = double("workflow_runs", workspace_killed: {"cancelled" => [], "failed" => []})
    with_runs = described_class.new(git: git, project_config: project_config, project_settings: double("settings", remove: nil),
      stop_command: stop_command, project_detector: double("detector"), workflow_runs: runs, caller_identity: FixedCaller.agent(pane: "%7"), output: StringIO.new, input: StringIO.new)

    with_runs.call(name, confirm: false)

    expect(runs).to have_received(:workspace_killed).with(name, actor: "agent", via: {"kind" => "claude", "pane" => "%7", "session" => nil})
  end

  it "ends no run when the kill is refused for unsaved work" do
    runs = double("workflow_runs", workspace_killed: {"cancelled" => [], "failed" => []})
    allow(git).to receive(:unsaved_work).and_return(changed_files: 1, unpushed_commits: 0, branch: "x")
    with_runs = described_class.new(git: git, project_config: project_config, project_settings: double("settings", remove: nil),
      stop_command: stop_command, project_detector: double("detector"), workflow_runs: runs, output: StringIO.new, input: StringIO.new)

    expect { with_runs.call(name, confirm: false) }.to raise_error(Workspace::UnsavedWorkError)
    expect(runs).not_to have_received(:workspace_killed)
  end

  it "archives the task as abandoned after removing the worktree" do
    order = []
    allow(git).to receive(:remove_worktree) { order << :remove }
    allow(task_store).to receive(:archive) { order << :archive }

    command.call(name, confirm: false)

    expect(task_store).to have_received(:archive).with(name, outcome: "abandoned")
    expect(order).to eq([:remove, :archive])
  end

  it "archives the task as discarded under --force" do
    command.call(name, force: true)

    expect(task_store).to have_received(:archive).with(name, outcome: "discarded")
  end

  it "archives with the outcome the caller gives" do
    command.call(name, confirm: false, outcome: "merged")

    expect(task_store).to have_received(:archive).with(name, outcome: "merged")
  end

  it "keeps the task when the worktree can't be removed" do
    allow(git).to receive(:remove_worktree).and_raise(Workspace::UnsavedWorkError.new("x", unsaved: :unknown))

    expect { command.call(name, confirm: false) }.to raise_error(Workspace::UnsavedWorkError)
    expect(task_store).not_to have_received(:archive)
  end

  it "still removes the config, settings and session, with a warning, when the task can't be archived" do
    out = StringIO.new
    command = described_class.new(git: git, project_config: project_config, project_settings: (settings = double("settings", remove: nil)),
      stop_command: stop_command, project_detector: double("detector"), task_store: task_store, output: out, input: StringIO.new)
    allow(task_store).to receive(:archive).and_raise(Workspace::Error, "Could not access task store at /x")

    expect(command.call(name, confirm: false)).to eq(name)

    expect(out.string).to include("Warning: could not archive the task for #{name}: Could not access task store at /x")
    expect(project_config).to have_received(:remove).with(name, quiet: false)
    expect(settings).to have_received(:remove).with(name)
    expect(stop_command).to have_received(:call)
  end

  it "keeps the task when the user cancels" do
    command = described_class.new(git: git, project_config: project_config, project_settings: double("settings"),
      stop_command: stop_command, project_detector: double("detector"), task_store: task_store,
      output: StringIO.new, input: StringIO.new("n\n"))

    command.call(name)

    expect(task_store).not_to have_received(:archive)
  end
end

RSpec.describe Workspace::Commands::Kill, "stopping the agent daemon" do
  let(:tmpdir) { Dir.mktmpdir }
  let(:git) { double("git") }
  let(:project_config) { double("project_config") }
  let(:project_settings) { double("project_settings") }
  let(:stop_command) { double("stop_command", call: nil) }
  let(:project_detector) { Workspace::ProjectDetector.new(state: CLITestHelpers::FakeState.new, project_config: project_config) }
  let(:name) { "myproject.worktree-PROJ-123" }
  let(:config_path) { File.join(tmpdir, "workspace.myproject.worktree-PROJ-123.yml") }
  let(:command) do
    described_class.new(git: git, project_config: project_config, project_settings: project_settings,
      stop_command: stop_command, project_detector: project_detector, output: StringIO.new, input: StringIO.new)
  end

  after { FileUtils.remove_entry(tmpdir) }

  before do
    allow(project_config).to receive(:config_path_for).with(name).and_return(config_path)
    File.write(config_path, YAML.dump("name" => "myproject-wt-PROJ-123", "root" => "/path/to/worktree"))
    allow(git).to receive(:worktree_exists?).with("/path/to/worktree").and_return(true)
    allow(git).to receive(:remove_worktree)
    allow(project_config).to receive(:remove)
    allow(project_settings).to receive(:remove)
  end

  it "hands the project name to Stop, which stops the agent daemon by name" do
    command.call(name, force: true)

    expect(stop_command).to have_received(:call).with([name], hash_including(save_position: false)).once
  end

  it "has no daemon stopper of its own, so a refusal is warned about once, by Stop" do
    expect(described_class.instance_method(:initialize).parameters.map(&:last)).not_to include(:daemon_stopper)
  end
end

RSpec.describe Workspace::Commands::Kill, "clearing leftovers" do
  let(:tmpdir) { Dir.mktmpdir }
  let(:project_config) { double("project_config", remove: nil) }
  let(:git) { double("git", worktree_exists?: true, unsaved_work: nil, remove_worktree: nil) }
  let(:stop_command) { double("stop_command", call: []) }
  let(:name) { "myproject.worktree-PROJ-123" }
  let(:config_path) { File.join(tmpdir, "workspace.#{name}.yml") }
  let(:no_queue) { {items: [], runs_going: [], warnings: []} }
  let(:leftovers) do
    double("leftovers", clear: {inbox: 0, asks: 0, warnings: []}, queued_work: {items: [], starting: [], unreadable: []}, cancel_queued: no_queue)
  end
  let(:runs) { double("workflow_runs", workspace_killed: {"cancelled" => [], "failed" => []}) }
  let(:out) { StringIO.new }

  def build(input: StringIO.new, leftovers: self.leftovers)
    described_class.new(git: git, project_config: project_config, project_settings: double("settings", remove: nil),
      stop_command: stop_command, project_detector: double("detector"), workflow_runs: runs, leftovers: leftovers,
      output: out, input: input)
  end

  before do
    File.write(config_path, YAML.dump("root" => "/path/to/worktree"))
    allow(project_config).to receive(:config_path_for).with(name).and_return(config_path)
  end

  after { FileUtils.remove_entry(tmpdir) }

  it "hands the resolved agent caller to the items it ends and the records it clears" do
    by_agent = described_class.new(git: git, project_config: project_config, project_settings: double("settings", remove: nil),
      stop_command: stop_command, project_detector: double("detector"), workflow_runs: runs, leftovers: leftovers,
      caller_identity: FixedCaller.agent(pane: "%7"), output: out, input: StringIO.new)

    by_agent.call(name, confirm: false)

    via = {"kind" => "claude", "pane" => "%7", "session" => nil}
    expect(leftovers).to have_received(:cancel_queued).with(name, ends_runs: true, actor: "agent", via: via)
    expect(leftovers).to have_received(:clear).with(name, reason: "workspace_killed", actor: "agent", via: via)
  end

  it "clears the project's leftovers with the workspace_killed reason, after its runs end" do
    order = []
    allow(runs).to receive(:workspace_killed) {
      order << :runs
      {"cancelled" => [], "failed" => []}
    }
    allow(leftovers).to receive(:clear) { |*args, **opts|
      order << [:clear, args, opts]
      {inbox: 0, asks: 0, warnings: []}
    }

    command = build
    command.call(name, confirm: false)

    expect(order).to eq([:runs, [:clear, [name], {actor: "person", reason: "workspace_killed", via: nil}]])
    expect(command.leftovers_result).to eq(inbox: 0, asks: 0, warnings: [], queue: no_queue)
  end

  it "says what it closed only when something was closed" do
    allow(leftovers).to receive(:clear).and_return({inbox: 2, asks: 1, warnings: []})
    build.call(name, confirm: false)
    expect(out.string).to include("Closed 2 inbox items and 1 question.\n")

    out.truncate(0)
    out.rewind
    allow(leftovers).to receive(:clear).and_return({inbox: 0, asks: 0, warnings: []})
    build.call(name, confirm: false)
    expect(out.string).not_to include("Closed")
  end

  it "prints each warning and still returns the project" do
    allow(leftovers).to receive(:clear).and_return({inbox: 0, asks: 0, warnings: ["Could not resolve the inbox items of x: boom"]})

    expect(build.call(name, confirm: false)).to eq(name)

    expect(out.string).to include("Warning: Could not resolve the inbox items of x: boom\n")
    expect(stop_command).to have_received(:call)
  end

  it "keeps its lines off the caller's stream when quiet" do
    allow(leftovers).to receive(:clear).and_return({inbox: 1, asks: 1, warnings: ["w"]})

    build.call(name, confirm: false, quiet: true)

    expect(out.string).to eq("")
  end

  it "clears nothing when the prompt is declined" do
    command = build(input: StringIO.new("n\n"))

    command.call(name)

    expect(leftovers).not_to have_received(:clear)
    expect(command.leftovers_result).to be_nil
  end

  it "leaves the stores alone without a leftovers collaborator" do
    command = build(leftovers: nil)

    expect(command.call(name, confirm: false)).to eq(name)
    expect(command.leftovers_result).to be_nil
    expect(out.string).not_to include("Closed")
  end
end

RSpec.describe Workspace::Commands::Kill, "work queue items" do
  let(:tmpdir) { Dir.mktmpdir }
  let(:name) { "app.worktree-x" }
  let(:config_path) { File.join(tmpdir, "workspace.#{name}.yml") }
  let(:project_config) { double("project_config", remove: nil, config_path_for: config_path) }
  let(:git) { double("git", worktree_exists?: true, unsaved_work: nil, remove_worktree: nil, worktree_branch: "fix") }
  let(:dev) { double("dev", down_when_held: {stopped: false, exit_code: 0}) }
  let(:stop_command) { double("stop_command", call: []) }
  let(:runs) { double("workflow_runs", workspace_killed: {"cancelled" => [], "failed" => []}) }
  let(:own) { {"workspace" => name} }
  let(:app) { {"project" => "app"} }
  let(:found) { {items: [], starting: [], unreadable: []} }
  let(:ended) { {items: [], runs_going: [], warnings: []} }
  let(:leftovers) { double("leftovers", clear: {inbox: 0, asks: 0, warnings: []}, queued_work: found, cancel_queued: ended) }
  let(:out) { StringIO.new }
  let(:input) { StringIO.new }

  subject(:command) do
    described_class.new(git: git, project_config: project_config, project_settings: double("settings", remove: nil), stop_command: stop_command,
      project_detector: double("detector"), workflow_runs: runs, dev: dev, leftovers: leftovers, output: out, input: input)
  end

  before { File.write(config_path, YAML.dump("root" => "/path/to/worktree")) }

  after { FileUtils.remove_entry(tmpdir) }

  def queued(id, queue: own, what: "rpiv fix login", **extra)
    {"id" => id, "state" => "queued", "what" => what, "queue" => queue}.merge(extra.transform_keys(&:to_s))
  end

  def refusal(**options)
    command.call(name, **options)
    nil
  rescue Workspace::Error => e
    e
  end

  # The lines of a text that name a `work-queue` command, each of which must address its queue.
  def queue_commands(text) = text.lines.grep(/work-queue (?:rm|cancel|advance|status)/)

  it "refuses over queued items before anything changes, naming each and how to clear the way" do
    found[:items] = [queued("aaaa1111"), queued("bbbb2222", what: "bugfix \e[31m"), queued("cccc3333", queue: app)]
    error = refusal(confirm: false)

    expect(error.code).to eq("queued_work")
    expect(error.message.lines.first).to eq("'#{name}' still has 3 work queue items: aaaa1111, bbbb2222, cccc3333.\n")
    expect(error.message).to include("  aaaa1111 (rpiv fix login) is queued\n", "  bbbb2222 (bugfix \\e[31m) is queued\n", "  cccc3333 (rpiv fix login) is queued in the queue of project app\n",
      "  workspace work-queue rm aaaa1111 bbbb2222 --name #{name}\n", "  workspace work-queue rm cccc3333 --project app\n", "--force also skips the unsaved-work check.")
    expect(queue_commands(error.message)).to all(match(/--name #{Regexp.escape(name)}$|--project app$/))
    expect(error.retry).to eq("flags" => ["--force"], "destructive" => true)
    expect(error.details).to eq("workspace" => name, "items" => found[:items], "unreadable" => [], "next_actions" => [
      Workspace::NextAction.build("work-queue rm", "aaaa1111", "bbbb2222", "--name", name), Workspace::NextAction.build("work-queue rm", "cccc3333", "--project", "app")
    ])
    expect(leftovers).to have_received(:queued_work).with(name, ends_runs: true)
    expect(leftovers).not_to have_received(:cancel_queued)
    expect(git).not_to have_received(:remove_worktree)
    expect(dev).not_to have_received(:down_when_held)
    expect(out.string).to eq("")
  end

  it "checks for unsaved work first" do
    found[:items] = [queued("aaaa1111")]
    allow(git).to receive(:unsaved_work).and_return(changed_files: 1, unpushed_commits: 0, branch: "x")

    expect(refusal(confirm: false)).to be_a(Workspace::UnsavedWorkError)
      .and have_attributes(message: end_with("Commit/push, or rerun with --force. That also ends its work queue item: aaaa1111."))

    found[:items] = []
    expect(refusal(confirm: false).message).to end_with("Commit/push, or rerun with --force.")
  end

  it "names the run and workspace of a current item whose run would go on, and offers to cancel it in its own queue" do
    found[:items] = [queued("aaaa1111", state: "active", run_id: "wr_1", run_workspace: "app.worktree-y"),
      queued("bbbb2222", queue: app, state: "held", run_id: "wr_2", run_workspace: nil)]
    error = refusal(confirm: false)

    expect(error.message).to include("aaaa1111 (rpiv fix login) is active; its run wr_1 is going in 'app.worktree-y' and would go on (cancel ends it)\n",
      "bbbb2222 (rpiv fix login) is held in the queue of project app; its run wr_2 can't be read, so it may still be going (cancel would only record the item as cancelled, not end the run)\n")
    expect(error.details["next_actions"]).to eq([Workspace::NextAction.build("work-queue cancel", "aaaa1111", "--name", name),
      Workspace::NextAction.build("work-queue cancel", "bbbb2222", "--project", "app")])
  end

  it "offers a pass for an item whose start died, as rm and cancel both refuse it" do
    found[:items] = [queued("aaaa1111", state: "starting")]

    error = refusal(confirm: false)

    why = "It settles the item whose start died, and may start the next item of the queue."
    expect(error.details["next_actions"]).to eq([Workspace::NextAction.build("work-queue advance", "--name", name, why: why)])
    expect(error.message).to include("aaaa1111 (rpiv fix login) is marked as starting, but the process that was starting it is gone (advance settles it, and may start the next item of the queue)\n")
  end

  it "offers no pass of its own queue when its checkout is on no branch, where a pass refuses, but one of a project's" do
    allow(git).to receive(:worktree_branch).with("/path/to/worktree").and_return(nil)
    found[:items] = [queued("aaaa1111", state: "starting"), queued("bbbb2222", state: "starting", queue: app)]

    error = refusal(confirm: false)

    expect(error.details["next_actions"].map { |action| action["args"] }).to eq([["--project", "app"]])
    expect(error.message).to include("aaaa1111 (rpiv fix login) is marked as starting, but the process that was starting it is gone (only --force takes it out of the queue, as no pass can run in this checkout)\n",
      "bbbb2222 (rpiv fix login) is marked as starting, but the process that was starting it is gone in the queue of project app (advance settles it, and may start the next item of the queue)\n")
  end

  [false, true].each do |force|
    it "refuses over a start that is under way #{force ? "with" : "without"} force" do
      found[:starting] = [queued("aaaa1111", queue: app, state: "starting")]
      found[:items] = [queued("bbbb2222")]
      error = refusal(confirm: false, force: force)

      expect(error.code).to eq("item_starting")
      expect(error.message.lines.first).to include("aaaa1111", name)
      expect(error.message).to include("--force does not skip this")
      expect(error.details).to eq("workspace" => name, "id" => "aaaa1111", "items" => found[:starting],
        "next_actions" => [Workspace::NextAction.build("work-queue status", "--project", "app")])
      expect(error.retry).to eq("flags" => [], "destructive" => false)
      expect(git).not_to have_received(:remove_worktree)
    end
  end

  describe "a queue that can't be read" do
    def unreadable(queue) = {"queue" => queue, "path" => "/state/q.json", "message" => "boom"}

    it "refuses when it is the workspace's own" do
      found[:unreadable] = [unreadable(own)]
      error = refusal(confirm: false)

      expect(error.code).to eq("queued_work")
      expect(error.message.lines.first).to eq("The work queue of '#{name}' can't be read, so what it holds is unknown: /state/q.json: boom\n")
      expect(error.details).to include("items" => [], "unreadable" => found[:unreadable], "next_actions" => [])
      expect(error.retry["flags"]).to eq(["--force"])
    end

    it "goes on with force, leaving the one warning to the step that could not end its items" do
      found[:unreadable] = [unreadable(own)]
      ended[:warnings] = ["Could not end the items of #{name} in the queue of #{name}: /state/q.json: boom"]

      expect(refusal(force: true)).to be_nil
      expect(out.string.lines.grep(/q\.json/)).to eq(["Warning: #{ended[:warnings].first}\n"])
      expect(git).to have_received(:remove_worktree)
    end

    it "only warns when it is a project's, before the prompt" do
      found[:unreadable] = [unreadable(app)]
      input.string = "n\n"

      expect(refusal).to be_nil
      expect(out.string.index("Warning: The work queue of project app can't be read")).to be < out.string.index("[y/N]")
      expect(out.string).to include("/state/q.json: boom")
    end
  end

  it "ends the items under force straight after the removal, before the runs end and the stores are cleared" do
    found[:items] = [queued("aaaa1111")]
    order = []
    allow(git).to receive(:remove_worktree) { order << :remove }
    allow(leftovers).to receive(:cancel_queued) do |*args, **options|
      order << [:cancel_queued, args, options]
      ended
    end
    allow(runs).to receive(:workspace_killed) do
      order << :runs
      {"cancelled" => [], "failed" => []}
    end
    allow(leftovers).to receive(:clear) do
      order << :clear
      {inbox: 0, asks: 0, warnings: []}
    end
    allow(stop_command).to receive(:call) { order << :stop }
    start_made_branch
    allow(git).to receive(:delete_branch) { (order << :branch) && [true, ""] }
    allow(git).to receive(:delete_remote_branch) { (order << :remote_branch) && [:deleted, nil] }

    command.call(name, force: true, delete_branch: true, delete_remote: true)

    expect(order).to eq([:remove, [:cancel_queued, [name], {actor: "person", ends_runs: true, via: nil}], :runs, :branch, :remote_branch, :clear, :stop])
  end

  # A pushed branch that `start` made, so that both branch deletions are due.
  def start_made_branch
    allow(git).to receive_messages(worktree_branch: "x", common_dir_from_files: "/repo/.git", workspace_created_branch?: true, remotes?: true,
      upstream_config: ["origin", "refs/heads/x"], default_branch_name: "main")
  end

  it "has ended the runs of the items it recorded when the branch deletion raises" do
    start_made_branch
    allow(git).to receive(:delete_branch).and_raise(Workspace::Error, "git hung")

    expect(refusal(force: true, delete_branch: true).message).to eq("git hung")
    expect(leftovers).to have_received(:cancel_queued)
    expect(runs).to have_received(:workspace_killed).with(name, actor: "person", via: nil)
  end

  it "ends the items of a checkout already gone too" do
    allow(git).to receive(:worktree_exists?).and_return(false)

    command.call(name, force: true, missing_ok: true)

    expect(git).not_to have_received(:remove_worktree)
    expect(leftovers).to have_received(:cancel_queued).with(name, ends_runs: true, actor: "person", via: nil)
  end

  it "leaves the queue as it was when the worktree can't be removed" do
    found[:items] = [queued("aaaa1111")]
    allow(git).to receive(:remove_worktree).and_raise(Workspace::Error, "locked")

    expect(refusal(force: true).message).to eq("locked")
    expect(leftovers).not_to have_received(:cancel_queued)
  end

  it "ends the current item of a run that ends here without force too, and says so" do
    ended[:items] = [{"id" => "aaaa1111", "what" => "rpiv \e[31m", "outcome" => "cancelled", "reason" => "workspace_gone", "run_id" => "wr_1", "queue" => own}]

    command.call(name, confirm: false)

    expect(out.string).to include("Ended work queue item aaaa1111 (rpiv \\e[31m) as cancelled.\n")
    expect(command.leftovers_result[:queue]).to eq(ended)
  end

  it "still says what it did with the queue when a later step fails" do
    ended[:items] = [{"id" => "aaaa1111", "what" => "rpiv", "outcome" => "cancelled", "reason" => "workspace_gone", "run_id" => nil, "queue" => own}]
    allow(leftovers).to receive(:clear).and_raise(Errno::EACCES)

    expect { command.call(name, confirm: false) }.to raise_error(Errno::EACCES)

    expect(command.leftovers_result).to be_nil
    expect(command.queue_result).to eq(ended)
  end

  it "names a run left going, and prints every warning" do
    ended[:items] = [{"id" => "aaaa1111", "what" => "rpiv", "outcome" => "skipped", "reason" => "workspace_gone", "run_id" => "wr_1", "queue" => own}]
    ended[:runs_going] = [{"run_id" => "wr_1", "workspace" => "app.worktree-y", "id" => "aaaa1111", "queue" => own}]
    ended[:warnings] = ["Item bbbb2222 is still being started by another process, so it was left in the queue of #{name}.", "second"]

    command.call(name, force: true)

    expect(out.string).to include("Ended work queue item aaaa1111 (rpiv) as skipped.\n",
      "Warning: Run wr_1 of work queue item aaaa1111 is still going in 'app.worktree-y'; it was left alone. End it with: workspace workflow cancel wr_1\n",
      "Warning: Item bbbb2222 is still being started by another process, so it was left in the queue of #{name}.\n", "Warning: second\n")
  end

  it "does not call a run left going whose workspace the caller removes next" do
    ended[:runs_going] = [{"run_id" => "wr_1", "workspace" => "app.worktree-y", "id" => "aaaa1111", "queue" => own}]

    command.call(name, force: true, also_removed: ["app.worktree-y"])

    expect(out.string).to include("Run wr_1 of work queue item aaaa1111 ends with 'app.worktree-y', which is removed next.\n")
    expect(out.string).not_to include("left alone")
  end

  it "names the item, recorded as cancelled, of a run that could not be ended" do
    ended[:items] = [{"id" => "aaaa1111", "what" => "rpiv", "outcome" => "cancelled", "reason" => "workspace_gone", "run_id" => "wr_1", "queue" => own}]
    allow(runs).to receive(:workspace_killed).and_return("cancelled" => [], "failed" => %w[wr_1 wr_2])

    command.call(name, force: true)

    expect(out.string).to match(/workflow run wr_1 could not be ended.* Its work queue item aaaa1111 is recorded as cancelled, though the run may still be going\.$/)
    expect(out.string).to match(/workflow run wr_2 could not be ended.*`workspace lock clear NAME`\.$/)
    queue = command.leftovers_result[:queue]
    expect(described_class.queue_row(queue)).to include(
      warnings: [{"code" => "run_still_going", "message" => "Run wr_1 could not be ended and may still be going, though its work queue item aaaa1111 is recorded as cancelled."}],
      next_actions: [Workspace::NextAction.build("workflow cancel", "wr_1")]
    )
    expect(queue[:warnings]).to match([/\Aworkflow run wr_2 could not be ended/])
  end

  describe "a change while the prompt waits" do
    def after_prompt(late)
      answers = [found, late]
      allow(leftovers).to receive(:queued_work) { answers.shift }
    end

    it "refuses over an item added then, after the dev environment stopped and before the removal" do
      input.string = "y\n"
      after_prompt({items: [queued("aaaa1111")], starting: [], unreadable: []})

      expect(refusal.code).to eq("queued_work")
      expect(dev).to have_received(:down_when_held)
      expect(git).not_to have_received(:remove_worktree)
      expect(leftovers).not_to have_received(:cancel_queued)
    end

    it "refuses over a start made since the first check, with force too" do
      after_prompt({items: [], starting: [queued("aaaa1111", state: "starting")], unreadable: []})

      expect(refusal(force: true).code).to eq("item_starting")
      expect(git).not_to have_received(:remove_worktree)
    end
  end

  it "keeps cancel_queued apart from force when the caller does" do
    found[:items] = [queued("aaaa1111")]

    expect(refusal(force: true, cancel_queued: false).code).to eq("queued_work")
    expect(refusal(confirm: false, cancel_queued: true)).to be_nil
    expect(git).to have_received(:unsaved_work).once
    expect(git).to have_received(:remove_worktree).with("/path/to/worktree", force: false)
  end

  describe "#refuse_queued_work!" do
    it "gives the warnings to the caller and prints nothing" do
      found[:unreadable] = [{"queue" => app, "path" => "/state/q.json", "message" => "/state/q.json is\nbad"}]

      expect(command.refuse_queued_work!(name)).to eq(["The work queue of project app can't be read, so any item it holds for '#{name}' is not looked at: /state/q.json is\\nbad"])
      expect(out.string).to eq("")
    end

    it "has nothing to say without a leftovers collaborator" do
      bare = described_class.new(git: git, project_config: project_config, project_settings: double, stop_command: stop_command, project_detector: double, output: out, input: input)

      expect(bare.refuse_queued_work!(name)).to eq([])
    end
  end

  describe ".queue_plan_lines" do
    it "says what would become of each item, and of its run" do
      items = [queued("aaaa1111", what: "rpiv \e[31m"), queued("bbbb2222", state: "starting"), queued("cccc3333", state: "active", run_id: "wr_1", run_workspace: "app.worktree-y"),
        queued("dddd4444", state: "active", run_id: "wr_2", run_workspace: "app.worktree-z"), queued("eeee5555", state: "held", run_id: "wr_3", run_workspace: nil)]

      expect(described_class.queue_plan_lines(items, removed: ["app.worktree-z"])).to eq([
        "cancels work queue item aaaa1111 (rpiv \\e[31m)", "ends work queue item bbbb2222 (rpiv fix login), whose start died",
        "skips work queue item cccc3333 (rpiv fix login); its run wr_1 goes on in 'app.worktree-y'",
        "ends work queue item dddd4444 (rpiv fix login); its run wr_2 ends with 'app.worktree-z', which is removed too",
        "skips work queue item eeee5555 (rpiv fix login); its run wr_3 can't be read, so it may still be going"
      ])
    end
  end

  it "does not say that a run in the removed workspace ends, or still goes there, for a command that ends no run" do
    items = [queued("aaaa1111", state: "active", run_id: "wr_1", run_workspace: name)]
    expect(described_class.queue_plan_lines(items, removed: [name], ends_runs: false)).to eq(["skips work queue item aaaa1111 (rpiv fix login); its run wr_1 is not ended, though '#{name}' is removed"])

    ended[:items] = [{"id" => "aaaa1111", "what" => "rpiv", "outcome" => "skipped", "reason" => "workspace_gone", "run_id" => "wr_1", "queue" => own}]
    ended[:runs_going] = [{"run_id" => "wr_1", "workspace" => name, "id" => "aaaa1111", "queue" => own}]
    sentence = "Run wr_1 of work queue item aaaa1111 was going in '#{name}', which is now removed; the run was not ended."
    expect(described_class.queue_lines(ended, gone: [name])).to include("Warning: #{sentence} End it with: workspace workflow cancel wr_1")
    expect(described_class.queue_row(ended, gone: [name])[:warnings]).to eq([{"code" => "run_still_going", "message" => sentence}])
  end

  it "names in .queue_lines a run that could not be ended, for a caller whose kill was quiet" do
    ended[:runs_failed] = [{"run_id" => "wr_1", "id" => "aaaa1111"}]

    expect(described_class.queue_lines(ended)).to eq(["Warning: Run wr_1 could not be ended and may still be going, though its work queue item aaaa1111 is recorded as cancelled. " \
      "End it with: workspace workflow cancel wr_1"])
  end

  describe ".queue_row" do
    it "adds nothing when no item was ended" do
      expect(described_class.queue_row(nil)).to eq({})
      expect(described_class.queue_row(ended)).to eq({})
    end

    it "lists the items, and for a run left going the warning and the action that ends it" do
      ended[:items] = [{"id" => "aaaa1111", "what" => "rpiv", "outcome" => "skipped", "reason" => "workspace_gone", "run_id" => "wr_1", "queue" => app}]
      listed = [{"id" => "aaaa1111", "outcome" => "skipped", "reason" => "workspace_gone", "run_id" => "wr_1", "queue" => app}]
      expect(described_class.queue_row(ended)).to eq(queue_cancelled: listed)

      ended[:runs_going] = [{"run_id" => "wr_1", "workspace" => "app.worktree-y", "id" => "aaaa1111", "queue" => app}]
      expect(described_class.queue_row(ended)).to eq(queue_cancelled: listed,
        warnings: [{"code" => "run_still_going", "message" => "Run wr_1 of work queue item aaaa1111 is still going in 'app.worktree-y'; it was left alone."}],
        next_actions: [Workspace::NextAction.build("workflow cancel", "wr_1")])
    end
  end
end
