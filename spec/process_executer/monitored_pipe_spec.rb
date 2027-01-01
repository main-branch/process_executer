# frozen_string_literal: true

require 'timeout'
require 'tmpdir'

RSpec.describe ProcessExecuter::MonitoredPipe do
  # Tear down a pipe whose threads are wedged so that a deadlock fails this
  # example instead of hanging the whole suite (including the global
  # `assert_no_open_instances` hook).
  # Every step is a no-op when the pipe already closed normally, so this is safe
  # to call unconditionally: killing a dead thread does nothing, the fds are
  # guarded by #closed?, and remove_open_instance deletes a key that may not be
  # there.
  def force_close(pipe, *threads)
    threads.compact.each(&:kill)
    pipe.thread.kill
    [pipe.pipe_writer, pipe.pipe_reader, pipe.wake_writer, pipe.wake_reader].each do |io|
      io.close unless io.closed?
    end
    described_class.remove_open_instance(pipe)
  end

  # Wait up to `timeout` seconds for the block to return a truthy value.
  # Returns when it does or when the deadline passes. The caller asserts the
  # awaited condition afterward, so a timeout produces a diagnostic failure
  # instead of hanging the suite.
  def wait_until(timeout: 10)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    sleep(0.01) until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
  end

  let(:monitored_pipe) { described_class.new(destination) }
  let(:output_writer) { StringIO.new }
  let(:destination) { output_writer }

  let(:blocking_destination) { BlockingDestination.new }

  context 'when used to wrap an output destination for Process.spawn' do
    context 'when the output destination is nil' do
      let(:destination) { nil }
      it 'should raise an ProcessExecuter::ArgumentError' do
        expect { ProcessExecuter::MonitoredPipe.new(nil) }.to(
          raise_error(ProcessExecuter::ArgumentError, 'Destination nil is not compatible with MonitoredPipe')
        )
      end
    end

    context 'when the output destination is an fd' do
      it 'should write output to the fd' do
        command = ruby_command(<<~COMMAND)
          puts 'stdout output'
        COMMAND
        Dir.mktmpdir do |dir|
          path = File.join(dir, 'output.txt')
          File.open(path, 'w', 0o644) do |f|
            fd = f.fileno
            monitored_pipe = ProcessExecuter::MonitoredPipe.new(fd)
            _pid, status = Process.wait2(Process.spawn(*command, out: monitored_pipe))
            monitored_pipe.close

            expect(monitored_pipe.exception).to be_nil
            expect(status.exitstatus).to eq(0)
          end
          expect(File.read(path).gsub("\r\n", "\n")).to eq("stdout output\n")
        end
      end
    end

    context 'when the output destination is a Symbol' do
      context 'when the output destination is :out' do
        it 'should write output to STDERR in the child to STDOUT in the parent' do
          command = ruby_command(<<~COMMAND)
            $stderr.puts 'child stderr output'
          COMMAND
          monitored_pipe = ProcessExecuter::MonitoredPipe.new(:out)

          stdout_buffer = StringIO.new
          saved_stdout = $stdout
          $stdout = stdout_buffer

          _pid, status = Process.wait2(Process.spawn(*command, err: monitored_pipe))
          monitored_pipe.close

          $stdout = saved_stdout

          expect(monitored_pipe.exception).to be_nil
          expect(status.exitstatus).to eq(0)
          expect(stdout_buffer.string.gsub("\r\n", "\n")).to eq("child stderr output\n")
        end
      end

      context 'when the output destination is :err' do
        it 'should write the child\'s STDOUT to the parent\'s STDERR' do
          command = ruby_command(<<~COMMAND)
            puts 'child stdout output'
          COMMAND
          monitored_pipe = ProcessExecuter::MonitoredPipe.new(:err)

          stderr_buffer = StringIO.new
          saved_stderr = $stderr
          $stderr = stderr_buffer

          _pid, status = Process.wait2(Process.spawn(*command, out: monitored_pipe))
          monitored_pipe.close

          $stderr = saved_stderr

          expect(monitored_pipe.exception).to be_nil
          expect(status.exitstatus).to eq(0)
          expect(stderr_buffer.string.gsub("\r\n", "\n")).to eq("child stdout output\n")
        end
      end
    end

    context 'when the output destination is a File opened for writing' do
      it 'should write output to the file and not close the file' do
        command = ruby_command(<<~COMMAND)
          puts 'stdout output'
        COMMAND

        Dir.mktmpdir do |dir|
          path = File.join(dir, 'output.txt')
          File.open(path, 'w', 0o644) do |f|
            monitored_pipe = ProcessExecuter::MonitoredPipe.new(f)
            _pid, status = Process.wait2(Process.spawn(*command, out: monitored_pipe))
            monitored_pipe.close

            expect(monitored_pipe.exception).to be_nil
            expect(status.exitstatus).to eq(0)
            expect(f.closed?).to eq(false)
          end

          expect(File.read(path).gsub("\r\n", "\n")).to eq("stdout output\n")
        end
      end
    end

    context 'when the output destination is a filepath' do
      context 'when the filepath does not exist' do
        it 'should create the file with 0644 perms and write output to the file' do
          command = ruby_command(<<~COMMAND)
            puts 'stdout output'
          COMMAND

          Dir.mktmpdir do |dir|
            filepath = File.join(dir, 'output.txt')
            monitored_pipe = ProcessExecuter::MonitoredPipe.new(filepath)
            _pid, status = Process.wait2(Process.spawn(*command, out: monitored_pipe))
            monitored_pipe.close

            expect(monitored_pipe.exception).to be_nil
            expect(status.exitstatus).to eq(0)
            unless windows?
              file_permissions = File.stat(filepath).mode & 0o7777
              expect(file_permissions).to eq(0o644)
            end
            expect(File.read(filepath).gsub("\r\n", "\n")).to eq("stdout output\n")
          end
        end
      end

      context 'when the filepath exists' do
        it 'should overrite the file with the output and not change the file perms' do
          command = ruby_command(<<~COMMAND)
            puts 'stdout output'
          COMMAND

          Dir.mktmpdir do |dir|
            filepath = File.join(dir, 'output.txt')

            File.open(filepath, 'w', 0o600) do |f|
              f.puts 'initial content'
              f.close

              monitored_pipe = ProcessExecuter::MonitoredPipe.new(filepath)
              _pid, status = Process.wait2(Process.spawn(*command, out: monitored_pipe))
              monitored_pipe.close

              expect(monitored_pipe.exception).to be_nil
              expect(status.exitstatus).to eq(0)
            end

            unless windows?
              file_permissions = File.stat(filepath).mode & 0o7777
              expect(file_permissions).to eq(0o600)
            end
            expect(File.read(filepath).gsub("\r\n", "\n")).to eq("stdout output\n")
          end
        end
      end
    end

    context 'when the output destination is an array in the form [filepath]' do
      # [filepath] only works for stdin
      it 'should raise an ProcessExecuter::ArgumentError' do
        expect { ProcessExecuter::MonitoredPipe.new(['filepath']) }.to(
          raise_error(ProcessExecuter::ArgumentError, 'Destination ["filepath"] is not compatible with MonitoredPipe')
        )
      end
    end

    context 'when the output destination is an array in the form [filepath, mode]' do
      context 'when mode is "r"' do
        before do
          ProcessExecuter::MonitoredPipe.assert_no_open_instances
        end

        after do
          ProcessExecuter::MonitoredPipe.assert_no_open_instances
        end

        it 'the exception methods should note that an IOError was raised' do
          command = ruby_command(<<~COMMAND)
            puts 'stdout output'
          COMMAND
          Dir.mktmpdir do |dir|
            filepath = File.join(dir, 'output.txt')
            File.write(filepath, 'initial content')
            monitored_pipe = ProcessExecuter::MonitoredPipe.new([filepath, 'r'])
            begin
              _pid, _status = Process.wait2(Process.spawn(*command, out: monitored_pipe))
            ensure
              monitored_pipe.close
            end

            # We should try to model what happens in this command:
            #
            #   pid, status = Process.wait2(Process.spawn(*command, out: ['output.txt', 'r']))
            #
            # This command returns a status with exitstatus == 1 and outputs "echo:
            # fflush: Bad file descriptor" to stderr
            #
            # However, the current implementation does this (which I think is reasonable):
            #
            expect(monitored_pipe.exception.inspect).to eq('#<IOError: not opened for writing>')
          end
        end
      end

      context 'when mode is "w"' do
        context 'when the filepath does not exist' do
          it 'should create the file with perms 0o644 and write output to the file' do
            command = ruby_command(<<~COMMAND)
              puts 'stdout output'
            COMMAND

            Dir.mktmpdir do |dir|
              filepath = File.join(dir, 'output.txt')
              monitored_pipe = ProcessExecuter::MonitoredPipe.new([filepath, 'w'])
              _pid, status = Process.wait2(Process.spawn(*command, out: monitored_pipe))
              monitored_pipe.close

              expect(monitored_pipe.exception).to be_nil
              expect(status.exitstatus).to eq(0)

              unless windows?
                file_permissions = File.stat(filepath).mode & 0o7777
                expect(file_permissions).to eq(0o644)
              end
              expect(File.read(filepath).gsub("\r\n", "\n")).to eq("stdout output\n")
            end
          end
        end

        context 'when the filepath exists' do
          it 'should overrite the file with the output and not change the file perms' do
            command = ruby_command(<<~COMMAND)
              # Suppresses conversion between EOL and CRLF
              puts 'stdout output'
            COMMAND

            Dir.mktmpdir do |dir|
              filepath = File.join(dir, 'output.txt')
              File.open(filepath, 'w', 0o600) { |f| f.puts 'initial content' }

              monitored_pipe = ProcessExecuter::MonitoredPipe.new([filepath, 'w'])
              _pid, status = Process.wait2(Process.spawn(*command, out: monitored_pipe))
              monitored_pipe.close

              expect(monitored_pipe.exception).to be_nil
              expect(status.exitstatus).to eq(0)

              unless windows?
                file_permissions = File.stat(filepath).mode & 0o7777
                expect(file_permissions).to eq(0o600)
              end
              expect(File.read(filepath).gsub("\r\n", "\n")).to eq("stdout output\n")
            end
          end
        end
      end

      context 'when mode is "a"' do
        context 'when the filepath does not exist' do
          it 'should create the file with 0o644 perms and write output to the file' do
            command = ruby_command(<<~COMMAND)
              # Suppresses conversion between EOL and CRLF
              puts 'stdout output'
            COMMAND

            Dir.mktmpdir do |dir|
              filepath = File.join(dir, 'output.txt')
              monitored_pipe = ProcessExecuter::MonitoredPipe.new([filepath, 'a'])
              _pid, status = Process.wait2(Process.spawn(*command, out: monitored_pipe))
              monitored_pipe.close

              expect(monitored_pipe.exception).to be_nil
              expect(status.exitstatus).to eq(0)

              unless windows?
                file_permissions = File.stat(filepath).mode & 0o7777
                expect(file_permissions).to eq(0o644)
              end
              expect(File.read(filepath).gsub("\r\n", "\n")).to eq("stdout output\n")
            end
          end
        end

        context 'when the filepath exists' do
          it 'should append the output to the file and not change the file perms' do
            command = ruby_command(<<~COMMAND)
              puts 'stdout output'
            COMMAND

            Dir.mktmpdir do |dir|
              filepath = File.join(dir, 'output.txt')
              File.open(filepath, 'w', 0o600) { |f| f.puts 'initial content' }

              monitored_pipe = ProcessExecuter::MonitoredPipe.new([filepath, 'a'])
              _pid, status = Process.wait2(Process.spawn(*command, out: monitored_pipe))
              monitored_pipe.close

              expect(monitored_pipe.exception).to be_nil
              expect(status.exitstatus).to eq(0)

              unless windows?
                file_permissions = File.stat(filepath).mode & 0o7777
                expect(file_permissions).to eq(0o600)
              end
              expect(File.read(filepath).gsub("\r\n", "\n")).to eq("initial content\nstdout output\n")
            end
          end
        end
      end
    end

    context 'when the output destination is an array in the form [filepath, mode, perm]' do
      context 'when mode is "w"' do
        context 'when the filepath does not exist' do
          it 'should create the file with the given perms and write output to the file' do
            command = ruby_command(<<~COMMAND)
              puts 'stdout output'
            COMMAND

            Dir.mktmpdir do |dir|
              filepath = File.join(dir, 'output.txt')
              monitored_pipe = ProcessExecuter::MonitoredPipe.new([filepath, 'w', 0o600])
              _pid, status = Process.wait2(Process.spawn(*command, out: monitored_pipe))
              monitored_pipe.close

              expect(monitored_pipe.exception).to be_nil
              expect(status.exitstatus).to eq(0)

              unless windows?
                file_permissions = File.stat(filepath).mode & 0o7777
                expect(file_permissions).to eq(0o600)
              end
              expect(File.read(filepath).gsub("\r\n", "\n")).to eq("stdout output\n")
            end
          end
        end
        context 'when the filepath exists' do
          it 'should overrite the file with the output and not chnage the file perms' do
            command = ruby_command(<<~COMMAND)
              puts 'stdout output'
            COMMAND

            Dir.mktmpdir do |dir|
              filepath = File.join(dir, 'output.txt')
              File.open(filepath, 'w', 0o600) { |f| f.puts 'initial content' }

              monitored_pipe = ProcessExecuter::MonitoredPipe.new([filepath, 'w', 0o644])
              _pid, status = Process.wait2(Process.spawn(*command, out: monitored_pipe))
              monitored_pipe.close

              expect(monitored_pipe.exception).to be_nil
              expect(status.exitstatus).to eq(0)

              unless windows?
                file_permissions = File.stat(filepath).mode & 0o7777
                expect(file_permissions).to eq(0o600)
              end
              expect(File.read(filepath).gsub("\r\n", "\n")).to eq("stdout output\n")
            end
          end
        end
      end

      context 'when mode is "a"' do
        context 'when the filepath does not exist' do
          it 'should create the file with the given perms and write output to the file' do
            command = ruby_command(<<~COMMAND)
              puts 'stdout output'
            COMMAND

            Dir.mktmpdir do |dir|
              filepath = File.join(dir, 'output.txt')
              monitored_pipe = ProcessExecuter::MonitoredPipe.new([filepath, 'a', 0o600])
              _pid, status = Process.wait2(Process.spawn(*command, out: monitored_pipe))
              monitored_pipe.close

              expect(monitored_pipe.exception).to be_nil
              expect(status.exitstatus).to eq(0)

              unless windows?
                file_permissions = File.stat(filepath).mode & 0o7777
                expect(file_permissions).to eq(0o600)
              end
              expect(File.read(filepath).gsub("\r\n", "\n")).to eq("stdout output\n")
            end
          end
        end

        context 'when the filepath exists' do
          it 'should append the output to the file and not change the file perms' do
            command = ruby_command(<<~COMMAND)
              puts 'stdout output'
            COMMAND

            Dir.mktmpdir do |dir|
              filepath = File.join(dir, 'output.txt')
              File.open(filepath, 'w', 0o600) { |f| f.puts 'initial content' }

              monitored_pipe = ProcessExecuter::MonitoredPipe.new([filepath, 'a', 0o644])
              _pid, status = Process.wait2(Process.spawn(*command, out: monitored_pipe))
              monitored_pipe.close

              expect(monitored_pipe.exception).to be_nil
              expect(status.exitstatus).to eq(0)

              unless windows?
                file_permissions = File.stat(filepath).mode & 0o7777
                expect(file_permissions).to eq(0o600)
              end
              expect(File.read(filepath).gsub("\r\n", "\n")).to eq("initial content\nstdout output\n")
            end
          end
        end
      end
    end

    context 'when the output destination is an array in the form [:child, fd]' do
      # redirect the source to the destination fd in the child process
      it 'should raise a ProcessExecuter::ArgumentError' do
        expect { ProcessExecuter::MonitoredPipe.new([:child, 1]) }.to(
          raise_error(ProcessExecuter::ArgumentError, 'Destination [:child, 1] is not compatible with MonitoredPipe')
        )
      end
    end

    context 'when the output destination is :close' do
      # close the fd in the child process
      it 'should raise a ProcessExecuter::ArgumentError' do
        expect { ProcessExecuter::MonitoredPipe.new(:close) }.to(
          raise_error(ProcessExecuter::ArgumentError, 'Destination :close is not compatible with MonitoredPipe')
        )
      end
    end

    context 'when the output destination is an object that responds to #write but not #fileno' do
      it 'should write output to the object' do
        output_writer = StringIO.new
        monitored_pipe = ProcessExecuter::MonitoredPipe.new(output_writer)
        command = ruby_command(<<~COMMAND)
          puts 'stdout output'
        COMMAND
        _pid, status = Process.wait2(Process.spawn(*command, out: monitored_pipe))
        monitored_pipe.close
        expect(monitored_pipe.exception).to be_nil
        expect(status.exitstatus).to eq(0)
        expect(output_writer.string.gsub("\r\n", "\n")).to eq("stdout output\n")
      end
    end

    context 'when the output destination is another monitored pipe' do
      it 'should write output to the other monitored pipe' do
        output_writer = StringIO.new
        monitored_pipe1 = ProcessExecuter::MonitoredPipe.new(output_writer)
        monitored_pipe2 = ProcessExecuter::MonitoredPipe.new(monitored_pipe1)
        command = ruby_command(<<~COMMAND)
          puts 'stdout output'
        COMMAND
        _pid, status = Process.wait2(Process.spawn(*command, out: monitored_pipe2))
        monitored_pipe2.close
        monitored_pipe1.close
        expect(monitored_pipe1.exception).to be_nil
        expect(monitored_pipe2.exception).to be_nil
        expect(status.exitstatus).to eq(0)
        expect(output_writer.string.gsub("\r\n", "\n")).to eq("stdout output\n")
      end
    end

    context 'when the output destination is an array of objects containing one or more of: ' \
            'fd, File opened for writing, filepath, [filepath, mode], [filepath, mode, perms],
            and objects responding to #write but not #fileno' do
      it 'should write output to all the objects' do
        Dir.mktmpdir do |dir|
          destination1 = File.join(dir, 'output1.txt')
          filepath2 = File.join(dir, 'output2.txt')
          destination3 = StringIO.new

          File.open(filepath2, 'w', 0o644) do |destination2|
            monitored_pipe = ProcessExecuter::MonitoredPipe.new([:tee, destination1, destination2, destination3])

            command = ruby_command(<<~COMMAND)
              puts 'stdout output'
            COMMAND
            _pid, status = Process.wait2(Process.spawn(*command, out: monitored_pipe))
            monitored_pipe.close

            expect(monitored_pipe.exception).to be_nil
            expect(status.exitstatus).to eq(0)
          end

          expect(File.read(destination1).gsub("\r\n", "\n")).to eq("stdout output\n")
          expect(File.read(filepath2).gsub("\r\n", "\n")).to eq("stdout output\n")
          expect(destination3.string.gsub("\r\n", "\n")).to eq("stdout output\n")
        end
      end
    end
  end

  describe '#initialize' do
    after { monitored_pipe.close }

    it 'should create a new monitored pipe' do
      expect(monitored_pipe).to have_attributes(
        thread: Thread,
        destination: ProcessExecuter::Destinations::DestinationBase,
        pipe_reader: IO,
        pipe_writer: IO,
        wake_reader: IO,
        wake_writer: IO,
        chunk_size: Integer
      )
    end

    it 'should start a thread to monitor the pipe' do
      expect(monitored_pipe.thread.alive?).to eq(true)
    end

    it 'should set the state to :open' do
      expect(monitored_pipe.state).to eq(:open)
    end
  end

  context 'when #initialize fails after the destination is created' do
    # Capture the destination created by #initialize so these examples can
    # assert it was closed even though the failed #initialize never returns a
    # MonitoredPipe instance to inspect.
    before do
      allow(ProcessExecuter::Destinations).to receive(:factory).and_wrap_original do |original, *args|
        original.call(*args).tap do |destination|
          @created_destination = destination
          allow(destination).to receive(:close).and_call_original
        end
      end
    end

    attr_reader :created_destination

    context 'when IO.pipe raises Errno::EMFILE' do
      before do
        allow(IO).to receive(:pipe).and_raise(Errno::EMFILE)
      end

      it 'should close the destination and re-raise the Errno::EMFILE' do
        Dir.mktmpdir do |dir|
          filepath = File.join(dir, 'output.txt')
          expect { described_class.new(filepath) }.to raise_error(Errno::EMFILE)
          expect(created_destination.file.closed?).to eq(true)
        end
      end
    end

    context 'when the destination is not compatible with MonitoredPipe' do
      it 'should close the destination and raise a ProcessExecuter::ArgumentError' do
        expect { described_class.new([:child, 6]) }.to(
          raise_error(ProcessExecuter::ArgumentError, 'Destination [:child, 6] is not compatible with MonitoredPipe')
        )
        expect(created_destination).to have_received(:close)
      end
    end

    context 'when creating the wake pipe raises Errno::EMFILE' do
      before do
        # The first IO.pipe call creates the data pipe; the second creates the
        # wake pipe. Let the first succeed (capturing its IOs) and fail the
        # second so the example can assert the data pipe was cleaned up.
        io_pipe_calls = 0
        allow(IO).to receive(:pipe).and_wrap_original do |original, *args|
          io_pipe_calls += 1
          raise Errno::EMFILE if io_pipe_calls == 2

          original.call(*args).tap do |pipe_reader, pipe_writer|
            @created_pipe_reader = pipe_reader
            @created_pipe_writer = pipe_writer
          end
        end
      end

      it 'should close the destination and both data pipe ends and re-raise the Errno::EMFILE' do
        Dir.mktmpdir do |dir|
          filepath = File.join(dir, 'output.txt')
          expect { described_class.new(filepath) }.to raise_error(Errno::EMFILE)
          expect(created_destination.file.closed?).to eq(true)
          expect(@created_pipe_reader.closed?).to eq(true)
          expect(@created_pipe_writer.closed?).to eq(true)
        end
      end
    end

    context 'when starting the monitoring thread raises a ThreadError' do
      before do
        # The first IO.pipe call creates the data pipe; the second creates the
        # wake pipe. Capture the IOs from both so the example can assert all
        # four were closed.
        @created_pipes = []
        allow(IO).to receive(:pipe).and_wrap_original do |original, *args|
          original.call(*args).tap { |pipe_ios| @created_pipes << pipe_ios }
        end
        allow(Thread).to receive(:new).and_raise(ThreadError)
      end

      it 'should close the destination and all four pipe ends and re-raise the ThreadError' do
        Dir.mktmpdir do |dir|
          filepath = File.join(dir, 'output.txt')
          expect { described_class.new(filepath) }.to raise_error(ThreadError)
          expect(created_destination.file.closed?).to eq(true)
          expect(@created_pipes.size).to eq(2)
          expect(@created_pipes.flatten).to all(satisfy(&:closed?))
        end
      end
    end
  end

  describe 'the monitoring thread' do
    context 'when the pipe is idle' do
      it 'should block waiting for pipe events instead of polling' do
        # Each call to #monitor_pipe is one wakeup of the monitoring thread's
        # loop. A loop that blocks until the pipe has data (or is being closed)
        # accumulates only a handful of calls over an idle window; a loop that
        # polls on a short timeout wakes about once per millisecond,
        # accumulating hundreds.
        #
        # A Queue is used as the counter because it is thread safe: the
        # monitoring thread pushes while this thread reads the size.
        monitor_pipe_calls = Queue.new

        # Stub the class, not the instance: referencing `monitored_pipe` here
        # would start its monitoring thread and then modify the instance's
        # singleton class while that thread is calling #monitor_pipe in a tight
        # loop. JRuby can raise a transient NoMethodError from a method lookup
        # that races the singleton class modification.
        allow_any_instance_of(described_class).to receive(:monitor_pipe).and_wrap_original do |original, *args|
          monitor_pipe_calls.push(:wakeup)
          original.call(*args)
        end

        monitored_pipe

        # The idle window: nothing writes to the pipe
        sleep(0.2)

        wakeups = monitor_pipe_calls.size
        monitored_pipe.close

        # A 1ms poll accumulates ~200 wakeups over this window. The generous
        # single-digit threshold keeps scheduling jitter on slow CI hosts from
        # flaking the example.
        expect(wakeups).to be < 10
      end
    end

    # A thread starts with the interrupt mask of the thread that created it.
    # Commands::Run creates its pipes with every interrupt held, and a
    # monitoring thread that kept that mask could not be killed: Ruby would
    # wait for it for ever when the process exits.
    context 'when the pipe is created while interrupts are held' do
      let(:destination) { blocking_destination }
      let(:monitored_pipe) { Thread.handle_interrupt(Object => :never) { described_class.new(destination) } }

      before do
        monitored_pipe.write('output')
        wait_until { destination.writing? }
      end

      after do
        destination.release
        force_close(monitored_pipe)
      end

      it 'should still end when it is killed, as Ruby kills it at exit' do
        monitored_pipe.thread.kill

        expect(monitored_pipe.thread.join(2)).to eq(monitored_pipe.thread)
      end
    end

    # Building the destination can block: Destinations::FilePath opens its file,
    # and opening a FIFO waits for a reader. A stub that waits on a queue stands
    # in for such an open.
    context 'when building the destination blocks while interrupts are held' do
      let(:blocked_open) { Queue.new }
      let(:unwinding_error) { Class.new(StandardError) }

      before do
        queue = blocked_open
        allow(ProcessExecuter::Destinations).to receive(:factory) { queue.pop }
      end

      # A thread that creates a pipe with interrupts held, whose value is the error raised into it
      let(:creator) do
        pipe_class = described_class
        error_class = unwinding_error
        Thread.new do
          Thread.current.report_on_exception = false
          Thread.handle_interrupt(Object => :never) { pipe_class.new(StringIO.new) }
        rescue error_class => e
          e
        end
      end

      before { wait_until { creator.status == 'sleep' } }

      # Ends a creator that is still waiting, so that a failure here leaves no thread behind
      after do
        blocked_open.close
        creator.join(5)
      end

      it 'should let an exception raised from another thread end the wait' do
        creator.raise(unwinding_error)

        expect(creator.join(2)&.value).to be_an(unwinding_error)
      end

      it 'should let a kill from another thread end the wait' do
        creator.kill

        expect(creator.join(2)).to eq(creator)
      end
    end
  end

  describe '#close' do
    context 'when a close was unwound after it set the state and before it woke the monitoring thread' do
      # What a signal handler that raises does when it lands between those two
      # steps. A copy of the write end is held open, as a leaked descriptor or
      # a descendant process would hold it, so the pipe can't reach end-of-file
      # and only the wake byte can end the monitoring thread's wait.
      let(:interruption) { Class.new(StandardError).new('interrupted') }
      let(:held_write_end) { monitored_pipe.pipe_writer.dup }

      before do
        held_write_end
        # The monitoring thread must already be waiting for pipe data: one that
        # has not got that far sees the new state without being woken
        wait_until { monitored_pipe.thread.status == 'sleep' }
        interruption = self.interruption
        unwound = false
        allow(monitored_pipe.wake_writer).to receive(:write).and_wrap_original do |original, *args|
          next original.call(*args) if unwound

          unwound = true
          raise interruption
        end
        expect { monitored_pipe.close(timeout: 0) }.to raise_error(interruption)
      end

      after do
        held_write_end.close
        force_close(monitored_pipe, *closer)
      end

      let(:closer) { [Thread.new { monitored_pipe.close(timeout: 0) }] }

      it 'should have closed the pipe by the time the exception reached the caller' do
        expect(monitored_pipe).to have_attributes(state: :closed, truncated?: true)
        expect(described_class.open_instances).not_to have_key(monitored_pipe)
      end

      it 'should close the pipe when close is called again' do
        expect(closer.first.join(5)).to eq(closer.first)
        expect(monitored_pipe).to have_attributes(state: :closed, truncated?: true)
      end
    end

    context 'when the byte that wakes the monitoring thread cannot be written' do
      # What JRuby does when the thread in #close is killed during that write:
      # the write raises Errno::EBADF, though the thread holds interrupts back.
      # A copy of the write end is held open so the drain would wait.
      let(:held_write_end) { monitored_pipe.pipe_writer.dup }

      before do
        held_write_end
        # The monitoring thread must already be waiting for pipe data: one that
        # has not got that far sees the new state without being woken
        wait_until { monitored_pipe.thread.status == 'sleep' }
        allow(monitored_pipe.wake_writer).to receive(:write).and_raise(Errno::EBADF)
        # Only on JRuby is a failed write taken for this and not for a signal handler's error
        allow(monitored_pipe).to receive(:jruby?).and_return(true)
      end

      after do
        held_write_end.close
        force_close(monitored_pipe)
      end

      it 'should close the pipe without raising and without waiting for the drain' do
        started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        expect { monitored_pipe.close }.not_to raise_error
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at).to be < 2
        expect(monitored_pipe).to have_attributes(state: :closed, truncated?: true)
        expect(described_class.open_instances).not_to have_key(monitored_pipe)
      end

      context 'when closing the write end of the wake pipe raises too' do
        # JRuby 9.4 and 10.0 close the write end and then raise from #close
        before do
          allow(monitored_pipe.wake_writer).to receive(:close).and_wrap_original do |original|
            original.call
            raise Errno::EBADF
          end
        end

        it 'should close the pipe without raising' do
          expect { monitored_pipe.close }.not_to raise_error
          expect(monitored_pipe).to have_attributes(state: :closed, truncated?: true)
        end
      end

      context 'when reading the wake pipe raises in the monitoring thread' do
        before { allow(monitored_pipe.wake_reader).to receive(:read_nonblock).and_raise(IOError) }

        it 'should close the pipe without raising and without recording the error' do
          expect { monitored_pipe.close }.not_to raise_error
          expect(monitored_pipe).to have_attributes(state: :closed, truncated?: true, exception: nil)
        end
      end
    end

    # Only on JRuby can that write fail by itself. On any other engine an
    # IOError there was raised by a signal handler, and a stub that raises
    # once from the write stands in for the handler.
    context 'when a signal handler raises an IOError during the write that wakes the monitoring thread',
            unless: jruby? do
      let(:handler_error) { IOError.new('raised by a signal handler') }

      before do
        unwound = false
        allow(monitored_pipe.wake_writer).to receive(:write).and_wrap_original do |original, *args|
          next original.call(*args) if unwound

          unwound = true
          raise handler_error
        end
      end

      it 'should close the pipe and raise the error in the caller' do
        expect { monitored_pipe.close }.to raise_error(handler_error)
        expect(monitored_pipe.state).to eq(:closed)
        expect(described_class.open_instances).not_to have_key(monitored_pipe)
      end
    end

    it 'should eventually kill the thread' do
      monitored_pipe.close

      # Give the thread time to die (up to 1 second)
      thread_dead = false
      10.times do
        thread_dead = !monitored_pipe.thread.alive?
        break if thread_dead

        # :nocov: this code is not guaranteed to be run
        sleep(0.01)
        # :nocov:
      end

      expect(thread_dead).to eq(true)
    end

    it 'should set the state to closed' do
      monitored_pipe.close
      expect(monitored_pipe.state).to eq(:closed)
    end

    it 'should close both ends of the internal wake pipe' do
      # The monitoring thread closes the wake fds in its teardown and #close
      # joins that thread, so by the time #close returns no wake fd may leak.
      monitored_pipe.close
      expect(monitored_pipe.wake_reader.closed?).to eq(true)
      expect(monitored_pipe.wake_writer.closed?).to eq(true)
    end

    it 'should be ok to call two or more times' do
      monitored_pipe.close
      expect { monitored_pipe.close }.not_to raise_error
    end

    context 'when called again after it has closed the pipe' do
      before { allow(monitored_pipe.destination).to receive(:close).and_call_original }

      it 'should not close the destination a second time' do
        monitored_pipe.close
        monitored_pipe.close

        expect(monitored_pipe.destination).to have_received(:close).once
      end
    end

    # Thread#raise (which Timeout.timeout uses) and Thread#kill reach the
    # thread calling #close from another thread. A copy of the write end is
    # held open, as a descendant process would hold it, so the pipe can't reach
    # end-of-file and #close is waiting for the drain when it is interrupted.
    context 'when another thread interrupts the caller while #close is waiting for the drain' do
      let(:held_write_end) { monitored_pipe.pipe_writer.dup }
      let(:unwinding_error) { Class.new(StandardError) }

      before do
        allow(monitored_pipe.destination).to receive(:close).and_call_original
        held_write_end
      end

      after do
        held_write_end.close
        # Finishes a close that was left half done, so that a failure here does
        # not leave an open pipe for the examples that follow
        monitored_pipe.close
      end

      # Call #close in a thread of its own and interrupt that thread from this one
      #
      # The block is called with the closing thread once the pipe is closing,
      # so #close is waiting for the drain or about to.
      #
      # @yieldparam closer [Thread] the thread to interrupt
      # @return [Array(Thread, Float), Array(Thread, nil)] the closing thread,
      #   whose value is the error raised into it or :returned, and the seconds
      #   from the interrupt until it ended, or nil when it had not ended 5
      #   seconds later
      def interrupt_close
        closer = close_in_a_thread
        wait_until { monitored_pipe.state == :closing }
        interrupted_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        yield closer
        ended = closer.join(5)
        [closer, ended && (Process.clock_gettime(Process::CLOCK_MONOTONIC) - interrupted_at)]
      end

      # The pipe and the error class are read here, not in the thread: both
      # are memoized helpers, and reading one for the first time takes a lock
      # that this thread holds while it works out `outcome`. JRuby evaluates
      # the rescue clause when the thread is killed, and would wait for it.
      def close_in_a_thread
        pipe = monitored_pipe
        error_class = unwinding_error
        Thread.new do
          pipe.close.then { :returned }
        rescue error_class => e
          e
        end
      end

      # Everything #close owes its caller, however it ended
      shared_examples 'a pipe that was fully closed' do
        it 'should not wait for the drain' do
          expect(outcome.last).to be < 2
        end

        it 'should leave the pipe out of the open instances' do
          expect(described_class.open_instances).not_to have_key(monitored_pipe)
        end

        it 'should close the destination once' do
          expect(monitored_pipe.destination).to have_received(:close).once
        end

        it 'should leave the pipe closed and record that output was truncated' do
          expect(monitored_pipe).to have_attributes(state: :closed, truncated?: true)
        end

        it 'should end the monitoring thread' do
          expect(monitored_pipe.thread).not_to be_alive
        end

        it 'should close both ends of the pipe' do
          expect([monitored_pipe.pipe_reader, monitored_pipe.pipe_writer]).to all(be_closed)
        end
      end

      context 'when the other thread raises into the caller' do
        let(:outcome) { interrupt_close { |thread| thread.raise(unwinding_error) } }

        before { outcome }

        it 'should raise the exception in the caller' do
          expect(outcome.first.value).to be_an(unwinding_error)
        end

        it_behaves_like 'a pipe that was fully closed'
      end

      context 'when the other thread kills the caller' do
        let(:outcome) { interrupt_close(&:kill) }

        before { outcome }

        it 'should end the thread without returning from #close' do
          expect(outcome.first.value).to be_nil
        end

        it_behaves_like 'a pipe that was fully closed'
      end

      # The monitoring thread can't close the pipe while the destination is
      # inside a #write. Once the drain is abandoned, #close gives that write
      # ABANDONED_DRAIN_GRACE seconds, then lets the interrupt through and
      # leaves the pipe as it is.
      context 'when the destination is in a #write that does not return' do
        let(:destination) { blocking_destination }

        before do
          monitored_pipe.write('output')
          wait_until { destination.writing? }
        end

        after do
          destination.release
          # A #close called while the pipe is still closing would give up at once
          wait_until { monitored_pipe.state != :closing }
        end

        shared_examples 'a close that gave up waiting for the write' do
          it 'should let the interrupt through once the grace has passed' do
            grace = described_class::ABANDONED_DRAIN_GRACE

            expect(outcome.last).to be_between(grace * 0.9, grace + 2)
          end

          it 'should leave the pipe closing, in the open instances, and record that output was truncated' do
            expect(monitored_pipe).to have_attributes(state: :closing, truncated?: true)
            expect(described_class.open_instances).to have_key(monitored_pipe)
          end

          it 'should not close the destination' do
            expect(monitored_pipe.destination).not_to have_received(:close)
          end
        end

        context 'when the other thread raises into the caller' do
          let(:outcome) { interrupt_close { |thread| thread.raise(unwinding_error) } }

          before { outcome }

          it 'should raise the exception in the caller' do
            expect(outcome.first.value).to be_an(unwinding_error)
          end

          it_behaves_like 'a close that gave up waiting for the write'

          context 'when #close is called again after the write has returned' do
            before do
              destination.release
              wait_until { monitored_pipe.state == :closed }
              monitored_pipe.close
            end

            it 'should close the destination and take the pipe off the open instances' do
              expect(monitored_pipe.destination).to have_received(:close).once
              expect(described_class.open_instances).not_to have_key(monitored_pipe)
            end
          end

          context 'when #close is called again while the write still has not returned' do
            it 'should return at once and leave the pipe closing' do
              started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
              monitored_pipe.close

              expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at).to be < 0.5
              expect(monitored_pipe.state).to eq(:closing)
            end
          end
        end

        context 'when the other thread kills the caller' do
          let(:outcome) { interrupt_close(&:kill) }

          before { outcome }

          it 'should end the thread without returning from #close' do
            expect(outcome.first.value).to be_nil
          end

          it_behaves_like 'a close that gave up waiting for the write'
        end
      end
    end

    context 'when closing the pipe raises an exception in the monitoring thread' do
      let(:close_pipe_error) { Exception.new('close_pipe failed') }

      before do
        # Stub the class, not the instance: referencing `monitored_pipe` here
        # would start its monitoring thread and then modify the instance's
        # singleton class while that thread is calling #monitor_pipe in a tight
        # loop. JRuby can raise a transient NoMethodError from a method lookup
        # that races the singleton class modification, and the monitoring
        # thread records that error in #exception in place of the stubbed one.
        allow_any_instance_of(described_class).to receive(:close_pipe).and_raise(close_pipe_error)
      end

      it 'should still set the state to :closed and save the exception to #exception' do
        # Call #close from its own thread so that a regression fails via the
        # timeout below instead of hanging this example (and the whole suite)
        # forever.
        closer = Thread.new { monitored_pipe.close }
        expect(closer.join(10)).not_to be_nil, '#close did not return within 10 seconds'

        expect(monitored_pipe.exception).to be(close_pipe_error)
        expect(monitored_pipe.state).to eq(:closed)
      ensure
        # Leave no open pipe behind no matter which expectation above failed. The
        # stubbed #close_pipe never closes the pipe's file descriptors, so this
        # also keeps them from leaking into the examples that follow.
        force_close(monitored_pipe, closer)
      end
    end

    context 'when the monitor loop raises an exception that did not come from the destination' do
      let(:monitor_error) { Exception.new('monitor loop failed') }

      before do
        # Stub the class, not the instance, for the same reason as the
        # "closing the pipe raises" context above: stubbing the live instance
        # races the monitoring thread's calls to #monitor_pipe on JRuby.
        allow_any_instance_of(described_class).to receive(:monitor_pipe).and_raise(monitor_error)
      end

      it 'should not raise the exception from #close but save it to #exception' do
        # Wait for the monitoring thread to hit the stubbed error and terminate
        # before closing. Without this the example races the monitor loop's
        # state check: if #close set the state to :closing first, the loop
        # would exit without ever raising and there would be no exception to
        # record.
        wait_until { !monitored_pipe.thread.alive? }
        expect(monitored_pipe.thread.alive?).to eq(false), 'the monitoring thread did not terminate'

        expect { monitored_pipe.close }.not_to raise_error
        expect(monitored_pipe.exception).to be(monitor_error)
        expect(monitored_pipe.state).to eq(:closed)
      ensure
        # Leave no open pipe behind no matter which expectation above failed. The
        # suite asserts after every example that no MonitoredPipe is still open, so
        # a pipe leaked here fails this example and every example that follows it.
        force_close(monitored_pipe)
      end
    end

    context 'when a file descriptor outside this pipe holds the write end open' do
      # A subprocess descendant that survives its parent inherits the pipe's
      # write fd. `IO#dup` stands in for that inherited fd: after #close closes
      # this pipe's own write end, the duplicate keeps the pipe from ever
      # reaching EOF, exactly like an orphaned grandchild process would.
      it 'should return within the close timeout and record that output was truncated' do
        stub_const('ProcessExecuter::MonitoredPipe::DEFAULT_CLOSE_TIMEOUT', 0.25)

        monitored_pipe.write('output before close')
        inherited_writer = monitored_pipe.to_io.dup

        # Call #close from its own thread so that a regression fails via the
        # timeout below instead of hanging this example (and the whole suite)
        # forever.
        closer = Thread.new { monitored_pipe.close }
        closed_within_bound = !closer.join(3).nil?

        # Release the write end so the pipe can finish closing and the example
        # can clean up even when #close blocked past its deadline.
        inherited_writer.close
        closer.join

        expect(closed_within_bound).to eq(true), '#close did not return within its close timeout ' \
                                                 'while another file descriptor held the write end of the pipe open'
        expect(monitored_pipe.truncated?).to eq(true)
        expect(monitored_pipe.state).to eq(:closed)
        expect(output_writer.string).to eq('output before close')
      end
    end

    context 'when data arrives while #close is waiting on a held-open write fd' do
      it 'should write the late-arriving data to the destination and not truncate' do
        inherited_writer = monitored_pipe.to_io.dup

        closer = Thread.new { monitored_pipe.close(timeout: 5) }
        # Give #close time to change the state to :closing so that only the
        # drain loop (not the main monitor loop) can read what is written next
        sleep(0.1)

        inherited_writer.write('late data')
        inherited_writer.close

        expect(closer.join(10)).not_to be_nil, '#close did not return'
        expect(output_writer.string).to eq('late data')
        expect(monitored_pipe.truncated?).to eq(false)
      end
    end

    context 'when called with timeout: nil' do
      it 'should drain the pipe without a deadline and close normally' do
        monitored_pipe.write('Hello World')
        monitored_pipe.close(timeout: nil)

        expect(output_writer.string).to eq('Hello World')
        expect(monitored_pipe.truncated?).to eq(false)
        expect(monitored_pipe.state).to eq(:closed)
      end
    end

    context 'when called with timeout: 0 and the pipe has nothing left to drain' do
      # Run#close_pipes passes 0 to later pipes once its shared deadline is
      # spent, so an already-expired deadline with nothing left in the pipe
      # must close normally, not report truncation
      it 'should close normally without recording truncation' do
        monitored_pipe.write('Hello World')
        # Wait for the monitoring thread to consume the data so the pipe is at
        # EOF (not holding unread data) when #close runs its drain
        wait_until { output_writer.string == 'Hello World' }

        monitored_pipe.close(timeout: 0)

        expect(monitored_pipe.truncated?).to eq(false)
        expect(output_writer.string).to eq('Hello World')
        expect(monitored_pipe.state).to eq(:closed)
      end
    end

    context 'when an async exception is delivered while joining the monitoring thread' do
      it 'should re-raise the exception from #close and not save it to #exception' do
        # The monitoring thread records its own exceptions before terminating,
        # so an exception raised by the Thread#join in #close is directed at the
        # calling thread. It must not be mistaken for a destination error: an
        # Interrupt from Ctrl-C must still stop the program.
        raise_once_from_the_join(Interrupt)

        expect { monitored_pipe.close }.to raise_error(Interrupt)
        expect(monitored_pipe.exception).to be_nil
      ensure
        # Leave no open pipe behind if #close raised before untracking the
        # instance: without this the suite's assert_no_open_instances hook
        # would fail this example and every example that follows it.
        force_close(monitored_pipe)
      end

      it 'should finish the close before the exception reaches the caller' do
        # What a signal handler that raises does when it lands in the join
        raise_once_from_the_join(Interrupt)

        expect { monitored_pipe.close }.to raise_error(Interrupt)
        expect(described_class.open_instances).not_to have_key(monitored_pipe)
      ensure
        force_close(monitored_pipe)
      end

      # Make the first Thread#join on the monitoring thread raise, and later ones join
      def raise_once_from_the_join(error_class)
        raised = false
        allow(monitored_pipe.thread).to receive(:join).and_wrap_original do |original, *args|
          next original.call(*args) if raised

          raised = true
          raise error_class
        end
      end
    end

    # A signal handler that raises runs on the calling thread at any point. A
    # stub that raises once from the wake write stands in for one, as above.
    context 'when the close is unwound while the destination is in a #write that does not return' do
      let(:destination) { blocking_destination }

      before do
        monitored_pipe.write('output')
        wait_until { destination.writing? }
        unwound = false
        allow(monitored_pipe.wake_writer).to receive(:write).and_wrap_original do |original, *args|
          next original.call(*args) if unwound

          unwound = true
          raise Interrupt
        end
      end

      after do
        destination.release
        wait_until { monitored_pipe.state != :closing }
        monitored_pipe.close
      end

      it 'should let the exception through once the grace has passed, and leave the pipe closing' do
        grace = described_class::ABANDONED_DRAIN_GRACE
        started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)

        expect { monitored_pipe.close }.to raise_error(Interrupt)
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at).to be_between(grace * 0.9, grace + 2)
        expect(monitored_pipe).to have_attributes(state: :closing, truncated?: true)
        expect(described_class.open_instances).to have_key(monitored_pipe)
      end
    end

    context 'when a step of the close fails every time it is run' do
      before { allow(monitored_pipe.thread).to receive(:join).and_raise(Interrupt) }

      after { force_close(monitored_pipe) }

      it 'should stop running the steps again and raise the error' do
        expect { monitored_pipe.close }.to raise_error(Interrupt)
        expect(monitored_pipe.thread).to have_received(:join).exactly(described_class::MAX_CLOSE_RERUNS + 1).times
      end
    end

    context 'when the destination is closed' do
      it "should call the destination's #close on the monitoring thread" do
        closed_on = nil
        allow(monitored_pipe.destination).to receive(:close) { closed_on = Thread.current }
        monitored_pipe.close

        expect(closed_on).to eq(monitored_pipe.thread)
      end
    end

    # It is raised in the monitoring thread, where a signal handler never runs,
    # so it can't be taken for an exception aimed at the caller of #close
    context "when the destination's #close raises an exception that is not a StandardError" do
      let(:close_exception) { Interrupt.new('close interrupted') }

      before { allow(monitored_pipe.destination).to receive(:close).and_raise(close_exception) }

      it 'should close the pipe without raising and save the exception to #exception' do
        expect { monitored_pipe.close }.not_to raise_error
        expect(monitored_pipe).to have_attributes(state: :closed, exception: close_exception)
        expect(monitored_pipe.destination).to have_received(:close).once
        expect(described_class.open_instances).not_to have_key(monitored_pipe)
      end
    end

    context "when the destination's #close does not return" do
      let(:blocked_close) { Queue.new }
      let(:close_started) { [] }
      let(:unwinding_error) { Class.new(StandardError) }

      # A thread that calls #close, whose value is the error raised into it or :returned
      let(:closer) do
        pipe = monitored_pipe
        error_class = unwinding_error
        Thread.new do
          pipe.close.then { :returned }
        rescue error_class => e
          e
        end
      end

      before do
        queue = blocked_close
        started = close_started
        allow(monitored_pipe.destination).to receive(:close) do
          started << true
          queue.pop
        end
        closer
        wait_until { close_started.any? }
      end

      after do
        blocked_close.close
        closer.join(5)
        # A #close called while the pipe is still closing would give up at once
        wait_until { monitored_pipe.state != :closing }
        monitored_pipe.close
      end

      context 'when another thread raises into the caller' do
        it 'should let the exception through once the grace has passed and leave the pipe closing' do
          closer.raise(unwinding_error)

          expect(closer.join(described_class::ABANDONED_DRAIN_GRACE + 2)&.value).to be_an(unwinding_error)
          expect(monitored_pipe).to have_attributes(state: :closing, truncated?: false)
          expect(described_class.open_instances).to have_key(monitored_pipe)
        end
      end

      context 'when another thread kills the caller' do
        it 'should end the thread once the grace has passed' do
          closer.kill

          expect(closer.join(described_class::ABANDONED_DRAIN_GRACE + 2)).to eq(closer)
          expect(closer.value).to be_nil
        end
      end
    end

    context "when the destination's #close limits itself with Timeout.timeout" do
      let(:blocked_close) { Queue.new }

      # A thread that calls #close, whose value is the error #close raised or :returned
      let(:closer) do
        pipe = monitored_pipe
        Thread.new do
          pipe.close.then { :returned }
        rescue Timeout::Error => e
          e
        end
      end

      before do
        queue = blocked_close
        allow(monitored_pipe.destination).to receive(:close) { Timeout.timeout(0.1) { queue.pop } }
      end

      after do
        blocked_close.close
        closer.join(5)
      end

      it 'should raise the Timeout::Error from #close' do
        expect(closer.join(2)&.value).to be_a(Timeout::Error)
        expect(monitored_pipe.destination_close_error).to be_a(Timeout::Error)
        expect(described_class.open_instances).not_to have_key(monitored_pipe)
      end
    end

    context "when the destination's #close raises an error" do
      let(:destination_close_error) { IOError.new('close failed') }

      before { allow(monitored_pipe.destination).to receive(:close).and_raise(destination_close_error) }

      it 'should raise the error, record it, and not close the destination again' do
        expect { monitored_pipe.close }.to raise_error(destination_close_error)
        expect { monitored_pipe.close }.not_to raise_error
        expect(monitored_pipe.destination_close_error).to equal(destination_close_error)
        expect(monitored_pipe.destination).to have_received(:close).once
        expect(described_class.open_instances).not_to have_key(monitored_pipe)
      end
    end

    # Taking a lock raises ThreadError in a signal handler, every time
    context 'when called from a signal handler', if: mri? && !windows? do
      after { monitored_pipe.close }

      it 'should raise the ThreadError' do
        raised = nil
        previous_handler = trap('USR1') do
          monitored_pipe.close
        rescue Exception => e # rubocop:disable Lint/RescueException
          raised = e
        end
        Process.kill('USR1', Process.pid)
        wait_until { raised }

        expect(raised).to be_a(ThreadError)
      ensure
        trap('USR1', previous_handler)
      end
    end
  end

  describe '#close_without_draining' do
    # A copy of the write end is held open, so a #close would wait for the drain
    let(:held_write_end) { monitored_pipe.pipe_writer.dup }

    before { held_write_end }

    after do
      held_write_end.close
      monitored_pipe.close
    end

    it 'should close the pipe without waiting for the drain' do
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      monitored_pipe.close_without_draining

      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at).to be < 2
      expect(monitored_pipe).to have_attributes(state: :closed, truncated?: true)
      expect(described_class.open_instances).not_to have_key(monitored_pipe)
    end
  end

  describe '#destination_close_error' do
    context "when the destination's #close has not raised" do
      it 'is expected to be nil' do
        monitored_pipe.close
        expect(monitored_pipe.destination_close_error).to be_nil
      end
    end
  end

  describe '#destination_failed?' do
    subject { monitored_pipe.destination_failed? }

    after { monitored_pipe.close }

    context 'when the destination has taken every write' do
      before do
        monitored_pipe.write('Hello World')
        wait_until { output_writer.string == 'Hello World' }
      end

      it { is_expected.to eq(false) }
    end

    context 'when the destination raised on a write' do
      let(:destination) do
        Object.new.tap { |unwritable| def unwritable.write(_data) = raise(EOFError, 'write failed') }
      end

      before do
        begin
          monitored_pipe.write('Hello World')
        rescue IOError
          # The monitoring thread hit the destination error and closed the pipe
          # while the write was still in progress; a documented #write outcome.
        end
        wait_until { monitored_pipe.exception }
      end

      it { is_expected.to eq(true) }
    end

    context 'when the monitoring thread reads end-of-file because the write end went away' do
      let(:null_device) { File.open(File::NULL, 'wb') }

      before do
        monitored_pipe.pipe_writer.reopen(null_device)
        wait_until { monitored_pipe.exception }
      end

      after { null_device.close }

      it 'is expected to record the EOFError without counting it against the destination' do
        expect(monitored_pipe.exception).to be_a(EOFError)
        expect(monitored_pipe.destination_failed?).to eq(false)
      end
    end
  end

  describe '#to_io' do
    subject { monitored_pipe.to_io }
    after { monitored_pipe.close }
    it 'should return the pipe writer' do
      expect(subject).to eq(monitored_pipe.pipe_writer)
    end
  end

  describe '#fileno' do
    subject { monitored_pipe.fileno }
    after { monitored_pipe.close }
    it 'should return the file descriptor for the pipe writer' do
      expect(subject).to eq(monitored_pipe.pipe_writer.fileno)
    end
  end

  describe '#write' do
    it 'should write to the destination' do
      monitored_pipe.write('hello')
      monitored_pipe.write(' ')
      monitored_pipe.write('world')
      monitored_pipe.close
      expect(output_writer.string).to eq('hello world')
    end

    context 'with a file descriptor to an open file' do
      it 'should write to the file descriptor' do
        Dir.mktmpdir do |dir|
          path = File.join(dir, 'output.txt')
          File.open(path, 'w') do |file|
            pid = Process.spawn('echo hello', out: file.fileno)
            Process.wait(pid)
          end

          expect(File.read(path)).to eq("hello\n")
        end
      end
    end

    context 'with a file descriptor to an open file' do
      let(:destination) { @file.fileno }

      it 'should write to the file descriptor' do
        Dir.mktmpdir do |dir|
          path = File.join(dir, 'output.txt')
          @file = File.open(path, 'w')
          monitored_pipe.write('hello')
          monitored_pipe.write(' ')
          monitored_pipe.write('world')
          sleep 0.5
          monitored_pipe.close
          @file.close
          expect(File.read(path)).to eq('hello world')
        end
      end
    end

    context 'with :out' do
      let(:destination) { :out }

      it 'should write to STDOUT' do
        expect do
          monitored_pipe.write("hello world\n")
          sleep 0.01
          monitored_pipe.close
        end.to output("hello world\n").to_stdout
      end
    end

    context 'with 1' do
      let(:destination) { 1 }

      it 'should write to STDOUT' do
        expect do
          monitored_pipe.write("hello world\n")
          sleep 0.01
          monitored_pipe.close
        end.to output("hello world\n").to_stdout
      end
    end

    context 'with :err' do
      let(:destination) { :err }

      it 'should write to STDERR' do
        expect do
          monitored_pipe.write("hello world\n")
          sleep 0.01
          monitored_pipe.close
        end.to output("hello world\n").to_stderr
      end
    end

    context 'with 2' do
      let(:destination) { 2 }

      it 'should write to STDERR' do
        expect do
          monitored_pipe.write("hello world\n")
          sleep 0.01
          monitored_pipe.close
        end.to output("hello world\n").to_stderr
      end
    end

    context 'when there is time between the writes to the pipe' do
      it 'should write to the writer' do
        monitored_pipe.write('hello')
        sleep 0.01
        monitored_pipe.write(' ')
        sleep 0.01
        monitored_pipe.write('world')
        sleep 0.01
        monitored_pipe.close
        expect(output_writer.string).to eq('hello world')
      end
    end

    context 'when there is a delay before the first write to the pipe' do
      it 'should write to the writer' do
        sleep 0.1
        monitored_pipe.write('hello')
        monitored_pipe.write(' ')
        monitored_pipe.write('world')
        sleep 0.01
        monitored_pipe.close
        expect(output_writer.string).to eq('hello world')
      end
    end

    context 'when there is a delay after the last write to the pipe' do
      it 'should write to the writer' do
        monitored_pipe.write('hello')
        monitored_pipe.write(' ')
        monitored_pipe.write('world')
        sleep 0.1
        monitored_pipe.close
        expect(output_writer.string).to eq('hello world')
      end
    end

    context 'with a large amount of data' do
      it 'should write all the data to the writer' do
        data = 'h' * 50_000_000
        monitored_pipe.write(data)
        monitored_pipe.close
        expect(output_writer.string.size).to eq(data.size)
      end
    end

    context 'when the destination raises an error while the pipe buffer is full' do
      let(:output_writer) { double('output') }

      # Much larger than the OS pipe buffer (~64KB) so that the write to the pipe
      # blocks partway through while the destination is raising on an earlier chunk.
      let(:data) { 'x' * 10_000_000 }

      before { allow(output_writer).to receive(:write).and_raise(RuntimeError, 'destination failed') }

      it 'should not deadlock the writing thread and the monitoring thread' do
        # The thread returns whatever #write does: the error it raised, or the
        # number of bytes written if it unexpectedly ran to completion.
        writer = Thread.new do
          monitored_pipe.write(data)
        rescue StandardError => e
          e
        end

        # Do not call writer.value before this expectation: it waits on the thread,
        # which never finishes if the deadlock has come back.
        expect(writer.join(10)).not_to be_nil, '#write deadlocked with the monitoring thread'

        # The monitoring thread closes the pipe when the destination raises, so the
        # write that is still in progress fails. #write reports that as an IOError
        # on every engine; the message is engine-specific, so only the class is
        # asserted here.
        expect(writer.value).to be_a(IOError)

        monitored_pipe.close
        expect(monitored_pipe.state).to eq(:closed)
        expect(monitored_pipe.exception).to be_a(RuntimeError)
      ensure
        # Leave no open pipe behind no matter which expectation above failed. The
        # suite asserts after every example that no MonitoredPipe is still open, so
        # a pipe leaked here fails this example and every example that follows it.
        #
        # This runs unconditionally. The state is not a safe signal that cleanup
        # already happened: the monitoring thread sets the state to :closed on its
        # own when the destination raises, but only #close untracks the instance.
        force_close(monitored_pipe, writer)
      end
    end

    context 'when a writer raises an exception' do
      let(:output_writer) { double('output') }

      # Much larger than the OS pipe buffer (~64KB) so that the write to the pipe
      # is guaranteed to still be blocked when the monitoring thread reads the
      # first chunk, hits the destination error, and closes the pipe.
      let(:data) { 'x' * 10_000_000 }

      before do
        expect(output_writer).to receive(:write).and_raise(
          Encoding::UndefinedConversionError, 'UTF-8 conversion error'
        )
      end
      let(:destination) { output_writer }

      it 'should eventually kill the monitoring thread' do
        begin
          monitored_pipe.write(data)
        rescue IOError
          # The monitoring thread hit the destination error and closed the pipe
          # while the write was still in progress; a documented #write outcome.
        end
        sleep(0.01)
        monitored_pipe.close
        expect(monitored_pipe.thread.alive?).to eq(false)
      ensure
        # Leave no open pipe behind no matter which expectation above failed. The
        # monitoring thread sets the state to :closed on its own when the
        # destination raises, but only #close untracks the instance, so a failure
        # before #close would otherwise cascade into every following example.
        force_close(monitored_pipe)
      end

      it 'should eventually set the state to :closed' do
        begin
          monitored_pipe.write(data)
        rescue IOError
          # The monitoring thread hit the destination error and closed the pipe
          # while the write was still in progress; a documented #write outcome.
        end
        sleep(0.01)
        monitored_pipe.close
        expect(monitored_pipe.state).to eq(:closed)
      ensure
        # Leave no open pipe behind no matter which expectation above failed. The
        # monitoring thread sets the state to :closed on its own when the
        # destination raises, but only #close untracks the instance, so a failure
        # before #close would otherwise cascade into every following example.
        force_close(monitored_pipe)
      end

      it 'should eventually save the exception raised to #exception' do
        begin
          monitored_pipe.write(data)
        rescue IOError
          # The monitoring thread hit the destination error and closed the pipe
          # while the write was still in progress; a documented #write outcome.
        end
        sleep(0.01)
        monitored_pipe.close
        expect(monitored_pipe.exception).to be_a(Encoding::UndefinedConversionError)
        expect(monitored_pipe.exception.message).to eq('UTF-8 conversion error')
      ensure
        # Leave no open pipe behind no matter which expectation above failed. The
        # monitoring thread sets the state to :closed on its own when the
        # destination raises, but only #close untracks the instance, so a failure
        # before #close would otherwise cascade into every following example.
        force_close(monitored_pipe)
      end

      it 'should close both ends of the internal wake pipe' do
        # The monitoring thread shuts down on its own when the destination
        # raises -- without #close ever writing a wake byte -- and its teardown
        # must still close the wake fds.
        begin
          monitored_pipe.write(data)
        rescue IOError
          # The monitoring thread hit the destination error and closed the pipe
          # while the write was still in progress; a documented #write outcome.
        end
        sleep(0.01)
        monitored_pipe.close
        expect(monitored_pipe.wake_reader.closed?).to eq(true)
        expect(monitored_pipe.wake_writer.closed?).to eq(true)
      ensure
        # Leave no open pipe behind no matter which expectation above failed. The
        # monitoring thread sets the state to :closed on its own when the
        # destination raises, but only #close untracks the instance, so a failure
        # before #close would otherwise cascade into every following example.
        force_close(monitored_pipe)
      end

      it 'should raise an exception if #write is called after the pipe is closed' do
        begin
          monitored_pipe.write(data)
        rescue IOError
          # The monitoring thread hit the destination error and closed the pipe
          # while the write was still in progress; a documented #write outcome.
        end
        sleep(0.01)
        monitored_pipe.close
        expect { monitored_pipe.write('world') }.to raise_error(IOError, 'closed stream')
      ensure
        # Leave no open pipe behind no matter which expectation above failed. The
        # monitoring thread sets the state to :closed on its own when the
        # destination raises, but only #close untracks the instance, so a failure
        # before #close would otherwise cascade into every following example.
        force_close(monitored_pipe)
      end
    end

    context 'when a writer raises an exception that is not a StandardError' do
      # Reproduces issue #170: an Exception outside the StandardError hierarchy
      # must be recorded in #exception and shut the pipe down the same way a
      # StandardError does, instead of killing the monitoring thread and leaving
      # #close hung (data still buffered) or re-raising raw from Thread#join
      # (no data buffered).
      let(:destination_error) { Exception.new('fatal destination error') }

      # Signals when the destination's #write has been reached so the examples
      # synchronize on real progress instead of sleeping.
      let(:write_reached) { Queue.new }

      # Blocks the destination inside #write until the example pushes a token,
      # so the example controls exactly when the destination raises.
      let(:write_released) { Queue.new }

      let(:output_writer) do
        reached = write_reached
        released = write_released
        error = destination_error
        Class.new do
          define_method(:write) do |_data|
            reached.push(:write_reached)
            released.pop
            raise error
          end
        end.new
      end

      context 'while data is still buffered in the pipe' do
        # Much larger than the OS pipe buffer (~64KB) so that the write to the
        # pipe is still blocked (and the pipe buffer is full again) when the
        # destination raises.
        let(:data) { 'x' * 10_000_000 }

        it 'should return from #close with the exception saved to #exception' do
          writer = Thread.new do
            monitored_pipe.write(data)
          rescue IOError
            # The monitoring thread hit the destination error and closed the pipe
            # while the write was still in progress; a documented #write outcome.
          end

          # Wait (with a deadline, so a regression that keeps the monitor loop
          # from draining the pipe fails fast instead of blocking on the queue
          # forever) until the monitoring thread is blocked inside the
          # destination's #write
          wait_until { !write_reached.empty? }
          expect(write_reached.empty?).to eq(false), "the destination's #write was never reached"
          write_reached.pop

          # Wait until the writing thread has refilled the pipe buffer and is
          # blocked mid-write again, so data is guaranteed to still be buffered
          # in the pipe when the destination raises.
          wait_until { !writer.alive? || writer.status == 'sleep' }
          expect(writer.status).to eq('sleep'), 'the writing thread did not block writing to the pipe'

          # Let the destination raise inside the monitoring thread
          write_released.push(:write_released)

          # Call #close from its own thread so that a regression fails via the
          # timeout below instead of hanging this example (and the whole suite)
          # forever.
          closer = Thread.new { monitored_pipe.close }
          expect(closer.join(10)).not_to be_nil, '#close did not return within 10 seconds'

          expect(monitored_pipe.exception).to be(destination_error)
          expect(monitored_pipe.state).to eq(:closed)
        ensure
          # Leave no open pipe behind no matter which expectation above failed. The
          # suite asserts after every example that no MonitoredPipe is still open, so
          # a pipe leaked here fails this example and every example that follows it.
          force_close(monitored_pipe, writer, closer)
        end
      end

      context 'when no data remains buffered in the pipe' do
        it 'should not raise the exception from #close but save it to #exception' do
          monitored_pipe.write('hello')

          # Wait (with a deadline, so a regression that keeps the monitor loop
          # from draining the pipe fails fast instead of blocking on the queue
          # forever) until the monitoring thread is blocked inside the
          # destination's #write; all of the data written to the pipe is
          # already in the chunk being written
          wait_until { !write_reached.empty? }
          expect(write_reached.empty?).to eq(false), "the destination's #write was never reached"
          write_reached.pop

          # Let the destination raise inside the monitoring thread
          write_released.push(:write_released)

          # Wait for the monitoring thread to finish on its own so that #close is
          # exercised after the thread has already terminated with the
          # destination error.
          wait_until { !monitored_pipe.thread.alive? }
          expect(monitored_pipe.thread.alive?).to eq(false), 'the monitoring thread did not terminate'

          expect { monitored_pipe.close }.not_to raise_error
          expect(monitored_pipe.exception).to be(destination_error)
          expect(monitored_pipe.state).to eq(:closed)
        ensure
          # Leave no open pipe behind no matter which expectation above failed. The
          # suite asserts after every example that no MonitoredPipe is still open, so
          # a pipe leaked here fails this example and every example that follows it.
          force_close(monitored_pipe)
        end
      end
    end

    context 'after the pipe is closed' do
      it 'should raise an exception' do
        monitored_pipe.close
        expect { monitored_pipe.write('hello') }.to raise_error(IOError, 'closed stream')
      end
    end
  end

  describe 'encoding of output' do
    let(:output_writer) do
      Class.new do
        def initialize
          @data = []
        end

        attr_reader :data

        def write(new_data)
          @data << new_data
        end
      end.new
    end

    it 'should write data with BINARY encoding' do
      monitored_pipe.write('違いを生み出すサンプルテキスト'.encode(Encoding::UTF_8))
      sleep(0.01)
      monitored_pipe.close
      expect(output_writer.data.size).to eq(1)
      expect(output_writer.data).to all(satisfy { |d| d.encoding == Encoding::BINARY })
    end
  end
end
