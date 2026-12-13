# frozen_string_literal: true

require_relative '../errors'

module ProcessExecuter
  module Commands
    # Spawns a subprocess, waits until it completes, and returns the result
    #
    # Wraps `Process.spawn` to provide the core functionality for
    # {ProcessExecuter.spawn_with_timeout}.
    #
    # It accepts all [Process.spawn execution
    # options](https://docs.ruby-lang.org/en/3.4/Process.html#module-Process-label-Execution+Options)
    # plus the additional option `timeout_after`.
    #
    # @api private
    #
    class SpawnWithTimeout
      # Create a new SpawnWithTimeout instance
      #
      # @example
      #   options = ProcessExecuter::Options::SpawnWithTimeoutOptions.new(timeout_after: 5)
      #   result = ProcessExecuter::Commands::SpawnWithTimeout.new('echo hello', options).call
      #   result.success? # => true
      #   result.exitstatus # => 0
      #
      # @param command [Array<String>] The command to run in the subprocess
      # @param options [ProcessExecuter::Options::SpawnWithTimeoutOptions] The options to use when spawning the process
      #
      def initialize(command, options)
        @command = command
        @options = options
      end

      # Run a command and return the result
      #
      # When the caller is unwound once the subprocess is running and before
      # the wait for it has finished, {#kill_and_reap_abandoned_subprocess}
      # cleans up a subprocess this class isolated into its own process group.
      # The cleanup is in an `ensure`, not a `rescue`, because the caller can
      # be unwound by a `throw` as well as by an exception, and no `rescue`
      # sees a `throw`: `Timeout.timeout` with no exception class unwinds that
      # way on Ruby 3.1 and 3.2, and a signal handler can on any Ruby.
      #
      # One window is not closed: an unwind that lands after the wait has
      # reaped the subprocess and before that is recorded makes the cleanup
      # signal a pid that is no longer this subprocess's.
      #
      # @example
      #   options = ProcessExecuter::Options::SpawnWithTimeoutOptions.new(timeout_after: 5)
      #   result = ProcessExecuter::Commands::SpawnWithTimeout.new('echo hello', options).call
      #   result.success? # => true
      #   result.exitstatus # => 0
      #   result.timed_out? # => false
      #
      # @raise [ProcessExecuter::SpawnError] `Process.spawn` raised an error before the
      #   command was run
      #
      # @return [ProcessExecuter::Result] The result of the completed subprocess
      #
      def call
        @pid = nil
        @wait_finished = false
        spawn_and_handle_errors
        wait_for_process
      ensure
        kill_and_reap_abandoned_subprocess if pid && !@wait_finished
      end

      # The command to be run in the subprocess
      # @see Process.spawn
      # @example
      #   spawn.command #=> ['echo', 'hello']
      # @return [Array<String>]
      attr_reader :command

      # The options that were used to spawn the process
      # @example
      #   spawn.options #=> ProcessExecuter::Options::SpawnWithTimeoutOptions
      # @return [ProcessExecuter::Options::SpawnWithTimeoutOptions]
      attr_reader :options

      # The process ID of the spawned subprocess
      #
      # @example
      #   spawn.pid #=> 12345
      #
      # @return [Integer]
      #
      attr_reader :pid

      # The status returned by Process.wait2
      #
      # nil when the timeout was delivered after the wait had already reaped
      # the subprocess: the status was lost to the raise and {#timed_out?} is
      # true.
      #
      # @example
      #   spawn.status #=> #<Process::Status: pid 12345 exit 0>
      #
      # @return [Process::Status, nil]
      #
      attr_reader :status

      # Whether the process timed out
      #
      # @example
      #   spawn.timed_out? #=> true
      #
      # @return [Boolean]
      #
      attr_reader :timed_out

      alias timed_out? timed_out

      # The elapsed time in seconds that the command ran
      #
      # @example
      #   spawn.elapsed_time #=> 1.234
      #
      # @return [Numeric]
      #
      attr_reader :elapsed_time

      # The result of the completed subprocess
      #
      # @example
      #   spawn.result #=> ProcessExecuter::Result
      #
      # @return [ProcessExecuter::Result]
      #
      attr_reader :result

      private

      # The options to pass to Process.spawn
      #
      # Subclasses may override this method to combine internal redirections
      # with the user's options without modifying the options object the
      # caller gave.
      #
      # @return [Hash]
      #
      def spawn_options = options.spawn_options.merge(process_group_options)

      # The spawn options that were passed to Process.spawn
      #
      # Captured once by {#call} -- after any {#spawn_options} additions a
      # subclass contributed -- so the kill path inspects the options actually
      # used instead of recomputing the merge. nil until {#call} spawns the
      # subprocess; the kill path only runs after that.
      #
      # @return [Hash, nil]
      #
      attr_reader :effective_spawn_options

      # Spawn options that place the subprocess into its own process group
      #
      # When `timeout_after` is set to a value that can fire (`nil` and `0`
      # mean "no timeout"), the subprocess is made the leader of a new process
      # group so that a timeout can kill the whole group -- including
      # descendants that inherited the redirections -- instead of just the
      # direct child. Empty when no timeout can fire or when the caller gave a
      # `pgroup`/`new_pgroup` option themselves (their setting is honored).
      #
      # This method never reflects a subclass's {#spawn_options} override, so
      # {#isolated_in_new_process_group?} never counts an option a subclass
      # contributes as isolation by this class -- though such an option can
      # still make the subprocess a process group leader (see
      # {#process_group_leader?}) -- and a subclass that removes the option
      # added here prevents the isolation (and its cleanup) altogether.
      #
      # A new process group is a background group for any terminal the
      # subprocess inherits, so an interactive subprocess that reads the
      # terminal is stopped by `SIGTTIN` and then killed when the timeout
      # fires -- which is the bound `timeout_after` promises. A caller who
      # needs an interactive subprocess to stay in the foreground process
      # group can pass their own `pgroup` option.
      #
      # Deterministic: the result depends only on {#options} -- not mutated
      # during {#call} -- and the platform, so the kill path's
      # {#isolated_in_new_process_group?} re-read agrees with the value that
      # was merged into the spawn options.
      #
      # @return [Hash]
      #
      def process_group_options
        return {} unless options.timeout_after&.positive?
        return {} unless options.pgroup == :not_set && options.new_pgroup == :not_set

        windows? ? { new_pgroup: true } : { pgroup: true }
      end

      # Spawn the subprocess, sorting a spawn failure from a later interruption
      #
      # An error raised before the subprocess exists is a spawn failure and is
      # reported as a {ProcessExecuter::SpawnError}.
      #
      # An exception that arrives once {#pid} is set was not raised by the
      # spawn: the subprocess is running and another thread raised into this
      # one (`Thread#raise`, which `Timeout.timeout` also uses). It propagates
      # as it is, so the caller is never told that nothing ran when something
      # did, and {#call} treats it as an abandoned wait. {Run} makes this case
      # likely on Windows MRI, where it defers such exceptions for the length
      # of the spawn (see {StandardStreamGuard}).
      #
      # @return [void]
      #
      # @raise [ProcessExecuter::SpawnError] `Process.spawn` raised an error
      #   before the command was run
      #
      def spawn_and_handle_errors
        @effective_spawn_options = spawn_options
        spawn_subprocess
      rescue StandardError => e
        raise(pid ? e : ProcessExecuter::SpawnError.new("Failed to spawn process: #{e.message}"))
      end

      # Spawn the subprocess and record its pid
      #
      # The pid is recorded here, in the same step as the spawn, so that a
      # subclass that wraps this method in `Thread.handle_interrupt` has the
      # pid on record before a deferred exception is delivered. Subclasses may
      # override this method to wrap the spawn.
      #
      # @return [Integer] the pid of the subprocess
      #
      def spawn_subprocess
        check_chdir if windows_mri?
        @pid = Process.spawn(*command, **effective_spawn_options)
      end

      # Whether this is MRI on Windows
      #
      # @return [Boolean]
      #
      def windows_mri? = windows? && RUBY_ENGINE == 'ruby'

      # :nocov: runs only on Windows MRI

      # Raise the error Process.spawn would raise for a chdir: it can't enter
      #
      # A workaround for [Ruby Bug
      # #22540](https://bugs.ruby-lang.org/issues/22540). On Windows, MRI
      # applies env, umask, and redirections to this process before it changes
      # directory and doesn't undo them when the change fails, so a bad
      # directory must not reach `Process.spawn`.
      #
      # `File.directory?` answers for an ordinary directory with no side
      # effects. It can't be the whole check: it says no to paths `Process.spawn`
      # accepts (`...`, `//./NUL`), and the error class for a bad path can't be
      # worked out from file tests. So for a path it rejects, a block-form
      # `Dir.chdir` asks Windows the question `Process.spawn` would ask, which
      # changes the working directory for a moment, as every spawn with
      # `chdir:` does.
      #
      # What the check does not catch, each of which fails at `Process.spawn`
      # as it would without the check ({Run} then repairs stdout and stderr,
      # see {StandardStreamGuard}):
      #
      # * a directory the process can't enter, which passes `File.directory?`
      # * a directory removed between the check and the spawn
      # * any bad directory while another thread is inside a `Dir.chdir`
      #   block, because Ruby refuses the trial `Dir.chdir`
      #
      # A bad `chdir:` is reported ahead of a `TypeError` or `ArgumentError`
      # that `Process.spawn` would have raised first for another option.
      #
      # Remove this method when the gem's minimum supported Ruby is a release
      # line in which every patch version has the fix for Ruby Bug #22540.
      # Until then, once the fixed versions are known, gate the call on
      # `RUBY_VERSION`.
      #
      # @return [void]
      #
      # @raise [SystemCallError] the error `Process.spawn` would raise for the
      #   directory, with the path as its message
      #
      def check_chdir
        return unless effective_spawn_options.key?(:chdir)

        dir = effective_spawn_options[:chdir]
        return if File.directory?(dir)

        Dir.chdir(dir) { nil }
      rescue SystemCallError => e
        raise e.class, (dir.respond_to?(:to_path) ? dir.to_path : dir)
      rescue StandardError
        # Not a path, or another thread is inside a Dir.chdir block: let
        # Process.spawn report it
        nil
      end

      # :nocov:

      # Whether the current platform is Windows
      #
      # @return [Boolean]
      #
      def windows? = Gem.win_platform?

      # Wait for process to terminate
      #
      # If a `:timeout_after` is specified in options, terminate the process after the
      # specified number of seconds.
      #
      # @return [ProcessExecuter::Result] The result of the completed subprocess
      #
      def wait_for_process
        start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        @status, @timed_out = wait_for_process_raw
        @elapsed_time = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time
        @result = create_result
      end

      # Create a result object that includes the status, command, and other details
      #
      # @return [ProcessExecuter::Result] The result of the command
      #
      def create_result
        ProcessExecuter::Result.new(status, command:, options:, timed_out:, elapsed_time:)
      end

      # Wait for a process to terminate returning the status and timed out flag
      #
      # Records that the wait finished, which tells {#call} that there is no
      # abandoned subprocess to clean up. Anything else that ends the wait (an
      # `Interrupt` from Ctrl-C, or a `throw`, for example) leaves it unrecorded.
      #
      # @return [Array(Process::Status, Boolean), Array(nil, Boolean)] an array containing
      #   the process status (nil when the timeout raced the wait and the status was lost,
      #   see {#wait_with_timeout}) and a boolean indicating whether the process timed out
      def wait_for_process_raw
        wait_with_timeout.tap { @wait_finished = true }
      end

      # Whether the wait for the subprocess finished in the current {#call}
      #
      # False from the start of a call until the wait returns, and so false
      # when the caller is unwound before then.
      #
      # @return [Boolean]
      #
      def wait_finished? = @wait_finished

      # Wait for the process, killing it when `timeout_after` expires first
      #
      # The timeout can be delivered after the timed wait has already reaped
      # the subprocess but before it returns. In that race the subprocess's
      # status was lost to the raise, so the status is nil and the timed out
      # flag is still set.
      #
      # @return [Array(Process::Status, Boolean), Array(nil, Boolean)] an array containing
      #   the process status (nil when the timeout raced the wait and the status was lost)
      #   and a boolean indicating whether the process timed out
      def wait_with_timeout
        process_status = Timeout.timeout(options.timeout_after) { Process.wait2(pid).last }
        [process_status, false]
      rescue Timeout::Error
        kill_subprocess
        begin
          [Process.wait2(pid).last, true]
        rescue Errno::ECHILD
          # the interrupted wait already reaped the subprocess; its status was
          # lost to the raise
          [nil, true]
        end
      end

      # Kill and reap the subprocess when its wait was abandoned
      #
      # The wait is abandoned when the caller is unwound, by an exception or a
      # `throw`, once the subprocess is running and before its wait finished.
      #
      # Only applies to a subprocess this class isolated into its own process
      # group: such a subprocess no longer receives terminal-generated signals
      # (Ctrl-C sends `SIGINT` to the caller's foreground group, not to the
      # new group), so an exception or a `throw` that abandons the wait would
      # otherwise leave it and its descendants running unsupervised and unreaped. A
      # subprocess whose process group came from the caller's own options
      # keeps its pre-existing signal semantics and is left alone.
      #
      # Rescues `Exception` (not just `StandardError`) so that a second async
      # exception delivered during this best-effort cleanup cannot replace
      # whatever is already unwinding the caller.
      #
      # @return [void]
      #
      def kill_and_reap_abandoned_subprocess
        return unless isolated_in_new_process_group?

        kill_subprocess
        Process.wait2(pid)
      rescue Exception # rubocop:disable Lint/RescueException
        # the subprocess may already be dead and reaped; what is unwinding the
        # caller is what must continue
      end

      # Forcibly terminate the timed out subprocess and (if possible) its descendants
      #
      # When the subprocess was spawned as the leader of its own process
      # group, the whole group is killed so that descendants that would
      # otherwise survive the timeout (and keep any inherited redirection
      # file descriptors open) are terminated too, falling back to killing
      # the direct child if the group kill fails. A group signal reaches only
      # the processes still in that group: a descendant that started its own
      # session or joined another process group (a daemon, for example) is
      # not killed. Otherwise the subprocess is in a process group this
      # object did not create, so only the direct child is killed, matching
      # the pre-process-group behavior.
      #
      # Killing a process group is only possible on POSIX platforms. On
      # Windows, `Process.kill` cannot signal a process group (a negative pid
      # raises an error), so the group kill always falls back to the direct
      # child and descendants may survive the timeout; the bounded
      # {MonitoredPipe#close} keeps such descendants from blocking
      # {ProcessExecuter.run} indefinitely.
      #
      # A subprocess that already exited and was reaped before the signal is
      # sent (the timeout racing the wait) leaves nothing to kill; that is not
      # an error. In that same microsecond window the freed pid could in
      # principle be recycled to an unrelated process, a hazard inherent to
      # signaling by pid: Ruby exposes no race-free process handle (such as
      # Linux's pidfd) that would eliminate it, and reuse would require the OS
      # to cycle through its entire pid space within the window.
      #
      # @return [void]
      #
      def kill_subprocess
        return if process_group_leader? && kill_process_group

        Process.kill('KILL', pid)
      rescue Errno::ESRCH
        # the subprocess already exited and was reaped between the interrupted
        # wait and the kill; there is nothing left to kill
      end

      # Whether the spawn options made the subprocess a new process group leader
      #
      # True when the process group option -- added by {#process_group_options}
      # or given by the caller -- asks for a new process group with the
      # subprocess as its leader (`pgroup: true`, `pgroup: 0`, or
      # `new_pgroup: true`). False when there is no process group option or
      # when `pgroup` places the subprocess in an existing process group.
      #
      # @return [Boolean]
      #
      def process_group_leader?
        [true, 0].include?(effective_spawn_options[:pgroup]) || effective_spawn_options[:new_pgroup] == true
      end

      # Whether this class isolated the subprocess into its own process group
      #
      # True when {#process_group_options} -- the single source of truth for
      # the isolation decision -- added a process group option and the
      # subprocess actually became a new process group leader
      # ({#process_group_leader?} over the captured options). The leader
      # check matters only when a subclass's {#spawn_options} override
      # removed or overrode the added option: then no isolation happened and
      # the abandoned-wait cleanup must leave the subprocess alone. False
      # when the subprocess's process group (if any) came from a
      # `pgroup`/`new_pgroup` option the caller supplied.
      #
      # @return [Boolean]
      #
      def isolated_in_new_process_group?
        !process_group_options.empty? && process_group_leader?
      end

      # Send SIGKILL to the subprocess's process group
      #
      # @return [Boolean] true if the signal was sent, false if doing so raised an error
      #
      def kill_process_group
        Process.kill('KILL', -pid)
        true
      rescue StandardError
        false
      end
    end
  end
end
