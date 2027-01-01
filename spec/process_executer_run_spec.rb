# frozen_string_literal: true

require 'English'
require 'logger'
require 'tmpdir'

RSpec.describe ProcessExecuter do
  describe '.run' do
    context 'with command given as a single string' do
      it 'should run successfully and return the expected result' do
        command = windows? ? 'echo %VAR%' : 'echo $VAR'
        stdout_buffer = StringIO.new
        result = ProcessExecuter.run({ 'VAR' => 'test' }, command, out: stdout_buffer)
        expect(result).to(
          be_a(ProcessExecuter::Result).and(
            have_attributes(success?: true, exitstatus: 0, signaled?: false, timed_out?: false)
          )
        )
        expect(stdout_buffer.string.gsub("\r\n", "\n")).to eq("test\n")
      end
    end

    let(:result) { ProcessExecuter.run(*command, logger: logger, **options) }
    let(:logger) { Logger.new(nil) }

    # By default, capture stdout and stderr
    let(:options) { { out: stdout_buffer, err: stderr_buffer } }
    let(:stdout_buffer) { StringIO.new }
    let(:stderr_buffer) { StringIO.new }

    subject { result }

    # rubocop:disable Style/GlobalStdStream

    context 'with a command that does not redirect stdout' do
      let(:command) { ruby_command <<~COMMAND }
        STDOUT.puts 'stdout output'
        STDERR.puts 'stderr output'
      COMMAND

      it 'should pass stdout to the parent process' do
        # Create a pipe
        reader, writer = IO.pipe

        # Save original stdout IO object
        original_stdout = STDOUT.dup # This correctly duplicates the IO object

        # Redirect stdout at the file descriptor level
        STDOUT.reopen(writer)

        # Run the subject of the test
        ProcessExecuter.run(*ruby_command('STDOUT.puts "stdout output"'))

        # Close write end in parent so read doesn't hang
        writer.close

        # Restore original stdout
        STDOUT.reopen(original_stdout)
        original_stdout.close

        # Read the captured output
        output = reader.read
        reader.close

        expect(output).to eq("stdout output\n")
      end

      it 'should pass stderr to the parent process' do
        # Create a pipe
        reader, writer = IO.pipe

        # Save original stderr IO object
        original_stderr = STDERR.dup # This correctly duplicates the IO object
        # Redirect stderr at the file descriptor level
        STDERR.reopen(writer)

        # Run the subject of the test
        ProcessExecuter.run(*ruby_command('STDERR.puts "stderr output"'))

        # Close write end in parent so read doesn't hang
        writer.close

        # Restore original stderr
        STDERR.reopen(original_stderr)
        original_stderr.close

        # Read the captured output
        output = reader.read
        reader.close

        expect(output).to eq("stderr output\n")
      end
    end

    # rubocop:enable Style/GlobalStdStream

    context 'with a command that returns exitstatus 0' do
      let(:command) { ruby_command <<~COMMAND }
        STDOUT.puts 'stdout output'
        STDERR.puts 'stderr output'
      COMMAND

      it { is_expected.to be_a(ProcessExecuter::Result) }
      it { is_expected.to have_attributes(success?: true, exitstatus: 0, signaled?: false, timed_out?: false) }

      it 'is expected to capture the command output' do
        subject
        expect(stdout_buffer.string.gsub("\r\n", "\n")).to eq("stdout output\n")
        expect(stderr_buffer.string.gsub("\r\n", "\n")).to eq("stderr output\n")
      end
    end

    context 'with a command that returns exitstatus 1' do
      let(:command) { ruby_command <<~COMMAND }
        puts 'stdout output'
        STDERR.puts 'stderr output'
        exit 1
      COMMAND

      it 'is expected to raise an command error' do
        expect { subject }.to raise_error(ProcessExecuter::Error)
      end

      context 'the error raised' do
        subject { result rescue $ERROR_INFO } # rubocop:disable Style/RescueModifier

        it { is_expected.to be_a(ProcessExecuter::FailedError) }

        it 'is expected to have the expected error message' do
          pid = subject.result.pid
          # SimpleCov gives a false positive on the following line under JRuby
          expect(subject.message.gsub('\\r\\n', '\\n')).to eq(
            %(#{command.inspect}, status: pid #{pid} exit 1)
          )
        end

        context 'the result object contained in the error' do
          subject { result rescue $ERROR_INFO.result } # rubocop:disable Style/RescueModifier

          it { is_expected.to be_a(ProcessExecuter::Result) }
          it { is_expected.to have_attributes(success?: false, exitstatus: 1) }
        end
      end
    end

    context 'with a command that times out leaving a descendant holding stdout open', if: !windows? do
      # Reproduction for https://github.com/main-branch/process_executer/issues/164:
      # the descendant inherits the MonitoredPipe write fd, so before the fix
      # `run` blocked until the descendant exited (3 seconds here) even though
      # timeout_after was 0.2 seconds -- and the descendant was left running.
      it 'should return promptly after the timeout and kill the descendant' do
        stdout_buffer = StringIO.new

        start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        result = ProcessExecuter.run(
          'sh', '-c', 'sleep 3 & echo $!; exec sleep 60',
          out: stdout_buffer, timeout_after: 0.2, raise_errors: false
        )
        elapsed_time = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time

        expect(result.timed_out?).to eq(true)
        expect(elapsed_time).to(
          be < 1.5,
          "expected run to return promptly after the 0.2s timeout but it took #{elapsed_time.round(2)}s " \
          '(blocked until the descendant exited and released the pipe write fd)'
        )

        descendant_pid = stdout_buffer.string.to_i
        expect(descendant_pid).to be > 0
        failure_message = "expected the descendant process #{descendant_pid} to be killed " \
                          'when the command timed out, but it was still running'
        expect(process_dead?(descendant_pid, within: 2)).to eq(true), failure_message
      end
    end

    context 'with multiple wrapped pipes held open past the close deadline' do
      # Run#close_pipes must close all of its pipes under ONE shared deadline.
      # Duplicating each internal pipe's write fd as it is created keeps both
      # pipes from ever reaching EOF, so an implementation that gave each pipe
      # its own full timeout would take two deadlines instead of one.
      it 'should close all pipes within one shared deadline, not one deadline per pipe' do
        stub_const('ProcessExecuter::MonitoredPipe::DEFAULT_CLOSE_TIMEOUT', 1)

        created_pipes = []
        held_open_writers = []
        allow(ProcessExecuter::MonitoredPipe).to receive(:new).and_wrap_original do |original, *args|
          pipe = original.call(*args)
          created_pipes << pipe
          held_open_writers << pipe.to_io.dup
          pipe
        end

        start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        expect do
          ProcessExecuter.run('echo hello', out: StringIO.new, err: StringIO.new)
        end.to raise_error(ProcessExecuter::ProcessIOError, /truncated/)
        elapsed_time = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time

        expect(created_pipes.count).to eq(2)
        expect(created_pipes).to all(have_attributes(truncated?: true))
        expect(elapsed_time).to(
          be < 1.7,
          "expected run to close both pipes within one shared 1s deadline but it took #{elapsed_time.round(2)}s " \
          '(each pipe appears to have been given its own full deadline)'
        )
      ensure
        held_open_writers.each(&:close)
      end
    end

    context 'when a pipe cannot be fully drained before the close deadline' do
      it 'should raise a ProcessIOError reporting the truncated output' do
        stub_const('ProcessExecuter::MonitoredPipe::DEFAULT_CLOSE_TIMEOUT', 0.25)

        held_open_writers = []
        allow(ProcessExecuter::MonitoredPipe).to receive(:new).and_wrap_original do |original, *args|
          pipe = original.call(*args)
          held_open_writers << pipe.to_io.dup
          pipe
        end

        expect do
          ProcessExecuter.run('echo hello', out: StringIO.new)
        end.to raise_error(ProcessExecuter::ProcessIOError, /truncated/)
      ensure
        held_open_writers.each(&:close)
      end
    end

    # A signal handler is one of the two things that unwind a caller with a
    # throw (the other is Timeout.timeout with no exception class on Ruby 3.1
    # and 3.2), so these examples deliver a real signal. Not run on JRuby,
    # where a signal handler does not interrupt the wait for the subprocess.
    context "when the program's own signal handler throws or raises during the call, " \
            'while the command is still running', if: !windows? && !jruby? do
      let(:stdout_buffer) { StringIO.new }

      # Prints its pid and keeps the out: pipe open for 30 seconds
      let(:command_holding_the_pipe) { ['sh', '-c', 'echo $$; exec sleep 30'] }

      # Starts a descendant in a process group of its own, prints the
      # descendant's pid and waits. The descendant inherits the out: pipe, and
      # the kill of an abandoned subprocess's process group does not reach it.
      let(:command_with_escaped_descendant) do
        ruby_command('puts Process.spawn("sleep", "30", pgroup: true); $stdout.flush; sleep 30')
      end

      let(:throwing_handler) { -> { throw :unwound, :thrown } }
      let(:raising_handler) { -> { raise Interrupt } }

      # The pid the command printed: the process still holding the out: pipe
      let(:pipe_holder_pid) { Integer(stdout_buffer.string) }

      after do
        Process.kill('KILL', pipe_holder_pid)
        Process.wait(pipe_holder_pid)
      rescue Errno::ESRCH, Errno::ECHILD, ArgumentError
        # already gone, not a child of this process, or the command printed no pid
      end

      # Call the block and unwind it from a signal handler
      #
      # The signal is sent once the command has printed a pid, so the
      # subprocess is running and the caller is in the wait for it.
      #
      # A call that ends before the command has printed a pid (a failed spawn,
      # for example) is never signaled. The thread waiting to send the signal
      # is stopped either way, so such a call fails its example and does not
      # hang it.
      #
      # @param handler [Proc] what the signal handler does
      # @return [Array(Object, Float), Array(Object, nil)] what reached the
      #   caller (the thrown value, the exception raised, or the value returned)
      #   and the seconds from the signal until the call ended, or nil when the
      #   call ended without being signaled
      def unwind_from_signal_handler(handler, &)
        previous_handler = trap('USR1') { handler.call }
        signaler = signal_once_the_pid_is_printed
        outcome = outcome_of(&)
        ended_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        [outcome, seconds_since_signal(signaler, ended_at)]
      ensure
        signaler&.kill&.join
        trap('USR1', previous_handler)
      end

      # The seconds from the signal until the given time
      #
      # The signaling thread ends as soon as it has sent the signal, so one that
      # is still running a second after the call ended never sent it.
      #
      # @return [Float, nil] nil when the signal was not sent
      def seconds_since_signal(signaler, ended_at)
        signaled_at = signaler.join(1)&.value
        signaled_at && (ended_at - signaled_at)
      end

      # @return [Thread] a thread whose value is the time the signal was sent
      def signal_once_the_pid_is_printed
        Thread.new do
          sleep 0.01 until stdout_buffer.string.include?("\n")
          Process.clock_gettime(Process::CLOCK_MONOTONIC).tap { Process.kill('USR1', Process.pid) }
        end
      end

      def outcome_of(&)
        catch(:unwound, &)
      rescue Interrupt, ProcessExecuter::Error => e
        e
      end

      %i[run run_with_capture].each do |method_name|
        describe ".#{method_name}" do
          context 'when the handler throws and the command still holds the output pipe' do
            it 'should let the throw reach its catch without waiting for the pipe' do
              outcome, elapsed_time = unwind_from_signal_handler(throwing_handler) do
                ProcessExecuter.public_send(method_name, *command_holding_the_pipe, out: stdout_buffer)
              end

              expect(outcome).to eq(:thrown)
              expect(elapsed_time).to be < 2
            end
          end

          context 'when the handler throws and a descendant outside the process group holds the output pipe' do
            it 'should let the throw reach its catch without waiting for the pipe' do
              outcome, elapsed_time = unwind_from_signal_handler(throwing_handler) do
                ProcessExecuter.public_send(
                  method_name, *command_with_escaped_descendant, out: stdout_buffer, timeout_after: 20
                )
              end

              expect(outcome).to eq(:thrown)
              expect(elapsed_time).to be < 2
            end
          end
        end
      end

      context 'when the handler raises and the command still holds the output pipe' do
        it 'should raise the exception without waiting for the pipe' do
          outcome, elapsed_time = unwind_from_signal_handler(raising_handler) do
            ProcessExecuter.run(*command_holding_the_pipe, out: stdout_buffer)
          end

          expect(outcome).to be_an(Interrupt)
          expect(elapsed_time).to be < 2
        end
      end

      context 'when the handler raises and a descendant outside the process group holds the output pipe' do
        it 'should raise the exception without waiting for the pipe' do
          outcome, elapsed_time = unwind_from_signal_handler(raising_handler) do
            ProcessExecuter.run(*command_with_escaped_descendant, out: stdout_buffer, timeout_after: 20)
          end

          expect(outcome).to be_an(Interrupt)
          expect(elapsed_time).to be < 2
        end
      end
    end

    # Thread#raise (which Timeout.timeout uses) and Thread#kill unwind a caller
    # on every platform, so these examples run where the signal examples above
    # can't: on Windows and on JRuby.
    context 'when another thread raises into or kills the thread making the call, while the command is still running' do
      let(:stdout_buffer) { StringIO.new }

      # Prints its pid and keeps the out: pipe open for 30 seconds
      let(:command_holding_the_pipe) { ruby_command('puts Process.pid; $stdout.flush; sleep 30') }

      # The pid the command printed: the process still holding the out: pipe
      let(:pipe_holder_pid) { Integer(stdout_buffer.string) }

      let(:unwinding_error) { Class.new(StandardError) }

      after do
        Process.kill('KILL', pipe_holder_pid)
        Process.wait(pipe_holder_pid)
      rescue Errno::ESRCH, Errno::ECHILD, ArgumentError
        # already gone, not a child of this process, or the command printed no pid
      end

      # Make the call in a thread of its own and unwind that thread from this one
      #
      # The block is called with the calling thread once the command has printed
      # its pid, so the subprocess is running and the caller is in the wait for
      # it. A call that ends before then is not unwound and fails its example.
      #
      # @param method_name [Symbol] the ProcessExecuter method to call
      # @yieldparam caller_thread [Thread] the thread to unwind
      # @return [Array(Thread, Float), Array(Thread, nil)] the calling thread and
      #   the seconds from the unwind until it ended, or nil when it was not
      #   unwound or had not ended 15 seconds later
      def unwind_from_another_thread(method_name)
        caller_thread = call_in_a_thread(method_name)
        return [caller_thread, nil] unless pid_printed_while_running?(caller_thread)

        unwound_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        yield caller_thread
        ended = caller_thread.join(15)
        [caller_thread, ended && (Process.clock_gettime(Process::CLOCK_MONOTONIC) - unwound_at)]
      ensure
        caller_thread&.kill
      end

      # @return [Thread] a thread whose value is what the call returned, the
      #   error raised into it, or nil when the thread was killed
      def call_in_a_thread(method_name)
        Thread.new do
          ProcessExecuter.public_send(method_name, *command_holding_the_pipe, out: stdout_buffer)
        rescue unwinding_error => e
          e
        end
      end

      # @return [Boolean] false when the call ended, or 30 seconds passed,
      #   before the command printed its pid
      def pid_printed_while_running?(caller_thread)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30
        until stdout_buffer.string.include?("\n")
          return false if !caller_thread.alive? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

          sleep 0.01
        end
        true
      end

      %i[run run_with_capture].each do |method_name|
        describe ".#{method_name}" do
          context 'when the other thread raises and the command still holds the output pipe' do
            it 'should raise the exception without waiting for the pipe' do
              caller_thread, elapsed_time = unwind_from_another_thread(method_name) do |thread|
                thread.raise(unwinding_error)
              end

              expect(caller_thread.value).to be_an(unwinding_error)
              expect(elapsed_time).to be < 2
            end
          end

          context 'when the other thread kills that thread and the command still holds the output pipe' do
            it 'should end that thread without waiting for the pipe' do
              caller_thread, elapsed_time = unwind_from_another_thread(method_name, &:kill)

              expect(caller_thread.value).to be_nil
              expect(elapsed_time).to be < 2
            end
          end
        end
      end
    end

    # The command exits at once and leaves a descendant holding its output, so
    # the call is closing its pipes -- waiting for output that is still to come
    # -- when another thread interrupts it. Thread#raise is what Timeout.timeout
    # uses.
    context 'when another thread raises into or kills the thread making the call, while the call is closing its pipes',
            if: !windows? do
      # Exits with status 1, so the call is raising a FailedError as it closes its pipes
      let(:command_leaving_a_pipe_holder) { ['sh', '-c', 'sleep 5 & exit 1'] }

      let(:unwinding_error) { Class.new(StandardError) }
      let(:destination) { StringIO.new }

      after do
        # Finishes a close that was left half done, so that a failure here does
        # not leave an open pipe for the examples that follow
        ProcessExecuter::MonitoredPipe.open_instances.each_key(&:close)
      end

      # Make the call in a thread of its own and interrupt that thread from this one
      #
      # The block is called with the calling thread once one of the call's
      # pipes is closing.
      #
      # @param method_name [Symbol] the ProcessExecuter method to call
      # @yieldparam caller_thread [Thread] the thread to interrupt
      # @return [Array(Thread, Float), Array(Thread, nil)] the calling thread,
      #   whose value is the error the call raised, and the seconds from the
      #   interrupt until it ended, or nil when it was not interrupted or had
      #   not ended 5 seconds later
      def interrupt_during_the_pipe_close(method_name)
        caller_thread = call_in_a_thread(method_name)
        return [caller_thread, nil] unless a_pipe_is_closing?

        interrupted_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        yield caller_thread
        ended = caller_thread.join(5)
        [caller_thread, ended && (Process.clock_gettime(Process::CLOCK_MONOTONIC) - interrupted_at)]
      end

      # @return [Thread] a thread whose value is the error the call raised, or
      #   nil when the thread was killed
      def call_in_a_thread(method_name)
        # Read here, not in the thread: reading a memoized helper for the first
        # time takes a lock, and JRuby evaluates the rescue clause on a kill
        command = command_leaving_a_pipe_holder
        error_class = unwinding_error
        out = destination
        Thread.new do
          ProcessExecuter.public_send(method_name, *command, out: out)
        rescue error_class, ProcessExecuter::Error => e
          e
        end
      end

      # @return [Boolean] false when no pipe was closing 4 seconds from now
      def a_pipe_is_closing?
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 4
        until ProcessExecuter::MonitoredPipe.open_instances.each_key.any? { |pipe| pipe.state == :closing }
          return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

          sleep 0.01
        end
        true
      end

      %i[run run_with_capture].each do |method_name|
        describe ".#{method_name}" do
          context 'when the other thread raises' do
            it 'should close every pipe and raise that exception, not the FailedError' do
              caller_thread, elapsed_time = interrupt_during_the_pipe_close(method_name) do |thread|
                thread.raise(unwinding_error)
              end

              expect(elapsed_time).to be < 2
              expect(caller_thread.value).to be_an(unwinding_error)
              expect(ProcessExecuter::MonitoredPipe.open_instance_count).to eq(0)
            end
          end

          context 'when the other thread kills that thread' do
            it 'should close every pipe and end that thread' do
              caller_thread, elapsed_time = interrupt_during_the_pipe_close(method_name, &:kill)

              expect(elapsed_time).to be < 2
              expect(caller_thread.value).to be_nil
              expect(ProcessExecuter::MonitoredPipe.open_instance_count).to eq(0)
            end
          end
        end
      end

      # The monitoring thread can't close the pipe while the destination is
      # inside a #write, so the call gives up on that pipe after
      # MonitoredPipe::ABANDONED_DRAIN_GRACE seconds and leaves it open.
      context 'when the destination is in a #write that does not return' do
        let(:command_leaving_a_pipe_holder) { %w[echo output] }
        let(:destination) { BlockingDestination.new }

        after do
          destination.release
          # A #close called while a pipe is still closing would give up at once
          sleep 0.01 while ProcessExecuter::MonitoredPipe.open_instances.each_key.any? { |pipe| pipe.state == :closing }
        end

        it 'should raise that exception once the grace has passed and leave the pipe open' do
          caller_thread, elapsed_time = interrupt_during_the_pipe_close(:run) do |thread|
            thread.raise(unwinding_error)
          end

          expect(elapsed_time).to be < ProcessExecuter::MonitoredPipe::ABANDONED_DRAIN_GRACE + 2
          expect(caller_thread.value).to be_an(unwinding_error)
          expect(ProcessExecuter::MonitoredPipe.open_instance_count).to eq(1)
        end
      end

      # The monitoring thread closes the destination, so the call gives up on
      # a #close that does not return as it does on a #write.
      context "when a destination's #close does not return" do
        let(:command_leaving_a_pipe_holder) { %w[echo output] }
        let(:blocked_close) { Queue.new }
        let(:close_started) { [] }
        let(:caller_thread) { call_in_a_thread(:run) }

        before do
          queue = blocked_close
          started = close_started
          allow(ProcessExecuter::MonitoredPipe).to receive(:new).and_wrap_original do |original, *args, **kwargs|
            original.call(*args, **kwargs).tap do |pipe|
              allow(pipe.destination).to receive(:close) do
                started << true
                queue.pop
              end
            end
          end
        end

        after do
          blocked_close.close
          caller_thread.join(5)
          # A #close called while a pipe is still closing would give up at once
          sleep 0.01 while ProcessExecuter::MonitoredPipe.open_instances.each_key.any? { |pipe| pipe.state == :closing }
        end

        it 'should raise that exception once the grace has passed and leave the pipe open' do
          caller_thread
          sleep 0.01 while close_started.empty?
          caller_thread.raise(unwinding_error)

          expect(caller_thread.join(ProcessExecuter::MonitoredPipe::ABANDONED_DRAIN_GRACE + 2)&.value)
            .to be_an(unwinding_error)
          expect(ProcessExecuter::MonitoredPipe.open_instance_count).to eq(1)
        end
      end
    end

    context "when the program's own signal handler throws or raises during the call, " \
            'while the call is closing its pipes', if: !windows? && !jruby? do
      # Exits with status 1, so the call is raising a FailedError as it closes
      # its pipes, and leaves a descendant holding the output pipe open, so the
      # close is waiting for the drain when the signal arrives
      let(:command_leaving_a_pipe_holder) { ['sh', '-c', 'sleep 5 & exit 1'] }

      let(:throwing_handler) { -> { throw :unwound, :thrown } }
      let(:raising_handler) { -> { raise Interrupt } }
      let(:handler_error) { Class.new(StandardError) }
      # The class is read here, not in the handler: reading a memoized helper
      # for the first time takes a lock, which a signal handler can't do
      let(:standard_error_handler) { handler_error.then { |error_class| -> { raise error_class } } }
      let(:destination) { StringIO.new }

      after do
        # Finishes a close that was left half done, so that a failure here does
        # not leave an open pipe for the examples that follow
        ProcessExecuter::MonitoredPipe.open_instances.each_key(&:close)
      end

      # Make the call and unwind it from a signal handler during the pipe close
      #
      # The signal is sent once one of the call's pipes is closing. A call that
      # ends before then is never signaled. The thread waiting to send the
      # signal is stopped either way.
      #
      # @param handler [Proc] what the signal handler does
      # @param method_name [Symbol] the ProcessExecuter method to call
      # @return [Array(Object, Float), Array(Object, nil)] what reached the
      #   caller (the thrown value or the exception raised) and the seconds
      #   from the signal until the call ended, or nil when the call ended
      #   without being signaled
      def unwind_the_pipe_close_from_a_signal_handler(handler, method_name)
        previous_handler = trap('USR1') { handler.call }
        signaler = signal_once_a_pipe_is_closing
        outcome = outcome_of_calling(method_name)
        ended_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        signaled_at = signaler.join(1)&.value
        [outcome, signaled_at && (ended_at - signaled_at)]
      ensure
        signaler&.kill&.join
        trap('USR1', previous_handler)
      end

      # @return [Thread] a thread whose value is the time the signal was sent
      def signal_once_a_pipe_is_closing
        Thread.new do
          sleep 0.01 until ProcessExecuter::MonitoredPipe.open_instances.each_key.any? { |pipe| pipe.state == :closing }
          Process.clock_gettime(Process::CLOCK_MONOTONIC).tap { Process.kill('USR1', Process.pid) }
        end
      end

      def outcome_of_calling(method_name)
        catch(:unwound) do
          ProcessExecuter.public_send(method_name, *command_leaving_a_pipe_holder, out: destination)
        end
      rescue Interrupt, handler_error, ProcessExecuter::Error => e
        e
      end

      %i[run run_with_capture].each do |method_name|
        describe ".#{method_name}" do
          context 'when the handler throws' do
            it 'should close every pipe and let the throw reach its catch' do
              outcome, elapsed_time = unwind_the_pipe_close_from_a_signal_handler(throwing_handler, method_name)

              expect(elapsed_time).to be < 2
              expect(outcome).to eq(:thrown)
              expect(ProcessExecuter::MonitoredPipe.open_instance_count).to eq(0)
            end
          end

          context 'when the handler raises' do
            it 'should close every pipe and raise that exception, not the FailedError' do
              outcome, elapsed_time = unwind_the_pipe_close_from_a_signal_handler(raising_handler, method_name)

              expect(elapsed_time).to be < 2
              expect(outcome).to be_an(Interrupt)
              expect(ProcessExecuter::MonitoredPipe.open_instance_count).to eq(0)
            end
          end

          context 'when the handler raises a StandardError' do
            it 'should close every pipe and raise that exception, not the FailedError' do
              outcome, elapsed_time = unwind_the_pipe_close_from_a_signal_handler(standard_error_handler, method_name)

              expect(elapsed_time).to be < 2
              expect(outcome).to be_a(handler_error)
              expect(ProcessExecuter::MonitoredPipe.open_instance_count).to eq(0)
            end
          end
        end
      end

      context 'when the handler raises a StandardError and the command succeeded' do
        let(:command_leaving_a_pipe_holder) { ['sh', '-c', 'sleep 5 & exit 0'] }

        it 'should raise that exception, not a ProcessIOError for truncated output' do
          outcome, elapsed_time = unwind_the_pipe_close_from_a_signal_handler(standard_error_handler, :run)

          expect(elapsed_time).to be < 2
          expect(outcome).to be_a(handler_error)
          expect(ProcessExecuter::MonitoredPipe.open_instance_count).to eq(0)
        end
      end

      # The monitoring thread can't close the pipe while the destination is
      # inside a #write, so the call gives up on that pipe after
      # MonitoredPipe::ABANDONED_DRAIN_GRACE seconds and leaves it open.
      context 'when the destination is in a #write that does not return' do
        let(:command_leaving_a_pipe_holder) { %w[echo output] }
        let(:destination) { BlockingDestination.new }

        after do
          destination.release
          # A #close called while a pipe is still closing would give up at once
          sleep 0.01 while ProcessExecuter::MonitoredPipe.open_instances.each_key.any? { |pipe| pipe.state == :closing }
        end

        it 'should raise that exception once the grace has passed and leave the pipe open' do
          outcome, elapsed_time = unwind_the_pipe_close_from_a_signal_handler(raising_handler, :run)

          expect(elapsed_time).to be < ProcessExecuter::MonitoredPipe::ABANDONED_DRAIN_GRACE + 2
          expect(outcome).to be_an(Interrupt)
          expect(ProcessExecuter::MonitoredPipe.open_instance_count).to eq(1)
        end
      end
    end

    # Closing a pipe can't raise the same thing on every try in normal use, so
    # stubs stand in for a signal handler that raises each time it is tried
    context 'when closing a pipe is unwound every time it is tried' do
      let(:pipes) { [] }

      before do
        allow(ProcessExecuter::MonitoredPipe).to receive(:new).and_wrap_original do |original, *args, **kwargs|
          original.call(*args, **kwargs).tap do |pipe|
            pipes << pipe
            allow(pipe).to receive(:close).and_raise(Interrupt)
            allow(pipe).to receive(:close_without_draining).and_raise(Interrupt)
          end
        end
      end

      after do
        pipes.each do |pipe|
          allow(pipe).to receive(:close).and_call_original
          pipe.close
        end
      end

      it 'should stop closing the pipes again and raise the exception' do
        expect { ProcessExecuter.run('echo', 'output', out: StringIO.new) }.to raise_error(Interrupt)
        expect(pipes.first).to(
          have_received(:close_without_draining).exactly(ProcessExecuter::MonitoredPipe::MAX_CLOSE_RERUNS).times
        )
      end
    end

    # Opening a destination can block: a path that names a FIFO waits for a
    # reader. A stub that waits on a queue stands in for such an open.
    context 'when another thread raises into the thread making the call while an output destination is being opened' do
      let(:blocked_open) { Queue.new }
      let(:blocked_destination) { StringIO.new }
      let(:unwinding_error) { Class.new(StandardError) }

      before do
        queue = blocked_open
        blocked = blocked_destination
        allow(ProcessExecuter::Destinations).to receive(:factory).and_wrap_original do |original, destination|
          destination.equal?(blocked) ? queue.pop : original.call(destination)
        end
      end

      # The thread making the call, whose value is the error the call raised
      let(:caller_thread) do
        error_class = unwinding_error
        out = blocked_destination
        Thread.new do
          Thread.current.report_on_exception = false
          ProcessExecuter.run('echo', 'output', err: StringIO.new, out: out)
        rescue error_class => e
          e
        end
      end

      # Ends a call that is still waiting, so that a failure here leaves no thread or pipe behind
      after do
        blocked_open.close
        caller_thread.join(5)
      end

      it 'should raise that exception and leave no pipe open' do
        sleep 0.01 until caller_thread.status == 'sleep' || !caller_thread.alive?
        caller_thread.raise(unwinding_error)

        expect(caller_thread.join(2)&.value).to be_an(unwinding_error)
        expect(ProcessExecuter::MonitoredPipe.open_instance_count).to eq(0)
      end
    end

    context 'with a command that times out' do
      let(:command) { 'sleep 1' }
      let(:options) { { timeout_after: 0.01, out: StringIO.new, err: StringIO.new } }

      it 'is expected to raise an error' do
        expect { subject }.to raise_error(ProcessExecuter::Error)
      end

      context 'the error raised' do
        subject { result rescue $ERROR_INFO } # rubocop:disable Style/RescueModifier

        it { is_expected.to be_a(ProcessExecuter::TimeoutError) }

        it 'is expected to have the expected error message' do
          pid = subject.result.pid
          # :nocov: execution of this code is platform dependent
          expected_message =
            if jruby?
              %(["sleep 1"], status: pid #{pid} KILL (signal 9) timed out after 0.01s)
            elsif truffleruby?
              %(["sleep 1"], status: pid #{pid} exit nil timed out after 0.01s)
            elsif windows?
              %(["sleep 1"], status: pid #{pid} exit 0 timed out after 0.01s)
            else
              %(["sleep 1"], status: pid #{pid} SIGKILL (signal 9) timed out after 0.01s)
            end
          # :nocov:

          expect(subject.message).to eq expected_message
        end

        context 'the result object contained in the error' do
          subject { result rescue $ERROR_INFO.result } # rubocop:disable Style/RescueModifier

          it { is_expected.to be_a(ProcessExecuter::Result) }
          it { is_expected.to have_attributes(success?: nil, timed_out?: true) }
        end
      end
    end

    context 'with a command that times out after its subprocess was already reaped' do
      # Simulates the race where Timeout::Error is delivered after Process.wait2
      # has reaped the subprocess: the follow-up wait2 finds no child, the
      # status is lost, and the timed out result carries a nil status
      it 'is expected to raise ProcessExecuter::TimeoutError with a timed out result' do
        allow(Timeout).to receive(:timeout).and_raise(Timeout::Error)
        allow(Process).to receive(:kill)
        allow(Process).to receive(:wait2).and_raise(Errno::ECHILD)

        spawned_pid = nil
        allow(Process).to receive(:spawn).and_wrap_original do |original, *args, **kwargs|
          spawned_pid = original.call(*args, **kwargs)
        end

        expect { ProcessExecuter.run(*ruby_command('exit 0'), timeout_after: 1) }.to(
          raise_error(ProcessExecuter::TimeoutError) do |e|
            expect(e.result).to have_attributes(timed_out?: true, success?: nil)
          end
        )
      ensure
        # Reap the real subprocess the stubbed wait2 left behind
        begin
          Process.waitpid(spawned_pid) if spawned_pid
        rescue Errno::ECHILD
          # :nocov: only reached if the subprocess was reaped some other way
          nil
          # :nocov:
        end
      end
    end

    context 'with a command that exits due to an unhandled signal', if: !windows? do
      let(:command) { ruby_command <<~COMMAND }
        puts 'Hello world'
        Process.kill('KILL', Process.pid)
      COMMAND

      it 'is expected to raise an error' do
        expect { subject }.to raise_error(ProcessExecuter::Error)
      end

      context 'the error raised' do
        subject { result rescue $ERROR_INFO } # rubocop:disable Style/RescueModifier

        it { is_expected.to be_a(ProcessExecuter::SignaledError) }

        it 'is expected to have the expected error message' do
          pid = subject.result.pid

          # :nocov: execution of this code is platform dependent
          expected_message =
            if jruby?
              %(#{command.inspect}, status: pid #{pid} KILL (signal 9))
            elsif truffleruby?
              %(#{command.inspect}, status: pid #{pid} exit nil)
            else
              %(#{command.inspect}, status: pid #{pid} SIGKILL (signal 9))
            end
          # :nocov:

          expect(subject.message).to eq(expected_message)
        end

        context 'the result object contained in the error' do
          subject { result rescue $ERROR_INFO.result } # rubocop:disable Style/RescueModifier

          it { is_expected.to be_a(ProcessExecuter::Result) }
          it { is_expected.to have_attributes(signaled?: true, termsig: 9) }
        end
      end
    end

    context 'with raise_errors set to false' do
      context 'a command that returns exitstatus 1' do
        let(:command) { ruby_command <<~COMMAND }
          puts 'stdout output'
          STDERR.puts 'stderr output'
          exit 1
        COMMAND

        let(:options) { { raise_errors: false, out: stdout_buffer, err: stderr_buffer } }

        it 'is not expected to raise an error' do
          expect { subject }.not_to raise_error
        end

        it 'is expected to return an a Result' do
          expect(subject).to be_a(ProcessExecuter::Result)
          expect(subject).to have_attributes(success?: false, exitstatus: 1)
          expect(stdout_buffer.string.gsub("\r\n", "\n")).to eq("stdout output\n")
          expect(stderr_buffer.string.gsub("\r\n", "\n")).to eq("stderr output\n")
        end
      end

      context 'a command that times out' do
        let(:command) { 'sleep 1' }
        let(:options) { { raise_errors: false, timeout_after: 0.01 } }

        it 'is not expected to raise an error' do
          expect { subject }.not_to raise_error
        end

        it 'is expected to return a result' do
          expect(subject).to be_a(ProcessExecuter::Result)
          expect(subject).to have_attributes(success?: nil, timed_out?: true)
        end
      end

      context 'a command that exits due to an unhandled signal', if: !windows? do
        let(:command) { 'echo "Hello world" && kill -9 $$' }
        let(:options) { { raise_errors: false, out: StringIO.new, err: StringIO.new } }

        it 'is not expected to raise an error' do
          expect { subject }.not_to raise_error
        end

        it 'is expected to return a result' do
          expect(subject).to be_a(ProcessExecuter::Result)
          expect(subject).to have_attributes(signaled?: true, termsig: 9)
        end
      end
    end

    context 'with environment variables' do
      let(:existing_var) { ENV.find { |_k, v| v.size > 3 && v.size < 10 && v.match(/^\w+$/) } }
      let(:env) { { 'VAR1' => 'val1', 'PATH' => ENV.fetch('PATH', nil) } }

      let(:command) { [env, *ruby_command(<<~COMMAND)] }
        new_val = ENV.fetch('VAR1')
        existing_val = ENV.fetch('#{existing_var[0]}', '')
        puts "\#{new_val} \#{existing_val}"
      COMMAND

      context 'when adding environment variables' do
        it 'is expected to add those variables in the environment' do
          subject
          expect(stdout_buffer.string.gsub("\r\n", "\n")).to eq("val1 #{existing_var[1]}\n")
        end
      end

      context 'when removing environment variables' do
        let(:env) { { 'VAR1' => 'val1', existing_var[0] => nil } }
        it 'is expected to remove those variables from the environment' do
          subject
          expect(stdout_buffer.string.gsub("\r\n", "\n")).to eq("val1 \n")
        end
      end

      context 'when resetting the environment' do
        let(:command) { [env, *ruby_command(<<~COMMAND)] }
          print ENV.include?('#{existing_var[0]}')
        COMMAND

        let(:options) { { unsetenv_others: true, out: stdout_buffer, err: stderr_buffer } }

        it 'is expected to remove all existing variables from the environment and add the given variables' do
          subject
          expect(stdout_buffer.string.gsub("\r\n", "\n")).to eq('false')
        end
      end
    end

    context 'running the command in a different directory' do
      before { @tmpdir = File.realpath(Dir.mktmpdir) }
      after { FileUtils.remove_entry(@tmpdir) }
      let(:command) { ['ruby', '-e', 'puts Dir.pwd'] }
      let(:options) { { chdir: @tmpdir, out: stdout_buffer, err: stderr_buffer } }
      it 'is expected to run the command in the specified directory' do
        subject
        expect(stdout_buffer.string.gsub("\r\n", "\n")).to eq("#{@tmpdir}\n")
      end
    end

    context 'buffers are given for stdout and stderr' do
      let(:out) { StringIO.new }
      let(:err) { StringIO.new }
      let(:command) { ruby_command <<~COMMAND }
        puts 'stdout output'
        STDERR.puts 'stderr output'
      COMMAND
      let(:options) { { out: out, err: err } }
      it 'is expected to capture stdout and stderr to the given buffers' do
        subject
        expect(out.string.gsub("\r\n", "\n")).to eq("stdout output\n")
        expect(err.string.gsub("\r\n", "\n")).to eq("stderr output\n")
      end
    end

    context 'when a file is given to capture stdout and stderr' do
      let(:out) { File.open('stdout.txt', 'w') }
      let(:err) { File.open('stderr.txt', 'w') }
      let(:command) { ruby_command <<~COMMAND }
        puts 'stdout output'
        STDERR.puts 'stderr output'
      COMMAND
      let(:options) { { out: out, err: err } }

      it 'is expected to capture stdout to the file and stderr to the buffer' do
        Dir.mktmpdir do |dir|
          Dir.chdir(dir) do
            subject
            out.close
            err.close
            expect(File.read('stdout.txt').gsub("\r\n", "\n")).to eq("stdout output\n")
            expect(File.read('stderr.txt').gsub("\r\n", "\n")).to eq("stderr output\n")
          end
        end
      end
    end

    context 'when a pipe exception occurs' do
      let(:stdout_buffer) { double('stdout') }
      let(:stderr_buffer) { double('stderr') }

      before do
        allow(stdout_buffer).to receive(:write).and_raise(IOError)
        allow(stderr_buffer).to receive(:write).and_raise(IOError)
      end

      subject { ProcessExecuter.run('echo Hello', out: stdout_buffer, err: stderr_buffer) }

      it 'is expected to raise ProcessExecuter::ProcessIOError' do
        expect { subject }.to raise_error(ProcessExecuter::ProcessIOError)
      end
    end

    context 'when a pipe destination raises an exception that is not a StandardError' do
      let(:destination_error) { Exception.new('fatal destination error') }

      let(:stdout_destination) do
        error = destination_error
        Class.new do
          define_method(:write) { |_data| raise error }
        end.new
      end

      subject { ProcessExecuter.run('echo Hello', out: stdout_destination) }

      # A regression here leaks the out: pipe (issue #170: #close re-raises the
      # destination's exception before untracking the pipe). By that point the
      # pipe's monitoring thread and file descriptors are already shut down, so
      # untracking the pipe is all that is needed to confine the failure to this
      # example instead of failing the assert_no_open_instances hook of every
      # example that follows it.
      after do
        leaked_pipes = ProcessExecuter::MonitoredPipe.open_instances.keys
        leaked_pipes.each { |pipe| ProcessExecuter::MonitoredPipe.remove_open_instance(pipe) }
      end

      it 'is expected to raise ProcessExecuter::ProcessIOError with the destination error as its cause' do
        expect { subject }.to raise_error(ProcessExecuter::ProcessIOError) do |error|
          expect(error.cause).to be(destination_error)
        end
      end
    end

    context 'when creating a monitored pipe for a redirection option fails' do
      # Run#wrap_stdout_stderr processes the redirection options in the order
      # they were given (Ruby hashes preserve insertion order). out: is
      # deliberately given before the failing err: so that the out: pipe has
      # already been created when opening the err: destination raises
      # Errno::ENOENT.
      subject { ProcessExecuter.run('echo hi', out: StringIO.new, err: '/no/such/dir/x.log') }

      # A regression here leaks the out: pipe and its monitoring thread. Close
      # any leaked pipes so the leak fails this example (via its own
      # expectations) instead of every example that follows it: the global
      # assert_no_open_instances hook in spec_helper.rb runs after this hook
      # (after hooks run innermost first). #open_instances returns a dup, so
      # closing (which untracks) while iterating is safe.
      after do
        ProcessExecuter::MonitoredPipe.open_instances.each_key(&:close)
      end

      it 'is expected to raise the error from the destination that could not be created' do
        expect { subject }.to raise_error(Errno::ENOENT)
      end

      it 'is expected to close pipes already created for other redirection options' do
        pre_call_thread_count = Thread.list.size

        begin
          subject
        rescue StandardError
          # Only the cleanup behavior is asserted in this example
        end

        expect(ProcessExecuter::MonitoredPipe.open_instances).to be_empty
        expect(Thread.list.size).to eq(pre_call_thread_count)
      end
    end

    context 'when a pipe destination exception is recorded while unwinding from an unrelated error' do
      let(:failing_destination) { double('destination') }

      before do
        allow(failing_destination).to receive(:write).and_raise(RuntimeError, 'destination failed')
      end

      # The command writes to stdout, so the out: pipe records the destination
      # exception, and then exits 1, so a FailedError is in flight when the
      # ensure block in Run#call closes the pipes and checks them for recorded
      # exceptions.
      let(:command) { ruby_command(<<~RUBY) }
        puts 'some output'
        exit 1
      RUBY

      it 'is expected to raise the original error, not ProcessIOError' do
        expect do
          ProcessExecuter.run(*command, out: failing_destination, err: StringIO.new)
        end.to raise_error(ProcessExecuter::FailedError)
      end
    end

    context 'when closing a monitored pipe fails' do
      let(:out_destination) { StringIO.new }
      let(:close_error) { IOError.new('close failed') }

      # Make closing the out: pipe's destination raise. The pipe has closed by
      # then (releasing its monitoring thread, file descriptors, and tracking
      # entry), so these examples exercise only the cleanup loop in Run#call.
      before do
        allow(ProcessExecuter::MonitoredPipe).to receive(:new).and_wrap_original do |original, *args|
          original.call(*args).tap do |pipe|
            allow(pipe.destination).to receive(:close).and_raise(close_error) if args.first.equal?(out_destination)
          end
        end
      end

      # A regression here leaks the err: pipe; close leaked pipes so the leak
      # fails these examples instead of every example that follows them (see
      # the comment on the like-named hook above)
      after do
        ProcessExecuter::MonitoredPipe.open_instances.each_key(&:close)
      end

      context 'when no other error is being raised' do
        it 'is expected to close the remaining pipes and raise the close error' do
          expect do
            ProcessExecuter.run('echo hi', out: out_destination, err: StringIO.new)
          end.to raise_error(close_error)
          expect(ProcessExecuter::MonitoredPipe.open_instances).to be_empty
        end
      end

      context 'when another error is being raised' do
        let(:command) { ruby_command('exit 1') }

        it 'is expected to close the remaining pipes and raise the original error, not the close error' do
          expect do
            ProcessExecuter.run(*command, out: out_destination, err: StringIO.new)
          end.to raise_error(ProcessExecuter::FailedError)
          expect(ProcessExecuter::MonitoredPipe.open_instances).to be_empty
        end
      end
    end

    context 'when the same options object is used for a second run' do
      let(:options_object) { ProcessExecuter::Options::RunOptions.new(out: stdout_buffer) }

      it "is expected to leave the caller's destination in the options object after the run" do
        ProcessExecuter.run('echo one', options_object)
        expect(options_object.stdout_redirection_destination).to be(stdout_buffer)
      end

      it 'is expected to run both times and capture the output of both runs' do
        ProcessExecuter.run('echo one', options_object)
        ProcessExecuter.run('echo two', options_object)
        expect(stdout_buffer.string.gsub("\r\n", "\n")).to eq("one\ntwo\n")
      end
    end

    context 'when the caller passes their own MonitoredPipe as a destination' do
      let(:user_pipe) { ProcessExecuter::MonitoredPipe.new(stdout_buffer) }

      # The user's pipe is the caller's to close. Close it here so a leaked
      # pipe does not fail every example that follows via the global
      # assert_no_open_instances hook in spec_helper.rb. The guard makes the
      # hook safe even when a regression closes the pipe during the run.
      after do
        user_pipe.close if user_pipe.state == :open
      end

      it "is expected not to close the caller's pipe" do
        ProcessExecuter.run('echo one', out: user_pipe)
        expect(user_pipe.state).to eq(:open)
      end

      it 'is expected to allow the pipe to be reused for a second run' do
        ProcessExecuter.run('echo one', out: user_pipe)
        ProcessExecuter.run('echo two', out: user_pipe)
        user_pipe.close
        expect(stdout_buffer.string.gsub("\r\n", "\n")).to eq("one\ntwo\n")
      end
    end

    describe 'the options returned by result#options' do
      it 'is expected to hold the destination the user configured, not an internal pipe' do
        result = ProcessExecuter.run('echo one', out: stdout_buffer)
        expect(result.options.stdout_redirection_destination).to be(stdout_buffer)
      end
    end

    context 'when given a logger' do
      let(:logger) { Logger.new(log_buffer, level: log_level) }
      let(:log_buffer) { StringIO.new }

      context 'a command that returns exitstatus 0' do
        let(:command) { ruby_command <<~COMMAND }
          puts 'stdout output'
          STDERR.puts 'stderr output'
        COMMAND

        context 'when log level is WARN' do
          let(:log_level) { Logger::WARN }
          it 'is expected not to log anything' do
            subject
            expect(log_buffer.string).to be_empty
          end
        end

        context 'when log level is INFO' do
          let(:log_level) { Logger::INFO }
          it 'is expected to log the command and its status' do
            subject
            expect(log_buffer.string).to match(/INFO -- : PID \d+: \[.*?\] exited with status pid \d+ exit 0$/)
            expect(log_buffer.string).not_to match(/DEBUG -- : /)
          end
        end

        context 'when log level is DEBUG' do
          let(:log_level) { Logger::DEBUG }
          it 'is expected to log the command and its status AND the command stdout and stderr' do
            subject
            expect(log_buffer.string).to match(/INFO -- : PID \d+: \[.*?\] exited with status pid \d+ exit 0$/)
          end
        end
      end

      context 'a command that returns exitstatus 1' do
        let(:command) { 'echo "stdout output" && echo "stderr output" 1>&2 && exit 1' }
        let(:options) { { raise_errors: false, out: StringIO.new, err: StringIO.new } }

        context 'when log level is WARN' do
          let(:log_level) { Logger::WARN }
          it 'is expected not to log anything' do
            subject
            expect(log_buffer.string).to be_empty
          end
        end

        context 'when log level is INFO' do
          let(:log_level) { Logger::INFO }
          it 'is expected to log the command and its status' do
            subject
            expect(log_buffer.string).to match(/INFO -- : PID \d+: \[.*?\] exited with status pid \d+ exit 1$/)
            expect(log_buffer.string).not_to match(/DEBUG -- : /)
          end
        end
      end

      context 'a command that times out' do
        let(:command) { 'sleep 1' }
        let(:options) { { raise_errors: false, timeout_after: 0.01 } }

        context 'when log level is WARN' do
          let(:log_level) { Logger::WARN }
          it 'is expected not to log anything' do
            subject
            expect(log_buffer.string).to be_empty
          end
        end

        context 'when log level is INFO' do
          let(:log_level) { Logger::INFO }
          it 'is expected to log the command and its status' do
            subject

            # :nocov: execution of this code is platform dependent
            expected_message =
              if jruby?
                /INFO -- : PID \d+: \[.*?\] exited with status pid \d+ KILL \(signal 9\) timed out after 0.01s$/
              elsif truffleruby?
                /INFO -- : PID \d+: \[.*?\] exited with status pid \d+ exit nil timed out after 0.01s$/
              elsif windows?
                /INFO -- : PID \d+: \[.*?\] exited with status pid \d+ exit 0 timed out after 0.01s$/
              else
                /INFO -- : PID \d+: \[.*?\] exited with status pid \d+ SIGKILL \(signal 9\) timed out after 0.01s$/
              end
            # :nocov:

            expect(log_buffer.string).to match(expected_message)

            expect(log_buffer.string).not_to match(/DEBUG -- : /)
          end
        end
      end
    end

    context 'when given multiple destinations for stdout' do
      let(:command) { ruby_command <<~COMMAND }
        puts 'Test output'
      COMMAND

      it 'is expected to write stdout output to all destinations' do
        Dir.mktmpdir do |dir|
          Dir.chdir(dir) do
            out_buffer = StringIO.new

            File.open('stdout.txt', 'w') do |out_file|
              ProcessExecuter.run(*command, out: [:tee, out_buffer, out_file])
            end

            expect(out_buffer.string.gsub("\r\n", "\n")).to eq("Test output\n")
            expect(File.read('stdout.txt').gsub("\r\n", "\n")).to eq("Test output\n")
          end
        end
      end
    end

    describe 'capturing stdout and stderr' do
      context "when given { out: 'stdout.txt' }" do
        let(:command) { ruby_command "STDOUT.puts 'stdout output'" }
        let(:options) { { out: 'stdout.txt' } }
        it 'should capture stdout to the stdout.txt' do
          Dir.mktmpdir do |dir|
            Dir.chdir(dir) do
              ProcessExecuter.run(*command, **options)
              expect(File.read('stdout.txt').gsub("\r\n", "\n")).to eq("stdout output\n")
            end
          end
        end
      end

      context "when given { 1: 'stdout.txt' }" do
        let(:command) { ruby_command "STDOUT.puts 'stdout output'" }
        let(:options) { { 1 => 'stdout.txt' } }
        it 'should capture stdout to the stdout.txt' do
          Dir.mktmpdir do |dir|
            Dir.chdir(dir) do
              ProcessExecuter.run(*command, **options)
              expect(File.read('stdout.txt').gsub("\r\n", "\n")).to eq("stdout output\n")
            end
          end
        end
      end

      context "when given { STDOUT => 'stdout.txt' }" do
        let(:command) { ruby_command "STDOUT.puts 'stdout output'" }
        let(:options) { { $stdout => 'stdout.txt' } }
        it 'should capture stdout to the stdout.txt' do
          Dir.mktmpdir do |dir|
            Dir.chdir(dir) do
              ProcessExecuter.run(*command, **options)
              expect(File.read('stdout.txt').gsub("\r\n", "\n")).to eq("stdout output\n")
            end
          end
        end
      end

      context "when given { err: 'stderr.txt' }" do
        let(:command) { ruby_command "STDERR.puts 'stderr output'" }
        let(:options) { { err: 'stderr.txt' } }
        it 'should capture stderr to the stderr.txt' do
          Dir.mktmpdir do |dir|
            Dir.chdir(dir) do
              ProcessExecuter.run(*command, **options)
              expect(File.read('stderr.txt').gsub("\r\n", "\n")).to eq("stderr output\n")
            end
          end
        end
      end

      context "when given { 2 => 'stderr.txt' }" do
        let(:command) { ruby_command "STDERR.puts 'stderr output'" }
        let(:options) { { 2 => 'stderr.txt' } }
        it 'should capture stderr to the stderr.txt' do
          Dir.mktmpdir do |dir|
            Dir.chdir(dir) do
              ProcessExecuter.run(*command, **options)
              expect(File.read('stderr.txt').gsub("\r\n", "\n")).to eq("stderr output\n")
            end
          end
        end
      end

      context "when given { STDERR => 'stderr.txt' }" do
        let(:command) { ruby_command "STDERR.puts 'stderr output'" }
        let(:options) { { $stderr => 'stderr.txt' } }
        it 'should capture stderr to the stderr.txt' do
          Dir.mktmpdir do |dir|
            Dir.chdir(dir) do
              ProcessExecuter.run(*command, **options)
              expect(File.read('stderr.txt').gsub("\r\n", "\n")).to eq("stderr output\n")
            end
          end
        end
      end

      context "when given { out: 'stdout.txt', err: 'stderr.txt' }" do
        let(:command) { ruby_command "STDOUT.puts 'stdout output'; STDERR.puts 'stderr output'" }
        let(:options) { { out: 'stdout.txt', err: 'stderr.txt' } }

        it 'should capture stdout to the stdout.txt' do
          Dir.mktmpdir do |dir|
            Dir.chdir(dir) do
              ProcessExecuter.run(*command, **options)
              expect(File.read('stdout.txt').gsub("\r\n", "\n")).to eq("stdout output\n")
            end
          end
        end

        it 'should capture stderr to the stderr.txt' do
          Dir.mktmpdir do |dir|
            Dir.chdir(dir) do
              ProcessExecuter.run(*command, **options)
              expect(File.read('stderr.txt').gsub("\r\n", "\n")).to eq("stderr output\n")
            end
          end
        end
      end

      context "when given { [1, 2] => 'output.txt' }" do
        let(:command) { ruby_command "STDOUT.puts 'stdout output'; STDERR.puts 'stderr output'" }
        let(:options) { { [1, 2] => 'output.txt' } }
        it 'should capture both stdout and stderr to output.txt' do
          Dir.mktmpdir do |dir|
            Dir.chdir(dir) do
              ProcessExecuter.run(*command, **options)
              expect(File.read('output.txt').gsub("\r\n", "\n")).to match(/^stdout output\n/)
              expect(File.read('output.txt').gsub("\r\n", "\n")).to match(/^stderr output\n/)
            end
          end
        end
      end
    end

    describe 'when the destination is [:child, fd]', if: !windows? && !truffleruby? do
      it 'should capture the redirected output' do
        command = ruby_command(<<~RUBY)
          STDOUT.puts 'stdout output'
          STDERR.puts 'stderr output'
        RUBY

        Dir.mktmpdir do |dir|
          Dir.chdir(dir) do
            File.open('output.txt', 'w') do |file|
              options = { out: [:child, 6], err: [:child, 6], 6 => file }
              ProcessExecuter.run(*command, **options)
            end

            expect(File.read('output.txt').gsub("\r\n", "\n")).to match(/^stdout output\n/)
            expect(File.read('output.txt').gsub("\r\n", "\n")).to match(/^stderr output\n/)
          end
        end
      end
    end

    describe 'when the out: destination is :close' do
      context 'when nothing is output to stdout' do
        it 'should not raise an error' do
          command = %w[sleep 0]
          options = { out: :close, err: :close }
          expect { ProcessExecuter.run(*command, **options) }.not_to raise_error
        end
      end

      context 'when something is output to stdout', if: !windows? do
        # On Windows, closing stdout and then writing to it does not raise an error
        # The shell's builtin echo, not the echo program: a program need not
        # fail on a write to a closed stdout, and the echo in Ubuntu 26.04
        # exits 0
        it 'should raise a ProcessExecuter::FailedError' do
          command = ['sh', '-c', 'echo hello']
          options = { out: :close, err: :close }
          expect { ProcessExecuter.run(*command, **options) }.to raise_error(ProcessExecuter::FailedError)
        end
      end
    end

    describe 'Raises a SpawnError if Process.spawn raises an error' do
      subject { ProcessExecuter.run(*command, **options, out: StringIO.new, err: StringIO.new) }
      let(:command) { ['echo hello'] }
      let(:options) { {} }

      context 'with an invalid command' do
        let(:command) { ['invalid_command'] }

        it 'should raise a ProcessExecuter::SpawnError' do
          expect { subject }.to raise_error(ProcessExecuter::SpawnError)
        end
      end

      context 'when the chdir option is a path to a non-existant directory' do
        let(:options) { { chdir: '/invalid/path/to/dir' } }

        context 'when run with MRI, non-Windows', if: mri? && !windows? do
          it 'is expected to raise an error' do
            expect { subject }.to raise_error(ProcessExecuter::SpawnError)
          end
        end

        context 'when run with MRI on Windows', if: mri? && windows? do
          # This example was skipped as a hang. Before MonitoredPipe#close was
          # bounded it did hang; afterward it passed in 10 seconds and silenced
          # the rest of the run. The failed spawn left fd 1 and fd 2 of this
          # process pointed at the write ends of the MonitoredPipes (Ruby Bug
          # #22540, https://bugs.ruby-lang.org/issues/22540), so the pipes never
          # reached end-of-file and everything rspec printed went into them.

          it 'is expected to raise an error' do
            # :nocov: execution of this code is platform dependent
            expect { subject }.to raise_error(ProcessExecuter::SpawnError)
            # :nocov:
          end
        end

        # TruffleRuby does not raise errors in the same cases as MRI (see
        # oracle/truffleruby#3825)
        #
        context 'when run with TruffleRuby', if: truffleruby? do
          it 'is expected to return a Result with exitstatus 1 (which raises a FailedError)' do
            # :nocov: execution of this code is platform dependent
            expect { subject }.to raise_error(ProcessExecuter::FailedError)
            # :nocov:
          end
        end

        # JRuby does not raise a SpawnError for an invalid chdir path. Older
        # versions silently ignored the option; current versions attempt the
        # chdir in the launched shell, which fails with a non-zero exitstatus
        # (which raises a FailedError).
        #
        context 'when run with JRuby', if: jruby? do
          it 'is expected to fail the command instead of raising a SpawnError' do
            # :nocov: execution of this code is platform dependent
            expect { subject }.to raise_error(ProcessExecuter::FailedError)
            # :nocov:
          end
        end
      end
    end

    describe 'encoding' do
      context 'when stdout containing binary content is redirected to a file' do
        before do
          @tmpdir = File.realpath(Dir.mktmpdir)
          @input_file = File.join(@tmpdir, 'input.txt')
          @output_file = File.join(@tmpdir, 'output.txt')
          @options = { out: @output_file }
        end

        after do
          FileUtils.rm_rf(@tmpdir)
        end

        it 'should write the binary content to the file' do
          binary_content = "\xA5\xE9\x80".b
          File.write(@input_file, binary_content) # Write binary content to the input file
          input_file_content = File.binread(@input_file)
          expect(input_file_content).to eq(binary_content)

          command = "cat #{@input_file}"

          result = ProcessExecuter.run(command, **@options)
          expect(result.exitstatus).to eq(0)

          output_file_content = File.binread(@output_file)
          expect(output_file_content.encoding).to eq(Encoding::ASCII_8BIT)

          # this is the key assertion...
          expect(output_file_content).to eq(binary_content)
        end
      end
    end
  end
end
