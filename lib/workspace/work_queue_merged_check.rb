# frozen_string_literal: true

require "fileutils"

module Workspace
  # Says which commits are on a repository's default branch, for a queue item that needs a commit merged.
  #
  # It looks at what the checkout already has first. Only when a commit is not there yet and the repository has an
  # origin does it fetch, and then it looks again. A fetch happens at most once per {#interval} seconds for one stamp
  # file, since every member of a project runs the project's pass. Nothing here raises for a git, fetch or file
  # problem: the commits simply count as not merged and the problem is returned as text.
  class WorkQueueMergedCheck
    # What one check found.
    #
    # - `merged`: the given commits that are on the default branch
    # - `problem`: text when a fetch failed or could not be tried, else nil
    Result = Data.define(:merged, :problem)

    # Seconds between two fetches for one stamp file.
    INTERVAL = 30

    # What git says when origin no longer has the branch `origin/HEAD` names. Fetching everything would not help: the
    # checkout's own `origin/HEAD` goes on naming the old branch until a person sets it again.
    GONE_BRANCH = /couldn't find remote ref/i
    private_constant :GONE_BRANCH

    # @param git [Git] answers `commit_vs_base`, `remote_url` and `fetch`
    # @param clock [#call] gives the current Time
    # @param interval [Numeric] seconds between fetches for one stamp
    def initialize(git:, clock: -> { Time.now }, interval: INTERVAL)
      @git = git
      @clock = clock
      @interval = interval
    end

    # @param commits [Array<String>] full commit ids
    # @param path [String] a checkout of the repository
    # @param stamp [String] the file whose modification time says when the last fetch started; made when missing
    # @return [Result]
    def call(commits, path:, stamp:)
      commits = commits.compact.uniq
      return Result.new([], nil) if commits.empty?
      return Result.new([], "The checkout #{path} is not there.") unless File.directory?(path)

      merged, base = look(commits, path)
      missing = commits - merged
      return Result.new(merged, nil) if missing.empty?
      return Result.new(merged, nil) unless origin?(path)
      return Result.new(merged, nil) unless due?(stamp)

      problem = touch(stamp) || fetch(path, base)
      return Result.new(merged, problem) if problem

      merged, = look(commits, path)
      Result.new(merged, nil)
    end

    private

    def look(commits, path)
      base = nil
      merged = commits.select do |commit|
        answer = @git.commit_vs_base(path, commit)
        base ||= answer["base"]
        answer["merged"] == true
      rescue Workspace::Error, SystemCallError
        false
      end
      [merged, base]
    end

    def origin?(path)
      !@git.remote_url(path).nil?
    rescue Workspace::Error, SystemCallError
      false
    end

    # A stamp from the future (the clock was set back) counts as due, so fetches never stop for long.
    def due?(stamp)
      age = @clock.call - File.mtime(stamp)
      age.negative? || age >= @interval
    rescue SystemCallError
      true
    end

    def touch(stamp)
      FileUtils.mkdir_p(File.dirname(stamp))
      File.write(stamp, "")
      File.utime(@clock.call, @clock.call, stamp)
      nil
    rescue SystemCallError => e
      "Could not write the fetch stamp #{stamp}: #{e.message}"
    end

    # Fetches the default branch into its remote-tracking ref, or everything when its name is unknown.
    def fetch(path, base)
      name = base.delete_prefix("origin/") if base&.start_with?("origin/")
      refs = name ? ["+refs/heads/#{name}:refs/remotes/origin/#{name}"] : []
      fetched, detail = @git.fetch(path, *refs)
      return nil if fetched

      detail = detail.to_s.scrub
      hint = "; if origin's default branch was renamed, run git remote set-head origin --auto" if name && detail.match?(GONE_BRANCH)
      "Could not fetch from origin: #{detail.lines.first.to_s.strip}#{hint}"
    rescue Workspace::Error, SystemCallError => e
      "Could not fetch from origin: #{e.message}"
    end
  end
end
