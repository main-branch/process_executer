# frozen_string_literal: true

require_relative '../errors'
require_relative 'spawn_with_timeout'
require_relative 'standard_stream_guard'

module ProcessExecuter
  module Commands
    # Run a command and return the {ProcessExecuter::Result}
    #
    # Extends {ProcessExecuter::Commands::SpawnWithTimeout} to provide the core functionality for
    # {ProcessExecuter.run}.
    #
    # It accepts all [Process.spawn execution
    # options](https://docs.ruby-lang.org/en/3.4/Process.html#module-Process-label-Execution+Options)
    # plus the additional options `timeout_after`, `raise_errors` and `logger`.
    #
    # This class wraps any stdout or stderr redirection destinations in a {MonitoredPipe}.
    # This allows any class that implements `#write` to be used as an output redirection
    # destination. This means that you can redirect to a StringIO which is not possible
    # with `Process.spawn`.
    #
    # The wrapper pipes are kept in internal per-call state that is combined
    # with the user's options only when `Process.spawn` is called. Subclasses
    # contribute additional redirections by overriding `#internal_redirections`.
    # The options object the caller gave is never modified, so it can be reused
    # for another run and `result.options` returns the destinations as the user
    # configured them.
    #
    # @api private
    #
    class Run < SpawnWithTimeout
      # Run a command and return the result
      #
      # Wrap the stdout and stderr redirection destinations in pipes and then execute
      # the command.
      #
      # The pipes are closed in an `ensure`, which has to tell three ways of
      # getting there apart. An exception is not the only way out early: a
      # `throw` and `Thread#kill` unwind the caller too, and neither is seen by
      # a `rescue` or sets `$!`. So the `ensure` goes by what this call got
      # done, not by what is unwinding it:
      #
      # 1. The body ran to its end. The pipes are drained until end-of-file or
      #    the close timeout, and a pipe error is raised.
      # 2. The wait for the subprocess finished and the body did not run to its
      #    end: one of the errors this method raises, for example. The pipes are
      #    drained as in 1, and no pipe error is raised.
      # 3. The wait for the subprocess did not finish. The pipes are closed
      #    without draining, and no pipe error is raised.
      #
      # In 3 the caller abandoned the command, and something may still hold the
      # pipes open: the subprocess, when it was not one this class kills, or a
      # descendant the kill did not reach. Draining would keep the caller in this
      # method for the whole close timeout. Output not yet forwarded to its
      # destination is discarded.
      #
      # A pipe error is raised only in 1 because anywhere else something is
      # already on its way to the caller, and an exception raised from an
      # `ensure` replaces it, a `throw` included.
      #
      # An exception raised into the caller from another thread (`Thread#raise`,
      # which `Timeout.timeout` uses) and a `Thread#kill` are held back while
      # the pipes are created and while they are closed, and let through only
      # for the spawn and the wait in between. {MonitoredPipe#initialize} also
      # lets them through while it builds a pipe's destination, which can open
      # a file and block there. One that arrives in the middle
      # of closing a pipe would otherwise leave that pipe and the ones after it
      # open. It is not lost: {MonitoredPipe#close} sees that one is pending
      # and stops draining, every pipe is closed, and the exception or the kill
      # is delivered as this method ends, in place of anything this method was
      # raising.
      #
      # The hold is lifted for the spawn and the wait whatever the caller asked
      # for. An interrupt that the caller deferred with its own
      # `Thread.handle_interrupt` is delivered there, because Ruby has no way
      # to restore the caller's mask. A caller that needs its mask kept can
      # make the call in a new thread and join that thread.
      #
      # One pipe can be left open: a pipe whose destination is in a `#write`
      # or a `#close` that does not return within
      # {MonitoredPipe::ABANDONED_DRAIN_GRACE} seconds of the interrupt. See
      # {MonitoredPipe#close}.
      #
      # A signal handler that raises or throws is not held back: it runs on the
      # main thread whenever the signal arrives. When it unwinds the close, the
      # pipe being closed finishes its own close and the pipes after it are
      # closed without draining, before the exception or the `throw` goes on to
      # the caller. That holds for a handler that raises a `StandardError` too.
      #
      # 2 includes an unwind that lands after the wait finished and before the
      # body ends. The subprocess has exited by then, so the drain is the one a
      # normal return has.
      #
      # @example
      #   options = ProcessExecuter::Options::RunOptions.new(raise_errors: true)
      #   result = ProcessExecuter::Commands::Run.new('echo hello', options).call
      #   result.success? # => true
      #   result.exitstatus # => 0
      #
      # @raise [ProcessExecuter::SpawnError] `Process.spawn` raised an error before the
      #   command was run
      #
      # @raise [ProcessExecuter::FailedError] If the command ran and failed
      #
      # @raise [ProcessExecuter::SignaledError] If the command ran and terminated due to
      #   an unhandled signal
      #
      # @raise [ProcessExecuter::TimeoutError] If the command timed out
      #
      # @raise [ProcessExecuter::ProcessIOError] If there was an exception while
      #   collecting subprocess output, or the output was truncated because it
      #   could not be fully collected before the close timeout
      #
      # @return [ProcessExecuter::Result] The result of the completed subprocess
      #
      def call
        # Object, not Exception, so that Thread#kill is held back too
        Thread.handle_interrupt(Object => :never) do
          prepare_call
          Thread.handle_interrupt(Object => :immediate) { super.tap { report_result } }
        ensure
          close_pipes_and_check_errors
        end
      end

      private

      # Log the result and raise the error it calls for
      #
      # Also records that the body of {#call} ran to its end.
      #
      # @return [void]
      #
      # @raise [ProcessExecuter::FailedError, ProcessExecuter::SignaledError, ProcessExecuter::TimeoutError]
      #   when the `raise_errors` option is set and the command failed
      #
      def report_result
        log_result
        raise_errors if options.raise_errors
        @call_finished = true
      end

      # Redirection options to apply on top of the user's options at spawn time
      #
      # Reset at the start of each {#call}: seeded with
      # {#internal_redirections} and then updated by {#wrap_stdout_stderr},
      # which replaces each eligible destination with its {MonitoredPipe}
      # wrapper. Keeping these here instead of writing them into {#options}
      # leaves the caller's options object unmodified.
      #
      # Unlike {#opened_pipes}, this hash may hold values that are not
      # {MonitoredPipe}s (for example, the `[:child, 1]` redirection a subclass
      # adds for merged output).
      #
      # @return [Hash<Object, Object>]
      #
      attr_reader :redirection_overrides

      # Redirections this class adds on top of the user's options
      #
      # Called once at the start of each {#call} to seed
      # {#redirection_overrides}, before {#wrap_stdout_stderr} runs. Returns an
      # empty hash; subclasses override this method to contribute their own
      # redirections (such as {RunWithCapture}'s capture redirections) instead
      # of mutating this object's state.
      #
      # @return [Hash<Object, Object>]
      #
      def internal_redirections = {}

      # The wrapper pipes created by {#wrap_stdout_stderr}
      #
      # Keyed by the redirection option key. Reset at the start of each {#call}. By construction this hash contains
      # exactly the pipes this object created during the current call -- never
      # a destination supplied by the caller -- so `#call`'s ensure block can
      # close everything in it without ever closing a caller-owned pipe (a
      # caller's own {MonitoredPipe} destination is wrapped like any other
      # destination, and only the wrapper is recorded here).
      #
      # @return [Hash<Object, ProcessExecuter::MonitoredPipe>]
      #
      attr_reader :opened_pipes

      # The options to pass to Process.spawn
      #
      # The user's spawn options with the redirection destinations replaced by
      # their internal {MonitoredPipe} wrappers.
      #
      # @return [Hash]
      #
      def spawn_options = super.merge(redirection_overrides)

      # Spawn the subprocess, undoing a stdout or stderr leak this class caused
      #
      # On Windows, MRI points this process's stdout and stderr at the
      # redirection targets before it spawns and doesn't point them back when
      # a later option fails, which is [Ruby Bug
      # #22540](https://bugs.ruby-lang.org/issues/22540). When the targets are
      # this class's pipes, the caller would be left writing into pipes nobody
      # reads, so the spawn runs inside a {StandardStreamGuard}. A call that
      # attached no pipe -- no `out:` or `err:`, or only `[:child, fd]` and
      # `:close` destinations -- spawns unguarded and fails as `Process.spawn`
      # fails.
      #
      # Remove this override with {StandardStreamGuard}; the condition is in
      # that class's comment.
      #
      # @return [Integer] the pid of the subprocess
      #
      def spawn_subprocess
        return super unless windows_mri? && !opened_pipes.empty?

        # :nocov: runs only on Windows MRI
        @standard_stream_guard = StandardStreamGuard.new(opened_pipes)
        @standard_stream_guard.call { super }
        # :nocov:
      end

      # Forget the previous call on this object and wrap the output destinations
      #
      # `@opened_pipes` is set first: `#call`'s ensure block reads it, and
      # wrapping the destinations can raise.
      #
      # @return [void]
      #
      def prepare_call
        @opened_pipes = {}
        @standard_stream_guard = nil
        @wait_finished = false
        @call_finished = false
        @redirection_overrides = internal_redirections
        wrap_stdout_stderr
      end

      # Wrap the stdout and stderr redirection options with a MonitoredPipe
      #
      # Each wrapper pipe is recorded in two collections with different roles:
      # {#opened_pipes}, the pipes this object owns and must close, and
      # {#redirection_overrides}, the destinations to hand `Process.spawn`.
      # Neither is written into {#options}, so the caller's options object is
      # not modified.
      #
      # Each pipe is recorded as soon as it is created so that, if creating a
      # later pipe raises, `#call`'s ensure block can close the pipes created
      # so far.
      #
      # @return [void]
      #
      def wrap_stdout_stderr
        effective_redirections.each do |key, value|
          next unless should_wrap?(key, value)

          wrapped_destination = ProcessExecuter::MonitoredPipe.new(value)
          opened_pipes[key] = wrapped_destination
          redirection_overrides[key] = wrapped_destination
        end
      end

      # The options as given by the user with {#redirection_overrides} applied
      #
      # @return [Hash<Object, Object>]
      #
      def effective_redirections = options.to_h.merge(redirection_overrides)

      # Close the opened pipes and raise any pipe error unless already unwinding
      #
      # A pipe error is raised only when the body of `#call` ran to its end.
      # Otherwise something else is on its way to the caller (an exception, a
      # `throw` or `Thread#kill`) and must be what the caller sees, so nothing
      # is raised here. See {#call}.
      #
      # Nothing is raised either when the standard stream guard closed the
      # pipes: the spawn did not return, and what the pipes hold is what the
      # guard's leak check left in them.
      #
      # @raise [ProcessExecuter::ProcessIOError] if a pipe recorded a destination
      #   exception or gave up draining before reaching EOF (truncated output)
      #
      # @raise [StandardError] the first error raised while closing the pipes
      #
      # @return [void]
      #
      def close_pipes_and_check_errors
        close_error = close_pipes
        return unless @call_finished

        opened_pipes.each do |option_key, pipe|
          raise_pipe_error(option_key, pipe)
          raise_truncation_error(option_key, pipe)
        end
        raise close_error if close_error
      end

      # Close the opened pipes, continuing if closing one of them raises
      #
      # Closing continues past a failure so that one pipe's error does not leak
      # the monitoring threads and file descriptors of the pipes after it.
      #
      # All pipes share a single close deadline so that this method -- called
      # from `#call`'s ensure block -- returns in bounded time even when a
      # process outside this object's control (such as an orphaned descendant
      # of a timed out command) still holds a pipe's write fd open. A pipe
      # whose drain is cut short by the deadline records it via
      # {MonitoredPipe#truncated?}.
      #
      # The deadline is {MonitoredPipe::DEFAULT_CLOSE_TIMEOUT} from now when the
      # wait for the subprocess finished. When it did not, the caller is being
      # unwound and the deadline is now: the pipes are closed without waiting
      # for output. See {#call}.
      #
      # {#call} holds back exceptions raised into the caller from other threads,
      # and `Thread#kill`, while this method runs, so the `rescue` here sees
      # only errors that closing a pipe raised. When one of those interrupts is
      # pending, each {MonitoredPipe#close} stops draining at once, so every
      # pipe is closed without waiting for output from then on.
      #
      # A signal handler that raises or throws is not held back. See
      # {#close_each_pipe} for what happens when one unwinds the closing.
      #
      # Does nothing when a {StandardStreamGuard} already closed every pipe
      # while checking a failed spawn for a leak.
      #
      # @return [StandardError, nil] the first error raised while closing, or nil if none was raised
      #
      def close_pipes
        return nil if @standard_stream_guard&.pipes_closed?

        close_each_pipe(close_timeout)
      end

      # Close each opened pipe, and close them again if the closing is unwound
      #
      # Only a signal handler that raises or throws something other than a
      # `StandardError` unwinds this method. It starts again from the `ensure`
      # then, with no time for draining, before the unwind goes on:
      # {MonitoredPipe#close} does nothing for a pipe that is already closed,
      # so the second pass closes the pipes the first did not reach. A pass
      # that is unwound starts another, up to
      # {MonitoredPipe::MAX_CLOSE_RERUNS} times.
      #
      # @param timeout [Numeric] the seconds all the pipes share for draining
      # @param reruns [Integer] the number of earlier passes that were unwound
      #
      # @return [StandardError, nil] the first error raised while closing, or nil if none was raised
      #
      def close_each_pipe(timeout, reruns: 0)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        first_close_error = close_pipes_by(deadline, abandon_drain: reruns.positive?)
        finished = true
        first_close_error
      ensure
        close_each_pipe(0, reruns: reruns + 1) unless finished || reruns >= MonitoredPipe::MAX_CLOSE_RERUNS
      end

      # Close each opened pipe, giving them all until the deadline to drain
      #
      # @param deadline [Float] a time on the monotonic clock
      # @param abandon_drain [Boolean] true after an unwind: each pipe is closed
      #   with {MonitoredPipe#close_without_draining}, which also limits the
      #   wait for a destination `#write` that does not return
      #
      # Only an error that a destination's `#close` raised is kept for later. A
      # StandardError of any other origin was raised by a signal handler while
      # the pipe was closing, and goes on to the caller as an Interrupt would.
      # A handler cannot raise inside a destination's `#close`, which runs in
      # the pipe's monitoring thread.
      #
      # @return [StandardError, nil] the first error a destination's `#close`
      #   raised, or nil if none raised
      #
      def close_pipes_by(deadline, abandon_drain:)
        first_close_error = nil
        opened_pipes.each_value do |pipe|
          remaining_time = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          abandon_drain ? pipe.close_without_draining : pipe.close(timeout: [remaining_time, 0].max)
        rescue StandardError => e
          raise unless e.equal?(pipe.destination_close_error)

          first_close_error ||= e
        end
        first_close_error
      end

      # The seconds to spend draining the pipes before closing them
      #
      # @return [Numeric]
      #
      def close_timeout = wait_finished? ? MonitoredPipe::DEFAULT_CLOSE_TIMEOUT : 0

      # Should the redirection option be wrapped by a MonitoredPipe
      # @param key [Object] The option key
      # @param value [Object] The option value
      # @return [Boolean] Whether the option should be wrapped
      def should_wrap?(key, value)
        (options.stdout_redirection?(key) || options.stderr_redirection?(key)) &&
          ProcessExecuter::Destinations.compatible_with_monitored_pipe?(value)
      end

      # Raise an error if the command failed
      # @return [void]
      # @raise [ProcessExecuter::FailedError] If the command ran and failed
      # @raise [ProcessExecuter::SignaledError] If the command ran and terminated due to an unhandled signal
      # @raise [ProcessExecuter::TimeoutError] If the command timed out
      def raise_errors
        raise TimeoutError, result if result.timed_out?
        raise SignaledError, result if result.signaled?
        raise FailedError, result unless result.success?
      end

      # Log the result of running the command
      # @return [void]
      def log_result
        options.logger.info { "PID #{pid}: #{command} exited with status #{result}" }
      end

      # Raises a ProcessIOError if the given pipe has a recorded exception
      #
      # @param option_key [Object] The redirection option key
      #
      #   For example, `:out`, or an Array like `[:out, :err]` for merged streams.
      #
      # @param pipe [ProcessExecuter::MonitoredPipe] The pipe that raised the exception
      #
      # @raise [ProcessExecuter::ProcessIOError] If there was an exception while collecting subprocess output
      #
      # @return [void]
      #
      def raise_pipe_error(option_key, pipe)
        return unless pipe.exception

        error = ProcessExecuter::ProcessIOError.new("Pipe Exception for #{command}: #{option_key.inspect}")
        raise(error, cause: pipe.exception)
      end

      # Raises a ProcessIOError if the given pipe's output was truncated
      #
      # Truncation means the pipe gave up draining before reaching EOF
      # ({MonitoredPipe#truncated?}): output the subprocess (or a descendant
      # holding the inherited write fd) produced was discarded instead of
      # being written to the destination. Raising makes that data loss loud
      # rather than letting the command appear to succeed with silently
      # incomplete output.
      #
      # @param option_key [Object] The redirection option key
      #
      # @param pipe [ProcessExecuter::MonitoredPipe] The pipe whose output was truncated
      #
      # @raise [ProcessExecuter::ProcessIOError] If the pipe's output was truncated
      #
      # @return [void]
      #
      def raise_truncation_error(option_key, pipe)
        return unless pipe.truncated?

        raise ProcessExecuter::ProcessIOError,
              "Output truncated for #{command}: #{option_key.inspect} " \
              'could not be fully collected before the close timeout'
      end
    end
  end
end
