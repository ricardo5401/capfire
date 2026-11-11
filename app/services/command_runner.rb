# frozen_string_literal: true

require 'pty'
require 'open3'
require 'shellwords'

# Runs a deploy-style command inside an app's working directory and yields
# output line-by-line.
#
# Previously named `CapistranoRunner` and hardcoded to Capistrano argv. It is
# now a generic shell runner: the command to execute is resolved through
# `AppConfig` (which reads `capfire.yml`), falling back to the Capistrano
# defaults when no custom config is present. This unlocks non-Rails and
# non-Capistrano apps without any change to the runner itself.
#
# A PTY is preferred so tools like `cap` produce colored, unbuffered output
# identical to interactive usage. If PTY is unavailable (unlikely on Linux
# but possible in minimal containers without /dev/ptmx), we fall back to
# Open3 with line-buffered pipes.
#
# Every spawned command runs inside `Bundler.with_unbundled_env` because
# Capfire itself is a bundled Rails app: its process environment carries
# `BUNDLE_GEMFILE`, `RUBYOPT=-rbundler/setup`, `BUNDLE_PATH`, etc. pointing
# to Capfire's own bundle. Without the unbundled wrapper, `bundle install`
# and `bundle exec` in a child app's cockpit resolve to Capfire's Gemfile
# and install gems into Capfire's vendor/bundle — classic bundler leak.
class CommandRunner
  class Error < StandardError; end
  class AppNotFound < Error; end

  # Shell snippet that brings the working directory to the exact tip of
  # `origin/<branch>`. Idempotent: handles force-pushes, divergent branches
  # and dirty working dirs without surprises (unlike `git pull`).
  #
  # Exposed as a class method so other components (notably AppConfig#task_for
  # building the built-in `sync` task) can compose the same primitive without
  # reaching into runner internals.
  #
  # The trailing `cd .` makes RVM re-read `.ruby-version` after the reset,
  # so a commit that bumps Ruby deploys on the new Ruby on its first run.
  def self.git_sync_command(branch:)
    ref = branch.to_s.shellescape
    [
      'git fetch --prune origin',
      "git checkout #{ref}",
      "git reset --hard origin/#{ref}",
      'cd .'
    ].join(' && ')
  end

  # Ruby version-manager state inherited from Capfire's own Ruby (RVM,
  # rbenv, asdf). Bundler.with_unbundled_env leaves it in place, so without
  # scrubbing it every app runs on Capfire's Ruby and ignores its own
  # `.ruby-version` ("Your Ruby version is 3.3.13, but your Gemfile
  # specified 4.0.9"). The login shell below re-resolves it per app.
  RUBY_ENV_KEY = /\A(rvm_|GEM_)|\A(MY_RUBY_HOME|RUBY_VERSION|RBENV_VERSION|ASDF_RUBY_VERSION)\z/

  attr_reader :app, :env, :branch, :command, :work_dir, :pid

  # `command_string`: an already-resolved shell string. When present, it
  # short-circuits `build_full_command` — no AppConfig lookup, no git_sync,
  # no pre_deploy chaining. Used by `TaskService`, which resolves its own
  # string via `AppConfig#task_for` (with task-specific built-in semantics
  # like the reserved `sync`) and just needs the runner's PTY+bundler-clean
  # execution machinery.
  #
  # `on_spawn`: optional callable invoked with the OS PID immediately after
  # the child is spawned. The caller (DeployService / TaskService) uses
  # this to persist the PID so a sibling request (or the admin CLI) can
  # later abort the run via `POST /:id/abort`. Receiving the PID via
  # callback (instead of `runner.pid` polling) avoids a race where the
  # caller reads `pid` before spawn completes.
  def initialize(app:, env:, branch: 'main', command: 'deploy', app_config: nil,
                 command_string: nil, on_spawn: nil)
    @app = app
    @env = env
    @branch = branch
    @command = command
    @app_config = app_config || AppConfig.new(app: app)
    @work_dir = @app_config.work_dir
    @command_string = command_string
    @on_spawn = on_spawn
    @pid = nil
  end

  # Yields each raw line (without trailing newline) and returns the process exit code.
  def run(&block)
    ensure_work_dir!
    command_string = @command_string || build_full_command

    Rails.logger.info("[runner] cd #{work_dir} && #{command_string}")

    # Strip Capfire's bundler env before spawning so the child app resolves
    # its own Gemfile/bundle path. See class-level comment for context.
    Bundler.with_unbundled_env do
      run_with_pty(command_string, &block)
    end
  rescue PTY::ChildExited => e
    e.status.exitstatus || 1
  end

  private

  def ensure_work_dir!
    return if File.directory?(work_dir)

    raise AppNotFound, "working directory not found for app=#{app}: #{work_dir}"
  end

  # Builds the final shell command to run, prepending (for `deploy` only):
  #   1. Git sync: `fetch + checkout + reset --hard` against `origin/<branch>`.
  #      Opt out via `git_sync: false` in capfire.yml.
  #   2. Pre-deploy hooks: shell commands from `pre_deploy:` in capfire.yml,
  #      chained with `&&`. Typical uses: `bundle install`, `yarn install`.
  #
  # Restart/rollback/status skip both steps — they don't need fresh code or
  # refreshed dependencies.
  def build_full_command
    base = @app_config.command_for(command: command, env: env, branch: branch)
    return base unless command == 'deploy'

    steps = []
    steps << git_sync_command if @app_config.git_sync?
    steps.concat(@app_config.pre_deploy_commands)
    steps << base
    steps.join(' && ')
  end

  def git_sync_command
    self.class.git_sync_command(branch: branch)
  end

  # Runs through a login `bash` that `cd`s into the app: the login profile
  # loads RVM/rbenv/asdf and the `cd` lets them pick the app's
  # `.ruby-version`. The shell still lets custom `capfire.yml` commands use
  # pipes, env vars, chained commands, or arbitrary scripts.
  def shell_argv(command_string)
    [ 'bash', '-lc', "cd #{work_dir.shellescape} && #{command_string}" ]
  end

  def child_env
    ENV.keys.grep(RUBY_ENV_KEY).to_h { |key| [ key, nil ] }
  end

  #
  # PTY.spawn implicitly creates a new session/process group for the child,
  # so the spawned PID is also the pgid. AbortService relies on this: it
  # signals the negative PID (`Process.kill('-TERM', pid)`) to nuke the
  # whole tree (sh + cap + ssh + ruby) instead of orphaning subprocesses.
  def run_with_pty(command_string, &block)
    PTY.spawn(child_env.merge('TERM' => 'xterm-256color'), *shell_argv(command_string), chdir: work_dir) do |reader, _writer, pid|
      record_pid(pid)
      reader.each_line { |line| block&.call(line.chomp) }
    rescue Errno::EIO
      # Expected when the child closes the PTY — stop reading.
    ensure
      _, status = safe_wait(pid)
      # Returning from ensure is intentional here: PTY.spawn has no other way
      # to surface the final exit status back to the caller.
      return status ? (status.exitstatus || 1) : 1 # rubocop:disable Lint/EnsureReturn
    end
  rescue NotImplementedError, Errno::ENOENT
    run_with_open3(command_string, &block)
  end

  # Open3 fallback (rare — only when /dev/ptmx is unavailable). We pass
  # `pgroup: true` so the child becomes the leader of its own process
  # group, mirroring PTY's default and keeping AbortService's group-kill
  # logic uniform across both transports.
  def run_with_open3(command_string, &block)
    exit_code = 1
    Open3.popen2e(
      child_env, *shell_argv(command_string),
      chdir: work_dir, pgroup: true
    ) do |_stdin, stdout_err, wait_thr|
      record_pid(wait_thr.pid)
      stdout_err.each_line { |line| block&.call(line.chomp) }
      exit_code = wait_thr.value.exitstatus || 1
    end
    exit_code
  end

  # Stores the spawned PID on the instance and notifies the caller via the
  # on_spawn callback (when provided). Wrapped in a rescue because failing
  # to persist the PID must NEVER abort the actual run — losing abort
  # capability is strictly less bad than crashing a deploy mid-flight.
  def record_pid(pid)
    @pid = pid
    return unless @on_spawn

    @on_spawn.call(pid)
  rescue StandardError => e
    Rails.logger.warn("[runner] on_spawn callback failed: #{e.class}: #{e.message}")
  end

  def safe_wait(pid)
    Process.wait2(pid)
  rescue Errno::ECHILD
    [ nil, nil ]
  end
end
