# The ProcessExecuter Gem

[![Gem Version](https://badge.fury.io/rb/process_executer.svg)](https://badge.fury.io/rb/process_executer)
[![Documentation](https://img.shields.io/badge/Documentation-Latest-green)](https://rubydoc.info/gems/process_executer/)
[![Change Log](https://img.shields.io/badge/CHANGELOG-Latest-green)](https://rubydoc.info/gems/process_executer/file/CHANGELOG.md)
[![Build Status](https://github.com/main-branch/process_executer/actions/workflows/continuous-integration.yml/badge.svg)](https://github.com/main-branch/process_executer/actions/workflows/continuous-integration.yml)
[![Conventional
Commits](https://img.shields.io/badge/Conventional%20Commits-1.0.0-%23FE5196?logo=conventionalcommits&logoColor=white)](https://conventionalcommits.org)
[![Slack](https://img.shields.io/badge/slack-main--branch/process__executer-yellow.svg?logo=slack)](https://main-branch.slack.com/archives/C07NG2BPG8Y)

ProcessExecuter provides an enhanced API for executing commands in subprocesses,
extending Ruby's built-in `Process.spawn` functionality.

It has additional features like capturing output, handling timeouts, streaming output
to multiple destinations, and providing detailed result information.

This README documents the HEAD version of process_executer which may contain
unreleased information. To see the README for the version you are using, consult
RubyGems.org. Go to the [process_executer page in
RubyGems.org](https://rubygems.org/gems/process_executer), select your version, and
then click the "Documentation" link.

## Table of contents

- [Table of contents](#table-of-contents)
- [Usage](#usage)
  - [Key methods](#key-methods)
  - [Failure behavior](#failure-behavior)
    - [What a failed spawn still changes on Windows MRI](#what-a-failed-spawn-still-changes-on-windows-mri)
  - [ProcessExecuter::MonitoredPipe](#processexecutermonitoredpipe)
  - [Redirecting stdin](#redirecting-stdin)
  - [Encoding](#encoding)
    - [Encoding summary](#encoding-summary)
    - [Encoding details](#encoding-details)
- [Ruby version support policy](#ruby-version-support-policy)
- [Breaking Changes](#breaking-changes)
  - [2.x](#2x)
    - [`ProcessExecuter.spawn`](#processexecuterspawn)
    - [`ProcessExecuter.run`](#processexecuterrun)
    - [`ProcessExecuter::Result`](#processexecuterresult)
    - [Other](#other)
  - [3.x](#3x)
    - [`ProcessExecuter.run`](#processexecuterrun-1)
  - [4.x](#4x)
    - [`ProcessExecuter.spawn_and_wait`](#processexecuterspawn_and_wait)
    - [`ProcessExecuter::Result`](#processexecuterresult-1)
    - [`ProcessExecuter.spawn_and_wait_with_options`](#processexecuterspawn_and_wait_with_options)
    - [`ProcessExecuter.run_with_options`](#processexecuterrun_with_options)
    - [Other](#other-1)
- [Installation](#installation)
- [Contributing](#contributing)
  - [Reporting Issues](#reporting-issues)
  - [Developing](#developing)
  - [Commit message guidelines](#commit-message-guidelines)
  - [Pull request guidelines](#pull-request-guidelines)
  - [Releasing](#releasing)
- [License](#license)

## Usage

[Full YARD documentation](https://rubydoc.info/gems/process_executer/) for this gem
is hosted on RubyGems.org. Read below for an overview and several examples.

### Key methods

ℹ️ See [the ProcessExecuter module
  documentation](https://rubydoc.info/gems/process_executer/ProcessExecuter) for
  more details and examples of using the methods described here.

The `ProcessExecuter` module provides extended versions of
[Process.spawn](https://docs.ruby-lang.org/en/3.4/Process.html#method-c-spawn) that
block while the command is executing. These methods provide enhanced features such as
timeout handling, more flexible redirection options, logging, error raising, and
output capturing.

The interface of these methods is the same as the standard library
[Process.spawn](https://docs.ruby-lang.org/en/3.4/Process.html#method-c-spawn)
method but with additional options.

These methods are:

| Method | Description |
| --- | --- |
| `ProcessExecuter.spawn_with_timeout` | Extends [Process.spawn](https://docs.ruby-lang.org/en/3.4/Process.html#method-c-spawn) to run a command and wait (with timeout) for it to finish |
| `ProcessExecuter.run` | Extends `spawn_with_timeout` with more flexible redirection and other options. |
| `ProcessExecuter.run_with_capture` | Extends `run` with capture of stdout and stderr |

See the `ProcessExecuter::Error` class for the error architecture for this module.

### Failure behavior

For the same caller options, a failure through `ProcessExecuter` must leave the
caller's process no worse off than the same failure through `Process.spawn`. This is a
minimum guarantee: `ProcessExecuter` may leave the caller's process better off.

`ProcessExecuter.run_with_capture` always attaches its own pipes to the command's
standard output and standard error. `ProcessExecuter.run` does so for each of `out:`
and `err:` the caller passes, unless the destination is `:close` or a `[:child, fd]`
redirection. If spawning fails, the caller's standard output and standard error are
left as they were before the call, and are not left pointing at those internal pipes.
The known exceptions, which arise only on Windows MRI, are recorded in the comment on
[`StandardStreamGuard`](https://github.com/main-branch/process_executer/blob/main/lib/process_executer/commands/standard_stream_guard.rb).

A call that another thread cuts short, with `Thread#raise` (which `Timeout.timeout`
uses) or `Thread#kill`, still closes those internal pipes before the exception or the
kill reaches the caller. So does a call cut short by a signal handler that raises or
throws. Neither waits for output that has not arrived yet.

Two limits apply to a call that is cut short:

- A pipe whose destination is inside a `#write`, or is being closed, gets 1 second
  (`MonitoredPipe::ABANDONED_DRAIN_GRACE`) for that call to return. If the call has
  not returned by then, the pipe is left open and the exception, kill or signal goes
  on to the caller.
- A mask the caller set with `Thread.handle_interrupt` does not apply inside the call.
  An exception or kill the caller deferred is delivered during the spawn or the wait,
  and one that arrives while the pipes are closed ends the drain
  ([#258](https://github.com/main-branch/process_executer/issues/258)). To keep the
  mask, make the call in a new thread and join that thread.

Issue [#204](https://github.com/main-branch/process_executer/issues/204) is the first
application of this guarantee and records the fix, its test results, and Windows details.

#### What a failed spawn still changes on Windows MRI

On Windows MRI before Ruby 3.4.13 and 4.0.10, a spawn that fails while Ruby is applying
its options can leave three more things changed in the caller's process. They stay
changed until the process exits, and `ProcessExecuter::SpawnError` does not report
them:

- **Environment variables.** Each variable the call passed stays set, and one passed as
  `nil` stays deleted. With `unsetenv_others: true`, every variable the call did not
  pass is gone, including `PATH`. Later subprocesses inherit the change.
- **Umask.** The mask from `umask:` stays in place, so a file created afterward can be
  read-only.
- **Standard input.** Descriptor 0 stays pointed at the `in:` target, and the input the
  caller had not yet read is lost.

This is [Ruby Bug #22540](https://bugs.ruby-lang.org/issues/22540). The same failure
through `Process.spawn` leaves the same changes, so `ProcessExecuter` meets the
guarantee above and does not undo them.

`ProcessExecuter` reports a `chdir:` that does not exist, or that is not a directory,
before calling `Process.spawn`, so that failure changes nothing. These failures still
reach `Process.spawn`:

- a `chdir:` the process may not enter
- a redirection that names a descriptor that is not open, such as `out: 99`, which
  leaves the environment variables and the umask changed and standard input as it was
- a `chdir:` removed between the check and the spawn
- a `chdir:` that does not exist while another thread is inside a `Dir.chdir` block

Ruby 3.4.13 and 4.0.10 undo all three changes when the spawn fails. No release of Ruby
3.1, 3.2, or 3.3 does. If you pass env variables, `umask:`, or `in:` on Windows with an
earlier Ruby, treat a `ProcessExecuter::SpawnError` as a reason to exit the process or
to check and restore that state yourself. Issue
[#216](https://github.com/main-branch/process_executer/issues/216) tracks the fix
through Ruby's releases and has the test results.

### ProcessExecuter::MonitoredPipe

ℹ️ See [the ProcessExecuter::MonitoredPipe class
  documentation](https://rubydoc.info/gems/process_executer/ProcessExecuter/MonitoredPipe)
  for more details and examples of using this class.

`ProcessExecuter::MonitoredPipe` was created to expand the output redirection options
for `Process.spawn` and methods derived from it within the `ProcessExecuter` module.

This class's initializer accepts any compatible redirection destination supported by
`Process.spawn` (this is the `value` part of the file redirection option described in
[the File Redirection section of
`Process.spawn`](https://docs.ruby-lang.org/en/3.4/Process.html#module-Process-label-File+Redirection+-28File+Descriptor-29).

In addition to the standard redirection destinations, `MonitoredPipe` also
supports these additional types of destinations:

- **Arbitrary writers**

  You can redirect subprocess output to any Ruby object that implements the
  `#write` method. This is particularly useful for:

  - capturing command output in in-memory buffers like `StringIO`,
  - sending command output to custom logging objects that do not have a file descriptor, and
  - processing with a streaming parser to parse and process command output as the
    command runs

  `#write` is called on a thread that `MonitoredPipe` owns, not on the thread that
  called `ProcessExecuter.run`.

- **Multiple destinations**

  MonitoredPipe supports duplicating (or "teeing") output to multiple
  destinations simultaneously. This is achieved by providing an array in the
  format `[:tee, destination1, destination2, ...]`, where each `destination` can
  be any value that `MonitoredPipe` itself supports (including another tee or
  MonitoredPipe).

### Redirecting stdin

The `in:` option is passed directly to `Process.spawn` and is not wrapped in a
`MonitoredPipe`. It accepts any stdin redirection value that `Process.spawn`
supports, such as a filename (`in: 'input.txt'`) or an IO object with a file
descriptor. Unlike `out:` and `err:`, redirecting stdin from a `StringIO` is not
supported and will raise `ProcessExecuter::SpawnError`. To feed in-memory data
to a command's stdin, write it to a `Tempfile` and pass that:

```ruby
require 'tempfile'

Tempfile.create do |file|
  file.write("HEAD\n")
  file.rewind
  result = ProcessExecuter.run('git cat-file --batch-check', in: file)
end
```

### Encoding

#### Encoding summary

The gem's core (`MonitoredPipe`) passes through raw bytes from the subprocess without
attempting to interpret or transcode them. `ProcessExecuter.run_with_capture` allows
text encodings to be specified for the captured stdout and stderr (defaulting to
`UTF-8`). For these outputs, the raw bytes are interpreted as being in that specified
encoding. The original byte sequence is preserved and the resulting captured string
is tagged with the target encoding. No transcoding between different text encodings
(e.g., `Latin-1` to `UTF-8`) is performed.

#### Encoding details

`ProcessExecuter::MonitoredPipe` is encoding agnostic. Bytes pass through this class
from the subprocesses output to the destination object as a stream of unaltered
bytes. No transcoding is applied. Strings written to the destination are tagged for
the ASCII-8BIT (aka BINARY) encoding.

`ProcessExecuter` methods `.spawn_with_timeout`, `.run`, and `.run_with_capture` are
also encoding agnostic except with one exception: the user can specify the assumed
encoding for strings returned from `ResultWithCapture#stdout` and
`ResultWithCapture#stderr`.

As a convenience, the captured output is assumed to be UTF-8 by default:

```ruby
result = ProcessExecuter.run_with_capture('pwd')
result.stdout #=> "/Users/James/projects/process_executer\n"
result.stdout.encoding #=> #<Encoding::UTF-8>
```

You can changed the assumed encoding for the captured stdout and stderr via options
passed to `#run_with_capture`:

```ruby
# Set the assumed encoding for both stdout and stderr
result = ProcessExecuter.run_with_capture('pwd', encoding: Encoding::BINARY)
result.stdout #=> "/Users/James/projects/process_executer\n"
result.stdout.encoding #=> #<Encoding:BINARY (ASCII-8BIT)>

# You can set the assumed encoding separately for stdout and stderr
# Encoding may be different for each
result = ProcessExecuter.run_with_capture('pwd', stdout_encoding: 'BINARY', stderr_encoding: 'UTF-8')
result.stdout.encoding #=> #<Encoding:BINARY (ASCII-8BIT)>
result.stderr.encoding #=> #<Encoding:UTF-8>
```

It is possible that the bytes captured are not valid in the given encoding. The user
will need to check the `#valid_encoding?` method to know for sure.

```ruby
File.binwrite('output.txt', "\xFF\xFE") # little-endian BOM marker is not valid UTF-8
result = ProcessExecuter.run_with_capture('cat output.txt')
result.stdout #=> "\xFF\xFE"
result.stdout.encoding #=> #<Encoding:UTF-8>
result.stdout.valid_encoding? #=> false
```

Encoding options accept any encoding objects returned by `Encoding.list` or their
String equivalent given by `#to_s`:

```ruby
Encoding::UTF_8.to_s #=> 'UTF-8'
```

Changing the assumed encoding DOES NOT cause transcoding. It simply interprets the
bytes captured as the given encoding.

These encoding options ONLY affect the internally captured stdout and stderr for
`ProcessExecuter::run_with_capture`. If you give an `out:` or `err:` option, these
will result in BINARY encoded strings and you will need to handle setting the right
encoding or transcoding after collecting the output.

## Ruby version support policy

This gem will be expected to function correctly on:

- All [non-EOL versions](https://www.ruby-lang.org/en/downloads/branches/) of the MRI
  Ruby on Mac, Linux, and Windows
- The latest version of JRuby 9.4+ on Linux, running on JDK 26 or earlier
- The latest version of TruffleRuby 24+ on Linux

JRuby on JDK 27 is not supported yet. On JDK 27, JRuby cannot interrupt a wait for a
subprocess, so `timeout_after` does not take effect: the command is not killed, and
the call returns only when the command exits on its own. This affects JRuby 9.4, 10.0,
and 10.1 on every operating system (tracking:
<https://github.com/jruby/jruby/issues/10307> and
<https://github.com/main-branch/process_executer/issues/208>).

It is this project's intent to support the latest version of JRuby on Windows once
Process.wait and Process.wait2 report subprocess status correctly on that platform
(tracking: <https://github.com/main-branch/process_executer/issues/156>).

This repository includes a separate test suite in the `process_spawn_test/` directory.
The [Process Spawn Test workflow](https://github.com/main-branch/process_executer/actions/workflows/process-spawn-test.yml)
can be run manually to check the current JRuby/Windows status.

## Breaking Changes

### 2.x

This major release focused on changes to the interface to make it more understandable.

#### `ProcessExecuter.spawn`

- This method was renamed to `ProcessExecuter.spawn_with_timeout`
- The `:timeout` option was renamed to `:timeout_after`

#### `ProcessExecuter.run`

- The `:timeout` option was renamed to `:timeout_after`

#### `ProcessExecuter::Result`

- The `#timeout` method was renamed to `#timed_out`

#### Other

- Dropped support for Ruby 3.0

### 3.x

#### `ProcessExecuter.run`

- The `:merge` option was removed

  This was removed because `Process.spawn` already provides this functionality but in
  a different way. To merge, you will need to define a redirection where the source
  is an array of the file descriptors you want to merge. For instance:

  ```Ruby
  [:out, :err] => 'output.txt'
  ```

  will merge stdout and stderr from the subprocess into the file output.txt.

- Stdout and stderr redirections no longer default to new instances of `StringIO`

  Calls to `ProcessExecuter.run` that do not define a redirection for stdout or
  stderr will have to add explicit redirection(s) in order to capture the output.

  This is to align with the functionality in `Process.spawn`. In `Process.spawn`, when
  an explicit redirection is not given for stdout and stderr, this output will be
  passed through to the parent process's stdout and stderr.

### 4.x

#### `ProcessExecuter.spawn_and_wait`

`ProcessExecuter.spawn_and_wait` has been renamed to `ProcessExecuter.spawn_with_timeout`.

#### `ProcessExecuter::Result`

`Result#stdout` and `Result#stderr` were removed. Users depending on these methods
will either have to capture this output themselves or change from using
`.spawn_and_wait`/`.run` to `.run_with_capture` which returns a `ResultWithCapture`
object.

#### `ProcessExecuter.spawn_and_wait_with_options`

`ProcessExecuter.spawn_and_wait_with_options` has been removed. Instead call
`ProcessExecuter.spawn_with_timeout` which is overloaded to take the same method
arguments.

#### `ProcessExecuter.run_with_options`

`ProcessExecuter.run_with_options` has been removed. Instead call
`ProcessExecuter.run` which is overloaded to take the same method arguments.

#### Other

In places where users of this gem rescued `::ArgumentError`, they will have to change
the rescued class to `ProcessExecuter::ArgumentError`.

## Installation

Install the gem and add to the application's Gemfile by executing:

```shell
bundle add process_executer
```

If bundler is not being used to manage dependencies, install the gem by executing:

```shell
gem install process_executer
```

## Contributing

### Reporting Issues

Bug reports and other support requests are welcome on [this project's
GitHub issue tracker](https://github.com/main-branch/process_executer)

### Developing

Clone the repo, run `bin/setup` to install dependencies, and then run `rake spec` to
run the tests. You can also run `bin/console` for an interactive prompt that will
allow you to experiment.

Run `rake` with no arguments to run every check the CI jobs run: the tests, RuboCop,
the workflow lint, the markdown style and link checks, YARD, the dependency audit, and
the checks of the built gem. Four of the tools it needs are not gems, so `bundle
install` cannot supply them:

| Tool | Version | Used by |
| --- | --- | --- |
| [arbitre](https://arbitre.jdx.dev/install) | any | `rake lint:actions` |
| [shellcheck](https://github.com/koalaman/shellcheck#installing) | any | `rake lint:actions` |
| [markdownlint-cli](https://github.com/igorshubovych/markdownlint-cli#installation) | any | `rake lint:markdown` |
| [lychee](https://github.com/lycheeverse/lychee#installation) | 0.24.0 or later | `rake lint:markdown-links` |

`rake` stops with an install hint when one is missing, and `bin/setup` says so ahead of
time.

To run the tests under JRuby, set `JAVA_HOME` to JDK 26 or earlier. On JDK 27 the
timeout examples fail, for the reason given in the [Ruby version support
policy](#ruby-version-support-policy).

To install this gem onto your local machine, run `bundle exec rake install`.

### Commit message guidelines

All commit messages must follow the [Conventional Commits
standard](https://www.conventionalcommits.org/en/v1.0.0/). This helps us maintain a
clear and structured commit history, automate versioning, and generate changelogs
effectively.

To ensure compliance, this project includes:

- A git commit-msg hook that validates your commit messages before they are accepted.

  To activate the hook, you must have Node.js installed and run `npm install`.

- A GitHub Actions workflow that will enforce the Conventional Commit standard as
  part of the continuous integration pipeline.

  Any commit message that does not conform to the Conventional Commits standard will
  cause the workflow to fail and not allow the PR to be merged.

### Pull request guidelines

All pull requests must be merged using rebase merges. This ensures that commit
messages from the feature branch are preserved in the release branch, keeping the
history clean and meaningful.

### Releasing

In the root directory of this project with the `main` branch checked out, run
the following command:

```shell
create-github-release {major|minor|patch}
```

Follow the directions given by the `create-github-release` to publish the new version
of the gem.

## License

The gem is available as open source under the terms of the [MIT
License](https://opensource.org/licenses/MIT).
