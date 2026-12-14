require "spec_helper"

# Each shared fake is held to the real class it stands for (the accepts-every-call rule in
# spec/support/fake_contract.rb). A section that adds a shared fake adds one describe block here.
RSpec.describe "fake contracts" do
  describe FakeContract do
    let(:real) do
      Class.new do
        def two(a, b, lines: 1, all: false) = nil

        def with_optional(a, b = nil) = nil

        def open(a, **opts) = nil
      end
    end

    def problems_for(&body)
      fake = Class.new(&body)
      described_class.problems(fake, real)
    end

    it "accepts a fake that takes the same positionals and every keyword by name or by **" do
      expect(problems_for { def two(_a, _b, **) = nil }).to be_empty
      expect(problems_for { def two(_a, _b, lines: 1, all: false) = nil }).to be_empty
    end

    it "fails when a keyword the real method takes is dropped" do
      expect(problems_for { def two(_a, _b, lines: 1) = nil }).to eq(["two: the fake does not accept all:"])
    end

    it "fails when the fake requires an argument the real method does not" do
      expect(problems_for { def two(_a, _b, _c) = nil }.first).to include("requires 3 positionals")
      expect(problems_for { def two(_a, _b, lines:, all: false) = nil }).to eq(["two: the fake requires lines:, the real method does not"])
    end

    it "fails when the fake has no room for an optional positional or a free keyword" do
      expect(problems_for { def with_optional(_a) = nil }.first).to include("at most")
      expect(problems_for { def open(_a) = nil }).to eq(["open: the real method takes any keyword, the fake does not"])
    end

    it "fails on a method the real class lacks, unless it is a control method" do
      fake = Class.new { def invented = nil }
      expect(described_class.problems(fake, real).first).to include("is not a method of")
      expect(described_class.problems(fake, real, control: [:invented])).to be_empty
    end
  end

  describe FakeLockIdentity do
    it "accepts every call the real LockHolder takes" do
      expect(FakeContract.problems(described_class, Workspace::LockHolder, control: [:kill, :end_run])).to be_empty
    end
  end

  describe FakeTmux do
    it "accepts every call Workspace::Tmux accepts" do
      expect(FakeContract.problems(described_class, Workspace::Tmux, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe FakePane do
    it "accepts every call Workspace::Pane accepts" do
      expect(FakeContract.problems(described_class, Workspace::Pane, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe FakePaneFactory do
    it "accepts every call Workspace::PaneFactory accepts" do
      expect(FakeContract.problems(described_class, Workspace::PaneFactory, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe FakeGit do
    it "accepts every call Workspace::Git accepts" do
      expect(FakeContract.problems(described_class, Workspace::Git, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingComposer do
    it "accepts every call Workspace::InstructionComposer accepts" do
      expect(FakeContract.problems(described_class, Workspace::InstructionComposer, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingGitExclude do
    it "accepts every call Workspace::GitExclude accepts" do
      expect(FakeContract.problems(described_class, Workspace::GitExclude, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingRunChange do
    it "accepts every call Workspace::WorkflowRunChange accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowRunChange, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingRunStore do
    it "accepts every call Workspace::WorkflowRunStore accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowRunStore, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingWorkflowPrompt do
    it "accepts every call Workspace::WorkflowPrompt accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowPrompt, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingDispatch do
    it "accepts every call Workspace::WorkflowDispatch accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowDispatch, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingRunResources do
    it "accepts every call Workspace::RunResources accepts" do
      expect(FakeContract.problems(described_class, Workspace::RunResources, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingWorkflowPanes do
    it "accepts every call Workspace::WorkflowPanes accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowPanes, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe PersonAtTheRun do
    it "accepts every call Workspace::WorkflowEngine accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowEngine, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe FakeWorkflowPanes do
    it "accepts every call Workspace::WorkflowPanes accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowPanes, control: FakeWorkflowPanes::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingAttemptRecord do
    it "accepts every call Workspace::WorkflowAttemptRecord accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowAttemptRecord, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingLogTail do
    it "accepts every call Workspace::WorkflowLogTail accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowLogTail, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingProgress do
    it "accepts every call Workspace::WorkflowProgress accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowProgress, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingPaneReadiness do
    it "accepts every call Workspace::PaneDispatch accepts" do
      expect(FakeContract.problems(described_class, Workspace::PaneDispatch, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingReviewTally do
    it "accepts every call Workspace::WorkflowReviewTally accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowReviewTally, control: described_class::CONTROL_METHODS)).to be_empty
    end

    it "accepts every call Workspace::WorkflowEvaluation::NoReviewTally accepts, which it stands in for too" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowEvaluation::NoReviewTally, control: described_class::CONTROL_METHODS + %i[open_round ensure_round])).to be_empty
    end
  end

  describe RecordingReviewRevision do
    it "accepts every call Workspace::WorkflowReviewRevision accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowReviewRevision, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingReviewSummary do
    it "accepts every call Workspace::WorkflowReviewSummary accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowReviewSummary, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingRoundRerun do
    it "accepts every call Workspace::WorkflowRoundRerun accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowRoundRerun, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingChecker do
    it "accepts every call Workspace::WorkflowCheck accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowCheck, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingRequire do
    it "accepts every call Workspace::WorkflowRequire accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowRequire, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingGuard do
    it "accepts every call Workspace::WorkflowGuard accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowGuard, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingCommandsConfig do
    it "accepts every call Workspace::CommandsConfig accepts" do
      expect(FakeContract.problems(described_class, Workspace::CommandsConfig, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingInbox do
    it "accepts every call Workspace::InboxStore accepts" do
      expect(FakeContract.problems(described_class, Workspace::InboxStore, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingAskStore do
    it "accepts every call Workspace::AskStore accepts" do
      expect(FakeContract.problems(described_class, Workspace::AskStore, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingEvaluation do
    it "accepts every call Workspace::WorkflowEvaluation accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowEvaluation, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingGateNote do
    it "accepts every call Workspace::WorkflowGateNote accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowGateNote, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe FakeSentinelPoller do
    it "accepts every call Workspace::SentinelPoller accepts" do
      expect(FakeContract.problems(described_class, Workspace::SentinelPoller, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingRestartMonitor do
    it "accepts every call Workspace::SessionMonitor accepts" do
      expect(FakeContract.problems(described_class, Workspace::SessionMonitor, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingContextReader do
    it "accepts every call Workspace::ContextReader accepts" do
      expect(FakeContract.problems(described_class, Workspace::ContextReader, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingStartupLocks do
    it "accepts every call Workspace::NameMigration accepts" do
      expect(FakeContract.problems(described_class, Workspace::NameMigration, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingRestartRegistry do
    it "accepts every call Workspace::RestartRegistry accepts" do
      expect(FakeContract.problems(described_class, Workspace::RestartRegistry, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingRestartRunner do
    it "accepts every call Workspace::RestartRunner accepts" do
      expect(FakeContract.problems(described_class, Workspace::RestartRunner, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingPipelineConfig do
    it "accepts every call Workspace::PipelineConfig accepts" do
      expect(FakeContract.problems(described_class, Workspace::PipelineConfig, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingPipelineState do
    it "accepts every call Workspace::PipelineState accepts" do
      expect(FakeContract.problems(described_class, Workspace::PipelineState, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingCoordinatorClient do
    it "accepts every call Workspace::WorkCoordinatorClient accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkCoordinatorClient, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingSentinelPoller do
    it "accepts every call Workspace::SentinelPoller accepts" do
      expect(FakeContract.problems(described_class, Workspace::SentinelPoller, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingHookMonitor do
    it "accepts every call SessionMonitor accepts" do
      expect(FakeContract.problems(described_class, Workspace::SessionMonitor, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingHookLog do
    it "accepts every call HookEventLog accepts" do
      expect(FakeContract.problems(described_class, Workspace::HookEventLog, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingHandoffWatcher do
    it "accepts every call HandoffWatcher accepts" do
      expect(FakeContract.problems(described_class, Workspace::HandoffWatcher, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingNudger do
    it "accepts every call WorkflowNudger accepts" do
      expect(FakeContract.problems(described_class, Workspace::WorkflowNudger, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingOwnerReport do
    it "accepts every call SpineOwnerReport accepts" do
      expect(FakeContract.problems(described_class, Workspace::SpineOwnerReport, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingWorkQueueDesk do
    it "accepts every call WorkQueueDesk and WorkQueueProjectDesk accept" do
      expect(FakeContract.problems(described_class, Workspace::WorkQueueDesk, control: described_class::CONTROL_METHODS)).to be_empty
      expect(FakeContract.problems(described_class, Workspace::WorkQueueProjectDesk, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingHookDesk do
    it "accepts every call PromptQueueDesk and AgentRecoveryDesk accept" do
      expect(FakeContract.problems(described_class, Workspace::PromptQueueDesk, control: described_class::CONTROL_METHODS)).to be_empty
      expect(FakeContract.problems(described_class, Workspace::AgentRecoveryDesk, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingRouter do
    it "accepts every call AgentdRouter accepts" do
      expect(FakeContract.problems(described_class, Workspace::AgentdRouter, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end
  describe RecordingProcessTree do
    it "accepts every call ProcessTree accepts" do
      expect(FakeContract.problems(described_class, Workspace::ProcessTree, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingRecoveryStopper do
    it "accepts every call AgentStopper accepts" do
      expect(FakeContract.problems(described_class, Workspace::AgentStopper, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingRecoveryLedger do
    it "accepts every call SessionLedger accepts" do
      expect(FakeContract.problems(described_class, Workspace::SessionLedger, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingTurnTranscript do
    it "accepts every call TranscriptSummary accepts" do
      expect(FakeContract.problems(described_class, Workspace::TranscriptSummary, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingRecoveryMonitor do
    it "accepts every call SessionMonitor accepts" do
      expect(FakeContract.problems(described_class, Workspace::SessionMonitor, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingInputCheck do
    it "accepts every call PromptTyper accepts" do
      expect(FakeContract.problems(described_class, Workspace::PromptTyper, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingRecoveryStore do
    it "accepts every call AgentRecoveryStore accepts" do
      expect(FakeContract.problems(described_class, Workspace::AgentRecoveryStore, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingAgentFacts do
    it "accepts every call RecoveryFacts accepts" do
      expect(FakeContract.problems(described_class, Workspace::RecoveryFacts, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingConfirmerFacts do
    it "accepts every call RecoveryFacts accepts" do
      expect(FakeContract.problems(described_class, Workspace::RecoveryFacts, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingStopMarker do
    it "accepts every call RecoveryStopMarker accepts" do
      expect(FakeContract.problems(described_class, Workspace::RecoveryStopMarker, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingRecoveryEventLog do
    it "accepts every call EventLog accepts" do
      expect(FakeContract.problems(described_class, Workspace::EventLog, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingAttemptFacts do
    it "accepts every call RecoveryFacts accepts" do
      expect(FakeContract.problems(described_class, Workspace::RecoveryFacts, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingReadiness do
    it "accepts every call AgentReadiness accepts" do
      expect(FakeContract.problems(described_class, Workspace::AgentReadiness, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingAttemptTyper do
    it "accepts every call PromptTyper accepts" do
      expect(FakeContract.problems(described_class, Workspace::PromptTyper, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingRecoveryInbox do
    it "accepts every call InboxStore accepts" do
      expect(FakeContract.problems(described_class, Workspace::InboxStore, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingStepRunner do
    it "accepts every call RecoveryAttemptRunner accepts" do
      expect(FakeContract.problems(described_class, Workspace::RecoveryAttemptRunner, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingRecoveryOutcomes do
    it "accepts every call RecoveryOutcomes accepts" do
      expect(FakeContract.problems(described_class, Workspace::RecoveryOutcomes, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end

  describe RecordingOpeningFacts do
    it "accepts every call RecoveryFacts accepts" do
      expect(FakeContract.problems(described_class, Workspace::RecoveryFacts, control: described_class::CONTROL_METHODS)).to be_empty
    end
  end
  describe "the CLI launcher's fakes" do
    {
      RecordingLaunchCommand => Workspace::Commands::Launch,
      RecordingLaunchLibrary => Workspace::Library,
      RecordingStartComposer => Workspace::InstructionComposer,
      RecordingNameMigration => Workspace::NameMigration,
      RecordingLaunchSettings => Workspace::ProjectSettings
    }.each do |fake, real|
      it "holds #{fake} to every call #{real.name.delete_prefix("Workspace::")} accepts" do
        expect(FakeContract.problems(fake, real, control: fake::CONTROL_METHODS)).to be_empty
      end
    end
  end

  describe "the CLI workflow family's fakes" do
    {
      RecordingWorkflowProject => Workspace::WorkflowProject,
      RecordingStatusScope => Workspace::StatusScope,
      RecordingProjectDetector => Workspace::ProjectDetector
    }.each do |fake, real|
      it "holds #{fake} to every call #{real.name.delete_prefix("Workspace::")} accepts" do
        expect(FakeContract.problems(fake, real, control: fake::CONTROL_METHODS)).to be_empty
      end
    end
  end

  describe "the CLI's fake commands" do
    {
      CLITestHelpers::FakeAgentCommand => Workspace::Commands::Agent,
      CLITestHelpers::FakeAskCommand => Workspace::Commands::Ask,
      CLITestHelpers::FakeBindingCommand => Workspace::Commands::Binding,
      CLITestHelpers::FakeCapabilitiesCommand => Workspace::Commands::Capabilities,
      CLITestHelpers::FakeCaptureCommand => Workspace::Commands::Capture,
      CLITestHelpers::FakeClaudeCommand => Workspace::Commands::Claude,
      CLITestHelpers::FakeConfigCommand => Workspace::Commands::Config,
      CLITestHelpers::FakeDaemonCommand => Workspace::Commands::Daemon,
      CLITestHelpers::FakeDevCommand => Workspace::Commands::Dev,
      CLITestHelpers::FakeGoCommand => Workspace::Commands::Go,
      CLITestHelpers::FakeGroupsCommand => Workspace::Commands::Groups,
      CLITestHelpers::FakeInstructionsCommand => Workspace::Commands::Instructions,
      CLITestHelpers::FakeLibraryCommand => Workspace::Commands::Library,
      CLITestHelpers::FakeLockCommand => Workspace::Commands::Lock,
      CLITestHelpers::FakeParentCommand => Workspace::Commands::Parent,
      CLITestHelpers::FakeProjectActionsCommand => Workspace::Commands::ProjectActions,
      CLITestHelpers::FakeProjectsCommand => Workspace::Commands::Projects,
      CLITestHelpers::FakeRepairCommand => Workspace::Commands::Repair,
      CLITestHelpers::FakeReviewCommand => Workspace::Commands::Review,
      CLITestHelpers::FakeRunAndReportCommand => Workspace::Commands::RunAndReport,
      CLITestHelpers::FakeRunCommand => Workspace::Commands::Run,
      CLITestHelpers::FakeSnapshotCommand => Workspace::Commands::Snapshot,
      CLITestHelpers::FakeStatuslineCommand => Workspace::Commands::Statusline,
      CLITestHelpers::FakeUiCommand => Workspace::Commands::Ui,
      CLITestHelpers::FakeUpdatePaneCommand => Workspace::Commands::UpdatePaneCommand,
      CLITestHelpers::FakeWaitUntilContentCommand => Workspace::Commands::WaitUntilContent,
      CLITestHelpers::FakeWorkflowCommand => Workspace::Commands::Workflow,
      CLITestHelpers::FakeWorkflowStartCommand => Workspace::Commands::WorkflowStart
    }.each do |fake, real|
      it "holds #{fake.name.delete_prefix("CLITestHelpers::")} to every call #{real.name.delete_prefix("Workspace::")} accepts" do
        expect(FakeContract.problems(fake, real, control: fake::CONTROL_METHODS)).to be_empty
      end
    end

    it "gives the workflow fake list, install and uninstall by their own keywords" do
      keywords = ->(name) { CLITestHelpers::FakeWorkflowCommand.instance_method(name).parameters.map(&:last) }
      expect([keywords.call(:list), keywords.call(:install), keywords.call(:uninstall)])
        .to eq([%i[json table project], %i[source], %i[yes dry_run json]])
    end
  end
end
