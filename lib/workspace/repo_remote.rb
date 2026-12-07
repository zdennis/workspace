module Workspace
  # Reads the repository a git remote URL names: its owner and name, or the `host/owner/repo` id
  # that tells two remotes of one repository apart from another's.
  class RepoRemote
    # @param ssh_hosts [#hostname] names the real host behind an ssh remote's host alias
    def initialize(ssh_hosts:)
      @ssh_hosts = ssh_hosts
    end

    # @param url [String] a remote URL (https, ssh://, scp-like or ssh alias form, with or without `.git`)
    # @return [Array(String, String), nil] `[owner, repo]` lowercased; nil for a local path or anything
    #   that is not `owner/repo`. Never asks the host resolver.
    def owner_repo(url)
      parts = split(url)
      parts && parts[:path].split("/").map(&:downcase)
    end

    # `host/owner/repo`, lowercased, from a remote URL. The host of an ssh URL other than github.com is
    # what `ssh -G` reports for it (a `Host` alias in `~/.ssh/config`); when ssh can't say, the host
    # stays as written.
    #
    # @param url [String] a remote URL
    # @return [String, nil] nil for a local path or anything else
    def repository_id(url)
      parts = split(url)
      return nil unless parts

      host = parts[:host]
      scheme = parts[:scheme]
      host = @ssh_hosts.hostname(host) || host if (scheme.nil? || scheme.casecmp?("ssh")) && !host.casecmp?("github.com")
      "#{host}/#{parts[:path]}".downcase
    end

    private

    def split(url)
      text = url.to_s.strip
      match = text.match(%r{\A([a-z][a-z0-9+.-]*)://(?:[^@/]*@)?([^/:]+)(?::\d+)?/(.+)\z}i)
      scheme, host, path = match ? match.captures : [nil, *text.match(%r{\A(?:[^@/]+@)?([^/:]+):(?!/)(.+)\z})&.captures]
      return nil unless host

      path = path.sub(%r{/+\z}, "").sub(/\.git\z/, "")
      return nil unless path.match?(%r{\A[\w.-]+/[\w.-]+\z})

      {scheme: scheme, host: host, path: path}
    end
  end
end
