require "erb"
require "json"
require "time"
require "timeout"

module Workspace
  # The `gh api` mechanics a fetcher of a GitHub-hosted source shares, whatever the source holds:
  # the injected runner with its time limit, the `/tree/` split resolution, the contents endpoint,
  # raw file reads, directory and whole-tree listings and the manifest shape. What a source's files
  # are, which of them to keep and where they go stay with the fetcher (`WorkflowSourceFetcher`,
  # `LibrarySourceFetcher`, `BundleFetcher`). Credentials stay with `gh`; none is read here.
  class GithubSourceClient
    # Seconds one `gh` call may take.
    DEFAULT_TIMEOUT = 30.0

    # The manifest's file name.
    MANIFEST = "manifest.json".freeze

    RAW_ACCEPT = "Accept: application/vnd.github.raw".freeze

    # The largest file the raw media type serves.
    RAW_MAX_BYTES = 100 * 1024 * 1024

    SHA_ACCEPT = "Accept: application/vnd.github.sha".freeze

    COMMIT_ID = /\A(\h{40}|\h{64})\z/

    # GitHub's answer when a ref names no branch, tag or commit.
    UNKNOWN_REF = /No commit found for (the ref|SHA:)/

    # Runs a command without a prompt, stopped when +timeout+ passes.
    #
    # @return [Array(String, String, Boolean)] stdout, stderr, success
    # @raise [Errno::ENOENT] if the command is not installed
    # @raise [Timeout::Error] if it ran past +timeout+
    def self.run(argv, chdir:, timeout:)
      TimedProcess.run(argv, chdir: chdir, timeout: timeout)
    end

    # @param kind [String] what the source holds, as its errors name it: `workflow` gives
    #   "workflow source" and the codes `workflow_source_failed` and `workflow_source_gh_missing`
    # @param runner [#call] `(argv, chdir:, timeout:)` returning `[stdout, stderr, success]`
    # @param timeout [Numeric] seconds one `gh` call may take
    # @param clock [#call] returns the time `installed_at` records
    def initialize(kind:, runner: self.class.method(:run), timeout: DEFAULT_TIMEOUT, clock: -> { Time.now })
      @kind = kind
      @runner = runner
      @timeout = timeout
      @clock = clock
    end

    # Tries each `[ref, path]` split of a `/tree/` URL in turn (shortest ref first) while GitHub
    # says the ref does not exist. For each split it first asks which commit the ref names (`HEAD`
    # for no ref), so every later read of the source is at that one commit. Git can't hold
    # both `a` and `a/b` as branches, or both as tags, so more than one split names a real ref only when a tag and
    # a branch overlap that way; the shortest wins. Any other failure stops at once.
    #
    # @param entry [String] the source entry, for errors
    # @param parsed [WorkflowSource::Parsed]
    # @yieldparam candidate [WorkflowSource::Parsed] +parsed+ with one split's ref and path, and its +commit+
    # @yieldreturn [Object] what the caller reads at that split (it raises a `*_source_failed` error
    #   when GitHub does not know the ref)
    # @return [Array(WorkflowSource::Parsed, Object)] the split that worked and the block's answer
    def resolve(entry, parsed)
      splits = parsed.splits || [[parsed.ref, parsed.path]]
      splits.each_with_index do |(ref, path), i|
        candidate = WorkflowSource::Parsed.new(**parsed.to_h.merge(ref: ref, path: path)).freeze
        begin
          candidate = WorkflowSource::Parsed.new(**candidate.to_h.merge(commit: commit_of(entry, candidate))).freeze
          return [candidate, yield(candidate)]
        rescue Workspace::Error => e
          raise unless i < splits.size - 1 && e.details.to_h["stderr"].to_s.match?(UNKNOWN_REF)
        end
      end
    end

    # @return [Array<Hash>] the items GitHub lists in the directory +path+ of +parsed+ (default: its own path)
    # @raise [Workspace::Error] `<kind>_source_failed` when it is not a directory or the reply is unreadable
    def directory(entry, parsed, path = parsed.path)
      doc = JSON.parse(gh(entry, ["gh", "api", endpoint(parsed, path)]))
      raise failed(entry, "#{path} is not a directory in #{parsed.owner}/#{parsed.repo}", nil) unless doc.is_a?(Array)

      doc
    rescue JSON::ParserError
      raise failed(entry, "gh returned an unreadable directory listing", nil)
    end

    # Lists everything below the directory of +parsed+ in one call, at its commit.
    #
    # @param parsed [WorkflowSource::Parsed] a split {#resolve} gave, with its +commit+
    # @return [Array<Hash>] GitHub's entries: `path` (relative to the directory), `mode` (`100755` is executable,
    #   `120000` a link), `type` (`blob`, `tree`, or `commit` for a submodule) and, for a blob, `size`
    # @raise [Workspace::Error] `<kind>_source_failed`, also when GitHub cut the listing short
    def tree(entry, parsed)
      object = ERB::Util.url_encode("#{parsed.commit}:#{parsed.path}")
      doc = JSON.parse(gh(entry, ["gh", "api", "repos/#{parsed.owner}/#{parsed.repo}/git/trees/#{object}?recursive=1"]))
      entries = doc["tree"] if doc.is_a?(Hash)
      raise failed(entry, "gh returned an unreadable file listing", nil) unless entries.is_a?(Array) && entries.all? { |each| each.is_a?(Hash) && each["path"].is_a?(String) }
      raise failed(entry, "#{parsed.path} holds too many files for GitHub to list in full", nil) unless doc["truncated"] == false

      entries
    rescue JSON::ParserError
      raise failed(entry, "gh returned an unreadable file listing", nil)
    end

    # @param path [String] a file's path inside the repository
    # @return [String] the file's bytes, unchanged, whatever its encoding says
    def raw(entry, parsed, path)
      gh(entry, ["gh", "api", "-H", RAW_ACCEPT, endpoint(parsed, path)])
    end

    # @return [Hash] `{source, ref, commit, files, installed_at}`; `ref` is as typed, `commit` is what was read
    def manifest(entry, parsed, files)
      {"source" => entry, "ref" => parsed.ref, "commit" => parsed.commit, "files" => files, "installed_at" => @clock.call.utc.iso8601}
    end

    # @return [Workspace::Error] `<kind>_source_failed`, with gh's +stderr+ in its details when given
    def failed(entry, message, stderr)
      details = {"source" => entry}
      details["stderr"] = stderr.to_s.scrub if stderr
      Workspace::Error.new("#{message} (#{@kind} source #{entry})", code: "#{@kind}_source_failed", details: details)
    end

    private

    def commit_of(entry, parsed)
      ref = ERB::Util.url_encode(parsed.ref || "HEAD")
      reply = gh(entry, ["gh", "api", "-H", SHA_ACCEPT, "repos/#{parsed.owner}/#{parsed.repo}/commits/#{ref}"]).strip
      raise failed(entry, "gh returned no commit id for #{parsed.ref || "HEAD"}", nil) unless reply.match?(COMMIT_ID)

      reply
    end

    def endpoint(parsed, path)
      segments = path.split("/").map { |s| ERB::Util.url_encode(s) }.join("/")
      url = "repos/#{parsed.owner}/#{parsed.repo}/contents/#{segments}"
      ref = parsed.commit || parsed.ref
      ref ? "#{url}?ref=#{ERB::Util.url_encode(ref)}" : url
    end

    def gh(entry, argv)
      stdout, stderr, success = @runner.call(argv, chdir: Dir.pwd, timeout: @timeout)
      raise failed(entry, "gh failed: #{stderr.to_s.scrub.strip}", stderr) unless success
      stdout
    rescue Errno::ENOENT
      raise missing_gh(entry)
    rescue Timeout::Error
      raise Workspace::Error.new("gh did not answer in time for #{@kind} source #{entry}.",
        code: "#{@kind}_source_failed", details: {"source" => entry, "timed_out" => true})
    end

    def missing_gh(entry)
      Workspace::Error.new("`gh` is not installed; install it with `brew install gh` to use #{@kind} source #{entry}.",
        code: "#{@kind}_source_gh_missing", details: {"source" => entry, "install" => "brew install gh"})
    end
  end
end
