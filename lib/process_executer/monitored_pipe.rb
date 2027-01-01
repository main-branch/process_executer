# frozen_string_literal: true

require 'stringio'
require 'io/wait'
require 'track_open_instances'

module ProcessExecuter
  # Acts as a pipe that writes the data written to it to one or more destinations
  #
  # {ProcessExecuter::MonitoredPipe} was created to expand the output redirection
  # options for
  # [Process.spawn](https://docs.ruby-lang.org/en/3.4/Process.html#method-c-spawn)
  # and methods derived from it within the `ProcessExecuter` module.
  #
  # This class's initializer accepts any redirection destination supported by
  # [Process.spawn](https://docs.ruby-lang.org/en/3.4/Process.html#method-c-spawn)
  # (this is the `value` part of the file redirection option described in [the File
  # Redirection section of
  # `Process.spawn`](https://docs.ruby-lang.org/en/3.4/Process.html#module-Process-label-File+Redirection+-28File+Descriptor-29).
  #
  # In addition to the standard redirection destinations, {ProcessExecuter::MonitoredPipe} also
  # supports these additional types of destinations:
  #
  # - **Arbitrary Writers**
  #
  #   You can redirect subprocess output to any Ruby object that implements the
  #   `#write` method. This is particularly useful for:
  #
  #     - capturing command output in in-memory buffers like `StringIO`
  #     - sending command output to custom logging objects that do not have a file
  #       descriptor
  #     - processing with a streaming parser to parse and process command output as
  #       the command is running
  #
  #   `#write` is called on a thread that MonitoredPipe owns, not on the thread
  #   that created the pipe or called `ProcessExecuter.run`.
  #
  # - **Multiple Destinations**
  #
  #   MonitoredPipe supports duplicating (or "teeing") output to multiple
  #   destinations simultaneously. This is achieved by providing a redirection
  #   destination in the form `[:tee, destination1, destination2, ...]`, where each
  #   `destination` can be any value that `MonitoredPipe` itself supports (including
  #   another tee or MonitoredPipe).
  #
  # When a new MonitoredPipe is created, a pipe is created (via IO.pipe) and
  # a thread is created to read data written to the pipe. As data is read from the pipe,
  # it is written to the destination provided in the MonitoredPipe initializer.
  #
  # If an exception (of any class, not just `StandardError`) is raised while
  # collecting output -- by the destination's `#write`, by the monitor loop,
  # or by pipe cleanup -- the monitoring thread exits, the pipe is closed, and
  # the exception is saved in {#exception}.
  #
  # > **⚠️ WARNING**
  # >
  # > `#close` must be called to ensure that (1) the pipe is closed, (2) all data is
  #   read from the pipe and written to the destination, and (3) the monitoring thread is
  #   killed.
  #
  # ## File descriptor usage
  #
  # Each MonitoredPipe holds four file descriptors: two for the data pipe the
  # subprocess writes to and two for an internal wake pipe that interrupts the
  # monitoring thread when the pipe is closed. All four are held concurrently
  # from construction until the pipe is closed, so a `ProcessExecuter.run` that
  # captures stdout and stderr holds 8 pipe file descriptors for the duration
  # of the subprocess.
  #
  # File descriptor limits are per-process. An application spawning many
  # commands concurrently can hit the soft `RLIMIT_NOFILE` limit -- macOS
  # defaults to 256 and Linux commonly to 1024. The workaround is to raise the
  # limit in the spawning process, for example with
  # `Process.setrlimit(:NOFILE, 10_240)` or `ulimit -n`.
  #
  # @example Collect pipe data into a StringIO object
  #   pipe_data = StringIO.new
  #   begin
  #     pipe = ProcessExecuter::MonitoredPipe.new(pipe_data)
  #     pipe.write("Hello World")
  #   ensure
  #     pipe.close
  #   end
  #   pipe_data.string #=> "Hello World"
  #
  # @example Collect pipe data into a string AND a file
  #   pipe_data_string = StringIO.new
  #   pipe_data_file = File.open("pipe_data.txt", "w")
  #   begin
  #     pipe = ProcessExecuter::MonitoredPipe.new([:tee, pipe_data_string, pipe_data_file])
  #     pipe.write("Hello World")
  #   ensure
  #     pipe.close
  #   end
  #   pipe_data_string.string #=> "Hello World"
  #   # It is your responsibility to close the file you opened
  #   pipe_data_file.close
  #   File.read("pipe_data.txt") #=> "Hello World"
  #
  # @example Using a MonitoredPipe with Process.spawn
  #   stdout_buffer = StringIO.new
  #   begin
  #     stdout_pipe = ProcessExecuter::MonitoredPipe.new(stdout_buffer)
  #     pid = Process.spawn('echo Hello World', out: stdout_pipe)
  #     _waited_pid, status = Process.wait2(pid)
  #   ensure
  #     stdout_pipe.close
  #   end
  #   stdout_buffer.string #=> "Hello World\n"
  #
  # @api public
  #
  class MonitoredPipe
    include TrackOpenInstances

    # The default number of seconds {#close} waits to drain remaining pipe data
    #
    # Draining normally finishes in well under a second: it only has to read
    # whatever is still buffered in the pipe once every copy of the pipe's
    # write fd is closed. The timeout exists so that a write fd inherited by a
    # process outside this object's control (such as an orphaned descendant of
    # a killed subprocess) cannot make {#close} block indefinitely.
    #
    # @return [Numeric]
    #
    DEFAULT_CLOSE_TIMEOUT = 10

    # The seconds {#close} waits between checks for a pending interrupt
    #
    # While {#close} waits for the drain it holds back any exception raised
    # into its caller and any `Thread#kill`, so it has to look for one itself.
    # The wait also ends at once when the monitoring thread finishes, so this
    # interval delays only the reaction to an interrupt, never a normal close.
    #
    # @return [Numeric]
    #
    INTERRUPT_POLL_INTERVAL = 0.01

    # The seconds {#close} waits for the monitoring thread once the drain is abandoned
    #
    # The drain is abandoned when the caller of {#close} is interrupted or
    # unwound. Only a destination `#write` or `#close` in progress keeps the
    # monitoring thread from finishing then, and {#close} gives up on one that
    # takes longer than this.
    #
    # @return [Numeric]
    #
    ABANDONED_DRAIN_GRACE = 1

    # The most times {#close} runs its steps again after they are unwound
    #
    # Without a limit, a step that fails the same way on every run would
    # recurse until the stack overflowed.
    #
    # @return [Integer]
    #
    MAX_CLOSE_RERUNS = 10

    # Create a new monitored pipe
    #
    # Creates an IO.pipe and starts a monitoring thread to read data written to the
    # pipe.
    #
    # The destination is built with interrupts let through, whatever mask the
    # caller set with `Thread.handle_interrupt`: an exception raised into the
    # caller from another thread, or a `Thread#kill`, that the caller deferred
    # is delivered there. Nothing of the pipe exists yet at that point.
    #
    # @example
    #   redirection_destination = StringIO.new
    #   pipe = ProcessExecuter::MonitoredPipe.new(redirection_destination)
    #
    # @param redirection_destination [Object] as data is read from the pipe,
    #   it is written to this destination
    #
    #   Accepts any redirection destination supported by
    #   [`Process.spawn`](https://docs.ruby-lang.org/en/3.4/Process.html#method-c-spawn).
    #   This is the `value` part of the file redirection option described in [the
    #   File Redirection section of
    #   `Process.spawn`](https://docs.ruby-lang.org/en/3.4/Process.html#module-Process-label-File+Redirection+-28File+Descriptor-29).
    #
    #   In addition to the standard redirection destinations, `MonitoredPipe` also
    #   accepts (1) another monitored pipe, (2) any object that implements a `#write` method and
    #   (3) an array in the form `[:tee, destination1, destination2, ...]` where each
    #   `destination` can be any value that `MonitoredPipe` itself supports (including
    #   another tee or MonitoredPipe).
    #
    # @param chunk_size [Integer] the size of the chunks to read from the pipe
    #
    def initialize(redirection_destination, chunk_size: 100_000)
      # Building a destination can open a file, and an open can block (a FIFO
      # with no reader). A caller that holds interrupts back, as Commands::Run
      # does, must still be able to be interrupted there.
      @destination = Thread.handle_interrupt(Object => :immediate) { Destinations.factory(redirection_destination) }
      complete_initialization(chunk_size)
    rescue Exception # rubocop:disable Lint/RescueException
      # The destination may hold resources (e.g. the File opened by
      # Destinations::FilePath), so a failure partway through construction must
      # close whatever was created so far -- the destination and, for each
      # IO.pipe that succeeded, both pipe IOs -- or they leak. A failed
      # initialize never returns a MonitoredPipe instance for the caller (or
      # #close) to clean up.
      [destination, pipe_reader, pipe_writer, wake_reader, wake_writer].each { |resource| resource&.close }
      raise
    end

    # Set the state to `:closing` and wait for the state to be set to `:closed`
    #
    # A byte written to the internal wake pipe interrupts the monitoring
    # thread's wait for pipe data; the thread then sees that the state has
    # changed and closes the pipe.
    #
    # Remaining pipe data is drained to the destination for at most `timeout`
    # seconds. The pipe only reaches EOF once every copy of its write fd is
    # closed -- including copies inherited by processes outside this object's
    # control -- so without a timeout this method could block indefinitely.
    # When the timeout expires before EOF, the pipe is closed anyway,
    # {#truncated?} returns `true`, and data still in the pipe is discarded.
    #
    # The timeout is one absolute deadline for the whole drain: time spent
    # writing to the destination counts against it too. Only the waits for
    # pipe data or EOF are cut short when the deadline passes, though -- a
    # destination `#write` already in progress is never interrupted, so a
    # destination that blocks can still delay this method past the timeout.
    #
    # An exception that escapes the monitoring thread's work is recorded in
    # {#exception} by the monitoring thread itself before it terminates, so the
    # `Thread#join` in this method never re-raises one.
    #
    # ## When the caller is interrupted
    #
    # An exception raised into the calling thread from another thread
    # (`Thread#raise`, which `Timeout.timeout` uses) and a `Thread#kill` are
    # held back for the length of this method, so the close is never left half
    # done. The wait for the drain is what gives way instead: as soon as one is
    # pending, the drain is abandoned as if the timeout had expired, the pipe
    # is closed, and the exception or the kill is delivered as this method
    # ends. When the drain stopped short of end-of-file, {#truncated?} returns
    # `true`.
    #
    # A destination `#write` or `#close` that is already in progress is not
    # interrupted. Once the drain is abandoned, this method waits up to
    # {ABANDONED_DRAIN_GRACE} seconds for that call to return. If the call
    # has not returned by then, this method gives up and the exception or the
    # kill is delivered: the state stays `:closing` and the pipe stays in
    # `MonitoredPipe.open_instances`. When the call was a `#write`, the
    # destination is not closed and {#truncated?} returns `true`.
    #
    # An interrupt that the caller deferred with its own
    # `Thread.handle_interrupt` ends the drain as well. This method cannot
    # tell whether its own hold or the caller's is keeping a pending interrupt
    # back (issue #258).
    #
    # The gap between the caller's own work and its call to this method is the
    # caller's to close. An interrupt that lands in an `ensure` before `close`
    # is called skips the call. To rule that out, hold interrupts for the whole
    # of the work and let them through only for the part that may be cut short:
    #
    #     Thread.handle_interrupt(Object => :never) do
    #       pipe = ProcessExecuter::MonitoredPipe.new(destination)
    #       begin
    #         Thread.handle_interrupt(Object => :immediate) { use(pipe) }
    #       ensure
    #         pipe.close
    #       end
    #     end
    #
    # `Object` and not `Exception`, so that a `Thread#kill` is held too.
    #
    # ## When a signal handler unwinds the caller
    #
    # A signal handler that raises or throws is not held back by any of the
    # above: it runs on the main thread whenever the signal arrives, and it can
    # unwind this method at any point. When it does, the close finishes itself
    # before the exception or the `throw` goes on to the caller: the drain is
    # abandoned as if the timeout had expired, and the steps that were left are
    # run. A handler that unwinds that too starts it again, up to
    # {MAX_CLOSE_RERUNS} times. So this method ends with the pipe closed,
    # unless a destination `#write` outlasts {ABANDONED_DRAIN_GRACE}, as
    # above, or the steps are unwound more than {MAX_CLOSE_RERUNS} times.
    #
    # This method cannot be called from a signal handler: taking its lock
    # raises `ThreadError` there.
    #
    # A handler cannot raise inside the destination's `#close`: the monitoring
    # thread calls it, and a signal handler runs on the main thread.
    #
    # ## Calling it again
    #
    # This method may be called any number of times, from any thread. A call on
    # a pipe that is already closed does nothing. The destination is closed
    # once, by the monitoring thread, and an error its `#close` raised is
    # raised by one call to this method only.
    #
    # A call on a pipe that an earlier call gave up on finishes the close when
    # the destination's `#write` or `#close` has returned, and returns at once
    # when it has not.
    #
    # @example
    #   data_collector = StringIO.new
    #   pipe = ProcessExecuter::MonitoredPipe.new(data_collector)
    #   pipe.state #=> :open
    #   pipe.write('Hello World')
    #   pipe.close
    #   pipe.state #=> :closed
    #   data_collector.string #=> "Hello World"
    #
    # @param timeout [Numeric, nil] the number of seconds to spend draining
    #   remaining pipe data to the destination before giving up, or `nil` to
    #   wait without a time limit. The deadline is absolute -- time in the
    #   destination's `#write` counts against it -- but a write in progress is
    #   never interrupted, so a blocking destination can overrun it.
    #
    # @return [void]
    #
    def close(timeout: DEFAULT_CLOSE_TIMEOUT)
      # Object, not Exception, so that Thread#kill is held back too
      Thread.handle_interrupt(Object => :never) { run_close_steps(timeout) }
    end

    # Close the pipe with the drain abandoned from the start
    #
    # Does what {#close} does once its caller has been interrupted. It is for
    # a caller that a signal handler is already unwinding, which is how
    # {Commands::Run} closes its pipes a second time.
    #
    # @return [void]
    # @api private
    def close_without_draining
      # Object, not Exception, so that Thread#kill is held back too
      Thread.handle_interrupt(Object => :never) { run_close_steps(0, abandon: true) }
    end

    # Return the write end of the pipe so that data can be written to it
    #
    # Data written to this end of the pipe will be read by the monitor thread and
    # written to the destination.
    #
    # This is so we can provide a MonitoredPipe to Process.spawn as a FD
    #
    # @example
    #   require 'stringio'
    #   data_collector = StringIO.new
    #   pipe = ProcessExecuter::MonitoredPipe.new(data_collector)
    #   pipe.to_io.write('Hello World')
    #   pipe.close
    #   data_collector.string #=> "Hello World"
    #
    # @return [IO] the write end of the pipe
    #
    def to_io
      pipe_writer
    end

    # @!attribute [r] fileno
    #
    # The file descriptor for the write end of the pipe
    #
    # @example
    #   require 'stringio'
    #   data_collector = StringIO.new
    #   pipe = ProcessExecuter::MonitoredPipe.new(data_collector)
    #   pipe.fileno == pipe.to_io.fileno #=> true
    #
    # @return [Integer] the file descriptor for the write end of the pipe
    #
    def fileno
      pipe_writer.fileno
    end

    # Writes data to the pipe so that it can be read by the monitor thread
    #
    # Primarily used for testing.
    #
    # @example
    #   require 'stringio'
    #   data_collector = StringIO.new
    #   pipe = ProcessExecuter::MonitoredPipe.new(data_collector)
    #   pipe.write('Hello World')
    #   pipe.close
    #   data_collector.string #=> "Hello World"
    #
    # @param data [String] the data to write to the pipe
    #
    # @return [Integer] the number of bytes written to the pipe
    #
    # @raise [IOError] if the pipe is not open
    #
    #   The pipe is only checked before the write begins. If the destination
    #   raises (or another thread calls {#close}) while a large write is still in
    #   progress, the monitoring thread closes the pipe and the in-progress write
    #   fails with an `IOError` too.
    #
    def write(data)
      # The mutex is released before writing to the pipe. `pipe_writer.write`
      # blocks once the OS pipe buffer is full, and it can only be unblocked by
      # the monitoring thread draining the pipe. Holding the mutex across the
      # write would stop the monitoring thread from taking the mutex in its own
      # error path, deadlocking both threads.
      mutex.synchronize { raise IOError, 'closed stream' unless state == :open }

      pipe_writer.write(data)
    rescue SystemCallError
      # Engines disagree about how a write that is already blocked reacts to the
      # monitoring thread closing the pipe. MRI and JRuby raise an IOError.
      # TruffleRuby lets the write continue and fail at the system call, and which
      # errno that is depends on the platform: EPIPE on macOS, EBADF on Linux.
      #
      # The monitoring thread is the only reader of this pipe, so any error from
      # the operating system means the same thing the IOError does: the pipe went
      # away mid-write. Report it as an IOError so #write has one documented
      # contract on every supported engine. The original error is still available
      # through Exception#cause.
      #
      # :nocov: only reached on engines that do not interrupt the blocked write
      raise IOError, 'closed stream'
      # :nocov:
    end

    # @!attribute [r]
    #
    # The size of the chunks to read from the pipe
    #
    # @example
    #   require 'stringio'
    #   data_collector = StringIO.new
    #   pipe = ProcessExecuter::MonitoredPipe.new(data_collector)
    #   pipe.chunk_size #=> 100_000
    #
    # @return [Integer] the size of the chunks to read from the pipe
    #
    attr_reader :chunk_size

    # @!attribute [r]
    #
    # The redirection destination to write data that is read from the pipe
    #
    # @example
    #   require 'stringio'
    #   data_collector = StringIO.new
    #   pipe = ProcessExecuter::MonitoredPipe.new(data_collector)
    #   pipe.destination #=> #<ProcessExecuter::Destinations::Writer>
    #
    # @return [ProcessExecuter::Destinations::DestinationBase]
    #
    attr_reader :destination

    # @!attribute [r]
    #
    # The state of the pipe
    #
    # Must be either `:open`, `:closing`, or `:closed`
    #
    # * `:open` - the pipe is open and data can be written to it
    # * `:closing` - the pipe is being closed and data can no longer be written to it
    # * `:closed` - the pipe is closed and data can no longer be written to it
    #
    # @example
    #   pipe = ProcessExecuter::MonitoredPipe.new($stdout)
    #   pipe.state #=> :open
    #   pipe.close
    #   pipe.state #=> :closed
    #
    # @return [Symbol] the state of the pipe
    #
    attr_reader :state

    # @!attribute [r]
    #
    # The first exception recorded while collecting output
    #
    # Any failure while collecting output is recorded here, not only a
    # destination error: the destination's `#write` raising, the monitor loop
    # raising, or pipe cleanup raising. `nil` if no exception was raised.
    #
    # When more than one exception is raised, the first one *recorded* wins
    # and the rest are discarded. Recording order has one corner: when the
    # monitor loop raises and pipe cleanup then also raises, the cleanup
    # error is the one recorded, because the monitor-loop exception is still
    # in flight while cleanup runs and reaches its recording site last.
    #
    # @example
    #   pipe.exception #=> nil
    #
    # @return [Exception, nil] the first recorded exception or `nil` if no exception was raised
    #
    attr_reader :exception

    # The error the destination's `#close` raised in the monitoring thread
    #
    # {#close} raises this error. {Commands::Run} compares the error a close
    # raised with this one, to tell it from an exception a signal handler
    # raised while the pipe was closing.
    #
    # @example
    #   pipe.close
    #   pipe.destination_close_error #=> nil
    #
    # @return [StandardError, nil] the error, or `nil` if none was raised
    #
    # @api private
    #
    attr_reader :destination_close_error

    # Whether {#close} gave up draining the pipe before reaching EOF
    #
    # `true` when the close timeout expired before the pipe reached EOF: some
    # copy of the pipe's write fd was still open (for instance, held by an
    # orphaned descendant of a killed subprocess) or unread data remained, and
    # what was left was discarded instead of being written to the destination.
    # An expired timeout on a pipe with nothing left to drain closes normally
    # and stays `false`.
    #
    # @example
    #   data_collector = StringIO.new
    #   pipe = ProcessExecuter::MonitoredPipe.new(data_collector)
    #   pipe.close
    #   pipe.truncated? #=> false
    #
    # @return [Boolean]
    #
    def truncated? = @truncated

    # Whether the destination's `#write` raised
    #
    # {#exception} can't answer this: it also holds errors from the monitor
    # loop and from pipe cleanup, and the loop records an `EOFError` of its
    # own when the pipe's write end is closed or reopened from outside, the
    # same class a destination may raise.
    #
    # @example
    #   data_collector = StringIO.new
    #   pipe = ProcessExecuter::MonitoredPipe.new(data_collector)
    #   pipe.close
    #   pipe.destination_failed? #=> false
    #
    # @return [Boolean]
    #
    # @api private
    #
    def destination_failed? = @destination_failed

    # @!attribute [r]
    #
    # The thread that monitors the pipe
    #
    # @example
    #   require 'stringio'
    #   data_collector = StringIO.new
    #   pipe = ProcessExecuter::MonitoredPipe.new(data_collector)
    #   pipe.thread #=> #<Thread:0x00007f8b1a0b0e00>
    #
    # @return [Thread]
    #
    # @api private
    #
    attr_reader :thread

    # @!attribute [r]
    #
    # The read end of the pipe
    #
    # @example
    #   pipe = ProcessExecuter::MonitoredPipe.new($stdout)
    #   pipe.pipe_reader #=> #<IO:fd 11>
    #
    # @return [IO]
    #
    # @api private
    #
    attr_reader :pipe_reader

    # @!attribute [r]
    #
    # The write end of the pipe
    #
    # @example
    #   pipe = ProcessExecuter::MonitoredPipe.new($stdout)
    #   pipe.pipe_writer #=> #<IO:fd 12>
    #
    # @return [IO] the write end of the pipe
    #
    # @api private
    #
    attr_reader :pipe_writer

    # @!attribute [r]
    #
    # The read end of the internal wake pipe
    #
    # The monitoring thread waits on this IO (along with {#pipe_reader}) so
    # that {#close} can interrupt its wait for pipe data.
    #
    # @return [IO]
    #
    # @api private
    #
    attr_reader :wake_reader

    # @!attribute [r]
    #
    # The write end of the internal wake pipe
    #
    # {#close} writes a single byte to this IO -- at most once in the pipe's
    # life -- to interrupt the monitoring thread's wait for pipe data.
    #
    # @return [IO]
    #
    # @api private
    #
    attr_reader :wake_writer

    private

    # @!attribute [r]
    #
    # The mutex used to synchronize access to the state variable
    #
    # @return [Mutex]
    #
    # @api private
    #
    attr_reader :mutex

    # @!attribute [r]
    #
    # The condition variable used to synchronize access to the state
    #
    # In particular, it is used while waiting for the state to change to :closed
    #
    # @return [ConditionVariable]
    #
    # @api private
    #
    attr_reader :condition_variable

    # Complete construction of the monitored pipe
    #
    # Performs every step of #initialize that can raise after the destination
    # has been created: the compatibility check, creating the data and wake
    # pipes, and starting the monitoring thread. #initialize cleans up the
    # destination and any pipe IOs that were created if any of these steps
    # fail.
    #
    # @param chunk_size [Integer] the size of the chunks to read from the pipe
    # @return [void]
    # @api private
    def complete_initialization(chunk_size)
      assert_destination_is_compatible_with_monitored_pipe

      @mutex = Mutex.new
      @condition_variable = ConditionVariable.new
      @chunk_size = chunk_size

      create_pipes

      @state = :open
      @truncated = @destination_failed = @destination_close_error_taken = @drain_abandoned = false
      @give_up_at = @destination_close_error = nil
      @thread = start_monitoring_thread

      self.class.add_open_instance(self)
    end

    # Create the data pipe and the internal wake pipe
    #
    # @return [void]
    # @api private
    def create_pipes
      @pipe_reader, @pipe_writer = IO.pipe

      # Set the encoding of the pipe reader to ASCII_8BIT. This is not strictly
      # necessary since read_nonblock always returns a String where encoding is
      # Encoding::ASCII_8BIT, but it is a good practice to explicitly set the
      # encoding.
      pipe_reader.set_encoding(Encoding::ASCII_8BIT)

      # The wake pipe lets #close interrupt the monitoring thread, which
      # otherwise blocks in IO.select waiting for pipe data (see #monitor_pipe)
      @wake_reader, @wake_writer = IO.pipe
      @woken = false
    end

    # Run every step of {#close}, and run them again if they are unwound
    #
    # The steps are: tell the monitoring thread to close the pipe and the
    # destination and wait until it has, join that thread, and take the pipe
    # off the list of open instances.
    #
    # {#close} holds back what other threads send, so only a signal handler
    # that raises or throws unwinds these steps. The steps are then run again
    # from the `ensure`, without draining, before the unwind goes on. Each
    # step does nothing when it is already done. A handler that unwinds the
    # second run starts a third, and so on for {MAX_CLOSE_RERUNS} runs. After
    # that the unwind goes on with the steps as they are.
    #
    # An error raised by the destination's `#close` is raised once every step
    # is done, so it does not start another run.
    #
    # The last two steps are skipped when the wait gave up on the monitoring
    # thread: that thread is still inside the destination's `#write` or
    # `#close`.
    #
    # @param timeout [Numeric, nil] seconds to spend draining remaining pipe
    #   data (see {#close}), or `nil` for no time limit
    # @param abandon [Boolean] true to abandon the drain whatever the timeout
    # @param reruns [Integer] the number of earlier runs that were unwound
    # @return [void]
    # @api private
    def run_close_steps(timeout, abandon: false, reruns: 0)
      initiate_close_and_wait_until_closed(timeout, abandon: abandon)
      if state == :closed
        thread.join
        destination_close_error = untrack_and_take_destination_close_error
      end
      finished = true
      raise destination_close_error if destination_close_error
    ensure
      run_close_steps(0, abandon: true, reruns: reruns + 1) unless finished || reruns >= MAX_CLOSE_RERUNS
    end

    # Transition the state from `:open` to `:closing` and wait for `:closed`
    #
    # Implements the state-changing half of {#close}: under the mutex, record
    # the close deadline, set the state to `:closing`, wake the monitoring
    # thread, and wait for it to signal that the state reached `:closed`. A
    # pipe that is already `:closed` is left alone.
    #
    # A pipe found `:closing` was left that way by a close that has not
    # finished: one still in progress on another thread, or one unwound by an
    # exception raised into its caller, as a signal handler that raises can
    # do. The second kind may have been unwound before it woke the monitoring
    # thread, which would then sleep until the pipe reached end-of-file. So
    # the wake is sent if it has not been, and this call waits as the first
    # one would have. The deadline the first close set still applies.
    #
    # @param timeout [Numeric, nil] seconds to spend draining remaining pipe
    #   data (see {#close}), or `nil` for no time limit
    # @param abandon [Boolean] true to abandon the drain whatever deadline is
    #   in force, as when an earlier run of the close steps was unwound
    # @return [void]
    # @api private
    def initiate_close_and_wait_until_closed(timeout, abandon: false)
      mutex.synchronize do
        if state == :open
          @close_deadline = timeout ? Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout : nil
          @state = :closing
        end
        wake_monitoring_thread if state == :closing
        abandon_drain if abandon
        wait_until_closed
      end
    end

    # Wait for the monitoring thread to close the pipe
    #
    # The drain is given up if the caller is interrupted.
    #
    # {#close} holds interrupts back, so an exception raised into the caller
    # or a `Thread#kill` does not end this wait by itself. Each time the wait
    # times out it asks whether one is pending, and when one is, it abandons
    # the drain. The monitoring thread then closes the pipe without waiting
    # for more output, and this wait ends.
    #
    # The wait has a timeout for a second reason: several threads may be in
    # {#close} at once, and one that misses the monitoring thread's signal
    # still sees the new state at its next check.
    #
    # Once the drain is abandoned, only a destination `#write` or `#close` in
    # progress keeps the monitoring thread from finishing. This wait gives up
    # {ABANDONED_DRAIN_GRACE} seconds after the drain was first abandoned, and
    # records the output as truncated unless the pipe was already drained.
    #
    # Call with the mutex held.
    #
    # @return [void]
    # @api private
    def wait_until_closed
      until @state == :closed
        abandon_drain if Thread.pending_interrupt?
        if abandoned_drain_grace_over?
          # A pipe that is already closed was drained: its destination's #close is what has not returned
          @truncated = true unless pipe_reader.closed?
          break
        end

        condition_variable.wait(mutex, INTERRUPT_POLL_INTERVAL)
      end
    end

    # Whether the grace that follows an abandoned drain has run out
    #
    # @return [Boolean]
    # @api private
    def abandoned_drain_grace_over?
      !@give_up_at.nil? && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= @give_up_at
    end

    # Make the close deadline now and tell the monitoring thread, once
    #
    # The monitoring thread may be anywhere in its drain, including asleep
    # until the old deadline, so a byte on the wake pipe ends its wait. It
    # then reads the new deadline and stops draining.
    #
    # Does nothing once the pipe is `:closed`: there is no drain to abandon,
    # and the wake fds may be closed. Before that they are open, for the
    # reason given in {#wake_monitoring_thread}.
    #
    # The flag is set after the write, so that a signal handler that unwinds
    # the write does not leave the monitoring thread asleep: the next call
    # writes again.
    #
    # Call with the mutex held.
    #
    # @return [void]
    # @api private
    def abandon_drain
      return if @drain_abandoned || @state == :closed

      @close_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      # Set once, so that a close that is unwound again and again still gives up on time
      @give_up_at ||= @close_deadline + ABANDONED_DRAIN_GRACE
      write_wake_byte
      @drain_abandoned = true
    end

    # Untrack this pipe and return the destination's close error, once
    #
    # The pipe comes off the list of open instances. The error is returned
    # to one call only, so that {#close} called again, or from a second
    # thread, does not raise it a second time.
    #
    # @return [StandardError, nil] the error the destination's `#close` raised
    # @api private
    def untrack_and_take_destination_close_error
      self.class.remove_open_instance(self)
      mutex.synchronize do
        next nil if @destination_close_error_taken

        @destination_close_error_taken = true
        @destination_close_error
      end
    end

    # Wake the monitoring thread from its wait for pipe data, once
    #
    # This byte ends the monitoring thread's wait for pipe data. Its loop
    # never continues past this wakeup, so it does not read the byte there;
    # the drain discards it the first time it waits on the wake pipe. The
    # flag is set after the write: a caller unwound between the two writes a
    # second byte the next time, which is discarded the same way.
    #
    # Call with the mutex held and the state `:closing`. The monitoring thread
    # closes the wake fds only after it publishes `@state = :closed` under the
    # same mutex, so they are still open.
    #
    # @return [void]
    # @api private
    def wake_monitoring_thread
      return if @woken

      write_wake_byte
      @woken = true
    end

    # Write a byte to the wake pipe, or on JRuby close its write end if that fails
    #
    # Either one ends the monitoring thread's wait: it reads the byte, or it
    # reads end-of-file, which {#discard_wake_bytes} takes as a close whose
    # drain is abandoned. So a write that fails on JRuby does not leave the
    # monitoring thread asleep, and is not an error for {#close} to raise or
    # to retry.
    #
    # The write fails on JRuby when the calling thread is killed during it:
    # JRuby fails the write with `Errno::EBADF` and closes the write end, even
    # though the thread is holding interrupts back.
    #
    # On any other engine the write cannot fail by itself, so an error here
    # was raised by a signal handler and goes on to the caller. On JRuby such
    # an error is taken for a failed write.
    #
    # @return [void]
    # @api private
    def write_wake_byte
      wake_writer.write('.')
    rescue IOError, SystemCallError
      raise unless jruby?

      close_wake_writer
    end

    # Whether the engine is JRuby
    #
    # @return [Boolean]
    # @api private
    def jruby? = RUBY_ENGINE == 'jruby'

    # Close the write end of the wake pipe, whatever state it is in
    #
    # @return [void]
    # @api private
    def close_wake_writer
      wake_writer.close unless wake_writer.closed?
    rescue IOError, SystemCallError
      nil
    end

    # Raise an error if the destination is not compatible with MonitoredPipe
    # @return [void]
    # @raise [ArgumentError] if the destination is not compatible with MonitoredPipe
    # @api private
    def assert_destination_is_compatible_with_monitored_pipe
      return if destination.compatible_with_monitored_pipe?

      raise ArgumentError, "Destination #{destination.destination} is not compatible with MonitoredPipe"
    end

    # Start the thread to monitor the pipe and write data to the destination
    #
    # An exception that escapes {#monitor} is recorded in {#exception} (unless
    # an exception is already recorded there) so that the thread never
    # terminates holding an unhandled exception.
    #
    # The exception is recorded here, in the monitoring thread itself, rather
    # than by rescuing around the `Thread#join` in {#close}, because a rescue
    # at the join cannot reliably tell the two kinds of exception apart: a
    # monitoring thread exception re-raised by `Thread#join` (which must be
    # recorded) is indistinguishable from an async exception delivered to the
    # calling thread at that same moment -- such as an `Interrupt` from Ctrl-C
    # -- which must propagate. Checking `thread.alive?` in that rescue is racy
    # since the thread can terminate between the exception being raised and
    # the check. Recording at the source removes the ambiguity: the join can
    # never re-raise a monitoring thread exception, so anything raised there
    # is directed at the caller and propagates, while callers like
    # `ProcessExecuter::Commands::Run` read {#exception} and report it as a
    # {ProcessExecuter::ProcessIOError} with the original exception as its
    # cause.
    #
    # @return [void]
    # @api private
    def start_monitoring_thread
      Thread.new do
        Thread.current.report_on_exception = false
        Thread.current.abort_on_exception = false
        # A thread starts with its creator's interrupt mask, and Commands::Run
        # creates its pipes with every interrupt held. A monitoring thread that
        # kept that mask could not be killed, and Ruby would wait for it for
        # ever at exit.
        Thread.handle_interrupt(Object => :immediate) do
          monitor
        rescue Exception => e # rubocop:disable Lint/RescueException
          mutex.synchronize { @exception ||= e }
        end
      end
    end

    # Read data from the pipe until `#state` is changed to `:closing`
    #
    # The state is changed to `:closing` by calling `#close` (or by
    # {#write_data} when the destination raises). The loop reads the state
    # under the mutex: the writers of `@state` hold the mutex, and on engines
    # with real parallelism (JRuby, TruffleRuby) an unsynchronized read has no
    # memory barrier and thus no guarantee of seeing the transition.
    #
    # Before this method returns, the destination is closed and state is set
    # to `:closed`. This transition must happen even if closing the pipe or
    # the destination raises, or a thread waiting in {#close} would block
    # forever, so an exception raised by either is recorded instead of
    # escaping the `ensure` block.
    #
    # The wake pipe is closed last, after `@state = :closed` is published
    # under the mutex. The loop can also end without ever observing :closing
    # (an exception raised by `#monitor_pipe` while the state is still :open),
    # and in that case a concurrently arriving {#close} may still write the
    # wake byte; this ordering guarantees the wake fds are open whenever
    # {#close} observes :open under the mutex.
    #
    # @return [void]
    # @api private
    def monitor
      monitor_pipe until mutex.synchronize { @state } == :closing
    ensure
      close_pipe_and_record_exception
      close_destination_and_record_error
      mutex.synchronize do
        @state = :closed
        condition_variable.broadcast
      end
      close_wake_pipe
    end

    # Call `#close_pipe`, saving any exception it raises to {#exception}
    #
    # Rescues `Exception` (not just `StandardError`) so that the `ensure` block
    # in {#monitor} always sets the state to `:closed` and signals the condition
    # variable. The exception is recorded under the same mutex that guards the
    # state transition, and an exception already recorded in {#exception} is not
    # overwritten. This does not interfere with `Thread#kill` or `Thread#exit`,
    # which terminate the thread through a mechanism that `rescue` cannot
    # intercept; only exceptions that would otherwise escape are recorded.
    #
    # @return [void]
    # @api private
    def close_pipe_and_record_exception
      close_pipe
    rescue Exception => e # rubocop:disable Lint/RescueException
      mutex.synchronize { @exception ||= e }
    end

    # Close the destination, recording what its `#close` raises
    #
    # Runs in the monitoring thread, so that the wait {#close} does for this
    # thread covers a destination `#close` that does not return, and so that
    # a signal handler, which runs on the main thread, cannot raise inside it.
    #
    # A StandardError goes to {#destination_close_error}, for {#close} to
    # raise. Any other exception goes to {#exception}, like one raised by
    # pipe cleanup.
    #
    # @return [void]
    # @api private
    def close_destination_and_record_error
      destination.close
    rescue StandardError => e
      @destination_close_error = e
    rescue Exception => e # rubocop:disable Lint/RescueException
      mutex.synchronize { @exception ||= e }
    end

    # Read a chunk of data from the pipe or block until there is one to read
    #
    # Data read from the pipe is written to the destination.
    #
    # When the pipe has no data, block in IO.select (with no timeout, so an
    # idle pipe costs no CPU) until either the pipe has data or {#close}
    # writes its wake byte to the wake pipe. Either way this method returns
    # and {#monitor} re-checks the state before calling it again, so the wake
    # byte is never read: once it is written the state is already :closing and
    # the loop exits.
    #
    # @return [void]
    # @api private
    def monitor_pipe
      # read_nonblock always returns a String where encoding is Encoding::ASCII_8BIT
      new_data = pipe_reader.read_nonblock(chunk_size)
      write_data(new_data)
    rescue IO::WaitReadable
      IO.select([pipe_reader, wake_reader])
    end

    # Write the data read from the pipe to the destination
    #
    # If an exception is raised by a writer, save it to {#exception} and set the
    # state to `:closing` so that the pipe can be closed.
    #
    # Rescues `Exception` (not just `StandardError`) so that a destination
    # raising, for instance, a `NoMemoryError` or a `SignalException` cannot
    # kill the monitoring thread and leave {#close} blocked forever.
    #
    # Unlike {#close}, this error path needs no wake byte: it runs on the
    # monitoring thread itself, and {#monitor}'s loop re-checks the state as
    # soon as this method returns.
    #
    # @param data [String] the data read from the pipe
    # @return [void]
    # @api private
    def write_data(data)
      destination.write(data)
    rescue Exception => e # rubocop:disable Lint/RescueException
      mutex.synchronize do
        @exception = e
        @destination_failed = true
        @state = :closing
      end
    end

    # Read any remaining data from the pipe and close it
    #
    # @return [void]
    # @api private
    def close_pipe
      # Close the write end of the pipe so no more data can be written to it
      pipe_writer.close

      # Read remaining data from pipe_reader (if any)
      # If an exception was already raised by the last call to #write, then don't try to read remaining data
      drain_pipe

      # Close the read end of the pipe
      pipe_reader.close
    end

    # Read remaining pipe data to the destination until EOF or the close deadline
    #
    # The pipe reaches EOF only once every copy of the write fd is closed,
    # including copies inherited by processes this object knows nothing about
    # (such as orphaned descendants of a killed subprocess). The deadline set
    # by {#close} bounds the wait on such an fd: when it passes before EOF,
    # draining stops and {#truncated?} becomes true. A `nil` deadline (a
    # `close(timeout: nil)`, or the monitoring thread closing the pipe on its
    # own after a destination exception) means no time limit.
    #
    # EOF is probed before the deadline is applied so that a pipe with nothing
    # left to drain closes normally -- not as truncated -- even when the
    # deadline has already passed (such as a `close(timeout: 0)`). Truncation
    # is recorded only when the expired deadline abandons unread data or a
    # still-open write fd.
    #
    # There is no need to poll: each wait sleeps until the pipe has data or
    # reaches EOF, bounded by the time remaining before the deadline. One
    # thing outside this loop can end a wait early: {#close} moving the
    # deadline to now because its caller was interrupted, which it announces
    # with a byte on the wake pipe. The deadline is read again on every pass.
    #
    # The deadline bounds only the waits for pipe data or EOF. A call to
    # {#write_data} runs the destination's `#write`, which is arbitrary user
    # code that cannot safely be interrupted, so a destination that blocks can
    # still hold this loop past the deadline; the deadline is applied again as
    # soon as the write returns.
    #
    # @return [void]
    # @api private
    def drain_pipe
      while exception.nil?
        remaining_time = time_remaining_until_close_deadline

        data = pipe_reader.read_nonblock(chunk_size, exception: false)

        break if data.nil? # EOF: every copy of the pipe's write fd is closed

        if remaining_time&.zero?
          @truncated = true
          break
        end

        data == :wait_readable ? wait_for_pipe_data_or_wake(remaining_time) : write_data(data)
      end
    end

    # Sleep until the pipe or the wake pipe is readable, or the time is up
    #
    # The pipe is readable when it has data and when it reaches EOF.
    #
    # A wake byte is discarded as soon as it has ended the wait, so that it
    # ends one wait and not every wait after it. The first wait of a drain
    # ends this way, on the byte {#close} woke the monitoring thread with.
    #
    # @param remaining_time [Numeric, nil] the seconds to wait at most, or
    #   `nil` to wait without a time limit
    # @return [void]
    # @api private
    def wait_for_pipe_data_or_wake(remaining_time)
      readable, = IO.select([pipe_reader, wake_reader], nil, nil, remaining_time)
      discard_wake_bytes if readable&.include?(wake_reader)
    end

    # Read and drop whatever is in the wake pipe, without waiting
    #
    # End-of-file, or an error, means the write end is gone: {#close} could
    # not write to it and closed it (see {#write_wake_byte}). No later wake
    # can arrive then, and the wake pipe would read as ready from now on, so
    # the close deadline is made now and the drain stops.
    #
    # @return [void]
    # @api private
    def discard_wake_bytes
      return unless wake_reader.read_nonblock(16, exception: false).nil?

      stop_draining_now
    rescue IOError, SystemCallError
      stop_draining_now
    end

    # Make the close deadline now
    #
    # @return [void]
    # @api private
    def stop_draining_now
      mutex.synchronize { @close_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    end

    # Close both ends of the internal wake pipe
    #
    # Called from {#monitor}'s `ensure` block after `@state = :closed` is
    # published, on every teardown path (a normal {#close}, a destination
    # error, or an exception that ends the monitor loop). The `closed?` guards
    # make it safe when a test helper has already closed the fds after killing
    # the monitoring thread.
    #
    # @return [void]
    # @api private
    def close_wake_pipe
      close_wake_writer
      wake_reader.close unless wake_reader.closed?
    end

    # The seconds left before the deadline set by {#close}
    #
    # @return [Numeric, nil] `nil` when no deadline is set (wait without a
    #   time limit), 0 when the deadline has passed
    # @api private
    def time_remaining_until_close_deadline
      # Under the mutex: #close may move the deadline from another thread
      close_deadline = mutex.synchronize { @close_deadline }
      return nil if close_deadline.nil?

      [close_deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max
    end
  end
end
