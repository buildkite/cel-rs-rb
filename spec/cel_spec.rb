# frozen_string_literal: true

require "spec_helper"
require "time"
require "open3"
require "timeout"

RSpec.describe CEL do
  describe ".compile" do
    it "compiles and executes simple expressions" do
      program = CEL.compile("1 + 1")
      expect(program.execute).to eq(2)
    end

    it "raises parse errors for invalid programs" do
      expect { CEL.compile("1 +") }.to raise_error(CEL::ParseError)
    end

    it "applies the parser recursion limit to flat arithmetic chains" do
      expect(CEL.compile("1" + " + 1" * 96).execute).to eq(97)
      expect { CEL.compile("1" + " + 1" * 97) }
        .to raise_error(CEL::ParseError, /recursion limit of 96 exceeded/i)
    end

    it "enables each upstream extension for compilation and execution" do
      tests = {
        strings: ["'TacoCat'.lowerAscii()", "tacocat"],
        lists: ["[{'n': 8}, {'n': 2}, {'n': 5}].sortBy(x, x.n).map(x, x.n)", [2, 5, 8]],
        math: ["math.greatest(2, 9, -3)", 9],
        encoders: ["base64.encode(b'hi')", "aGk="],
        sets: ["[sets.contains([1, 2], [2]), sets.contains([1], [2]), " \
               "sets.equivalent([1, 1, 2], [2.0, 1u]), sets.equivalent([1], [2]), " \
               "sets.intersects([1, 2], [2, 3]), sets.intersects([1, 2], [3])]",
          [true, false, true, false, true, false]]
      }

      tests.each do |extension, (expression, expected)|
        program = CEL.compile(expression, extensions: [extension])
        expect(program.execute).to eq(expected)
        expect(program.execute(CEL::Context.new)).to eq(expected)
      end
    end

    it "combines extensions with context variables and Ruby callbacks" do
      context = CEL::Context.build(label: "TacoCat", scores: [2, 9, -3]) do |ctx|
        ctx.define_function("decorate") { |value| "[#{value}]" }
      end
      program = CEL::Program.compile(
        "[decorate(label.lowerAscii()), scores.sort(), math.greatest(scores), base64.encode(b'hi')]",
        extensions: ["strings", "lists", "math", "encoders"]
      )

      expect(program.execute(context)).to eq(["[tacocat]", [-3, 2, 9], 9, "aGk="])
    end

    it "keeps extensions local to a program and excludes them from empty contexts" do
      context = CEL::Context.new
      enabled = CEL.compile("'ABC'.lowerAscii()", extensions: [:strings])
      expect(enabled.execute(context)).to eq("abc")
      expect { CEL.compile("'ABC'.lowerAscii()").execute(context) }.to raise_error(CEL::ExecutionError)
      expect { enabled.execute(CEL::Context.new(true)) }.to raise_error(CEL::ExecutionError)
      expect { CEL.compile("sets.contains([1], [1])").execute(context) }.to raise_error(CEL::ExecutionError)
      expect { CEL.compile("sets.contains([1], [1])", extensions: [:sets]).execute(CEL::Context.new(true)) }
        .to raise_error(CEL::ExecutionError)

      context.define_function("lowerAscii") { |value| value }
      expect { enabled.execute(context) }.to raise_error(CEL::ExecutionError, /lowerAscii/)
    end

    it "rejects unknown and repeated extension registrations" do
      expect { CEL.compile("1", extensions: [:unknown]) }.to raise_error(ArgumentError, /unknown/)
      expect { CEL.compile("1", extensions: [:strings, "strings"]) }.to raise_error(ArgumentError)
    end
  end

  describe CEL::Context do
    it "supports ruby variables for basic types" do
      context = CEL::Context.new
      context.add_variable("nil_value", nil)
      context.add_variable("flag", true)
      context.add_variable("num", 41)
      context.add_variable("float_num", 1.5)
      context.add_variable("name", "cel")
      context.add_variable("ary", [1, 2, 3])
      context.add_variable("obj", {"a" => 1, :b => 2})

      expect(CEL.compile("nil_value == null").execute(context)).to eq(true)
      expect(CEL.compile("flag && true").execute(context)).to eq(true)
      expect(CEL.compile("num + 1").execute(context)).to eq(42)
      expect(CEL.compile("float_num + 0.5").execute(context)).to eq(2.0)
      expect(CEL.compile("name.startsWith('c')").execute(context)).to eq(true)
      expect(CEL.compile("ary[2]").execute(context)).to eq(3)
      expect(CEL.compile("obj.a + obj.b").execute(context)).to eq(3)
    end

    it "supports ruby values for CEL bytes, timestamp, and duration types" do
      context = CEL::Context.build(
        bytes: "abc".b,
        at: Time.utc(2023, 5, 29),
        delay: CEL::Duration.new(90)
      )

      expect(CEL.compile("bytes == b'abc'").execute(context)).to eq(true)
      expect(CEL.compile("at == timestamp('2023-05-29T00:00:00Z')").execute(context)).to eq(true)
      expect(CEL.compile("delay == duration('90s')").execute(context)).to eq(true)
    end

    it "registers ruby functions and supports variadic calls" do
      context = CEL::Context.new
      context.define_function("sum") do |*values|
        values.flatten.sum
      end

      expect(CEL.compile("sum(1, 2, 3)").execute(context)).to eq(6)
    end

    it "keeps registered callbacks alive through garbage collection and compaction" do
      # Isolate native GC failures and discard the registering thread's stack roots.
      output, status = Open3.capture2e(
        RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-rcel", "-rweakref", "-e", <<~RUBY
          context, callbacks = Thread.new do
            ctx = CEL::Context.new
            prefix = +"retained:token:"
            decorate = proc { |value| prefix + value }
            collect = proc do
              GC.start
              GC.verify_compaction_references(expand_heap: true, toward: :empty)
              17
            end
            ctx.define_function("decorate", &decorate)
            ctx.define_function("collect", &collect)
            [ctx, [WeakRef.new(decorate), WeakRef.new(collect)]]
          end.value

          program = CEL.compile("[decorate('ok'), collect(), decorate('again')]")
          3.times do
            GC.start
            GC.verify_compaction_references(expand_heap: true, toward: :empty)
            raise "registered callback was collected" unless callbacks.all?(&:weakref_alive?)
            result = program.execute(context)
            raise "incorrect callback result: \#{result.inspect}" unless result == [
              "retained:token:ok", 17, "retained:token:again"
            ]
          end
        RUBY
      )

      expect(status.success?).to eq(true), output
    end

    it "passes method receiver as first block arg for method calls" do
      context = CEL::Context.new(true)
      context.define_function("startsWith") { |target, prefix| target.start_with?(prefix) }

      expect(CEL.compile("'hello'.startsWith('he')").execute(context)).to eq(true)
    end

    it "marshals callback receivers, arguments, and results" do
      context = CEL::Context.build(prefix: {"label" => "result"})
      context.define_function("combine") do |target, values, suffix|
        {target["label"] => values + [suffix]}
      end

      expect(CEL.compile("prefix.combine([2, 5], 9)").execute(context)).to eq("result" => [2, 5, 9])
    end

    it "reports builtin callback conflicts when building the execution context" do
      context = CEL::Context.new
      context.define_function("size") { |_| 99 }

      expect { CEL.compile("size([1, 2])").execute(context) }
        .to raise_error(CEL::ExecutionError, /size/)
    end

    it "replaces callbacks with the same name" do
      context = CEL::Context.new
      context.define_function("adjust") { |value| value + 1 }
      context.define_function("adjust") { |value| value + 7 }

      expect(CEL.compile("adjust(3)").execute(context)).to eq(10)
    end

    it "releases replaced callbacks and their captures while keeping the current callback alive" do
      output, status = Open3.capture2e(
        RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-rcel", "-rweakref", "-e", <<~RUBY
          context, callbacks, captures = Thread.new do
            ctx = CEL::Context.new
            callbacks = []
            captures = []
            20.times do |i|
              capture = +"capture:\#{i}"
              callback = proc { capture }
              ctx.add_function("current", callback)
              callbacks << WeakRef.new(callback)
              captures << WeakRef.new(capture)
            end
            [ctx, callbacks, captures]
          end.value

          GC.start
          GC.verify_compaction_references(expand_heap: true, toward: :empty)
          alive = [callbacks, captures].map { |refs| refs.count(&:weakref_alive?) }
          raise "expected 1 callback and capture, got \#{alive.inspect}" unless alive == [1, 1]
          raise "current callback was collected" unless callbacks.last.weakref_alive? && captures.last.weakref_alive?
          result = CEL.compile("current()").execute(context)
          raise "incorrect replacement result: \#{result.inspect}" unless result == "capture:19"
        RUBY
      )

      expect(status.success?).to eq(true), output
    end

    it "allows garbage collection while registering execution roots" do
      Open3.popen2e(
        RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-rcel", "-e", <<~RUBY
          context = CEL::Context.new
          context.define_function("answer") { 42 }
          program = CEL.compile("answer()")
          GC.stress = true
          3.times do
            raise "incorrect callback result" unless program.execute(context) == 42
          end
          GC.stress = false
        RUBY
      ) do |stdin, output, process|
        stdin.close
        begin
          result = Timeout.timeout(30) { output.read }
          expect(process.value.success?).to eq(true), result
        rescue Timeout::Error
          Process.kill("KILL", process.pid)
          raise
        end
      end
    end

    it "releases execution roots after a thread is interrupted or killed" do
      output, status = Open3.capture2e(
        RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-rcel", "-rweakref", "-e", <<~RUBY
          [:raise, :kill].each do |interrupt|
            ready = Queue.new
            runner = Thread.new do
              context = CEL::Context.new
              capture = +"cancelled execution"
              callback = proc { capture }
              context.define_function("unused", &callback)
              context.add_variable("items", Array.new(2_000, 1))
              program = CEL.compile("items.map(x, items.map(y, x + y).size()).size()")
              ready << [WeakRef.new(context), WeakRef.new(callback), WeakRef.new(capture)]
              program.execute(context)
              :completed
            rescue Interrupt
              :interrupted
            end
            references = ready.pop
            until runner.status == "sleep"
              raise "execution finished before interruption" unless runner.alive?
              Thread.pass
            end
            if interrupt == :raise
              runner.raise(Interrupt)
              raise "interrupt was not propagated" unless runner.value == :interrupted
            else
              runner.kill
              raise "thread was not killed" unless runner.value.nil?
            end

            GC.start
            GC.verify_compaction_references(expand_heap: true, toward: :empty)
            raise "cancelled execution retained callback state" if references.any?(&:weakref_alive?)
          end
        RUBY
      )

      expect(status.success?).to eq(true), output
    end

    it "pins replaced callbacks until in-flight executions finish, including on errors" do
      output, status = Open3.capture2e(
        RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-rcel", "-rweakref", "-e", <<~RUBY
          [false, true].each do |fail_execution|
            ready = Queue.new
            resume = Queue.new
            context, callback, capture = Thread.new do
              ctx = CEL::Context.new
              value = +"original"
              original = proc { value + ":called" }
              ctx.define_function("current", &original)
              [ctx, WeakRef.new(original), WeakRef.new(value)]
            end.value
            context.define_function("pause") { ready << true; resume.pop; 0 }

            source = fail_execution ? "[pause(), current(), 1 / 0]" : "[pause(), current()]"
            runner = Thread.new do
              CEL.compile(source).execute(context)
            rescue => error
              raise unless fail_execution && error.message.include?("Division by zero")

              :execution_error
            end
            ready.pop
            Thread.new { context.define_function("current") { "replacement" } }.join

            GC.start
            GC.verify_compaction_references(expand_heap: true, toward: :empty)
            raise "in-flight callback was collected" unless callback.weakref_alive? && capture.weakref_alive?
            resume << true
            result = runner.value
            expected = fail_execution ? :execution_error : [0, "original:called"]
            raise "incorrect snapshot result: \#{result.inspect}" unless result == expected

            GC.start
            GC.verify_compaction_references(expand_heap: true, toward: :empty)
            raise "finished execution retained old callback" if callback.weakref_alive? || capture.weakref_alive?
            result = CEL.compile("current()").execute(context)
            raise "incorrect current callback result: \#{result.inspect}" unless result == "replacement"
          end
        RUBY
      )

      expect(status.success?).to eq(true), output
    end

    it "raises clear type error for unsupported variable types" do
      context = CEL::Context.new
      expect { context.add_variable("bad", Object.new) }.to raise_error(CEL::TypeError)
    end
  end

  describe CEL::Program do
    it "exposes references" do
      program = CEL.compile("size(foo) > 0")
      refs = program.references
      expect(refs["variables"]).to include("foo")
      expect(refs["functions"]).to include("size")
    end

    it "reports external references without comprehension bindings" do
      program = CEL.compile("items.map(x, x + offset)")
      expect(program.references["variables"]).to contain_exactly("items", "offset")
      refs = CEL.compile("[x].map(x, .f(x + .offset))").references
      expect(refs["variables"]).to contain_exactly("x", "offset")
      expect(refs["functions"]).to include("f")
      expect(refs["functions"]).not_to include(".f")
      expect(CEL.compile("input.?field.optMap(x, x + 1)").references["variables"])
        .to contain_exactly("input")
    end

    it "returns false for unordered numeric comparisons and unusable map membership keys" do
      context = CEL::Context.build(nan: Float::NAN)
      %w[< <= > >=].each do |operator|
        ["nan #{operator} 1", "1u #{operator} nan", "nan #{operator} nan"].each do |expression|
          expect(CEL.compile(expression).execute(context)).to eq(false)
        end
      end
      ["[] in {}", "null in {'a': 1}", "1.5 in {1: 'a'}"].each do |expression|
        expect(CEL.compile(expression).execute).to eq(false)
      end
      expect(CEL.compile("1.0 in {1: 'a'}").execute).to eq(true)
      expect { CEL.compile("nan < 'a'").execute(context) }.to raise_error(CEL::ExecutionError)
    end

    it "only suppresses missing entries in optional access and rejects list plus map" do
      ["{}[?'a'].hasValue()", "[1][?2].hasValue()", "{}.?a.hasValue()"].each do |expression|
        expect(CEL.compile(expression).execute).to eq(false)
      end
      ["{}[?[]]", "[1][?'a']", "1.?a", "[1] + {'a': 2}"].each do |expression|
        expect { CEL.compile(expression).execute }.to raise_error(CEL::ExecutionError)
      end
      expect(CEL.compile("[1] + [2]").execute).to eq([1, 2])
    end

    it "exposes exact inclusive duration limits in nanoseconds" do
      boundaries = [
        [CEL::Duration::MAX_NANOSECONDS, "315576000000.999999999s"],
        [CEL::Duration::MIN_NANOSECONDS, "-315576000000.999999999s"]
      ]

      boundaries.each do |nanoseconds, formatted|
        expect(nanoseconds).to be_an(Integer)
        expect(CEL.compile("string(duration('#{nanoseconds}ns'))").execute).to eq(formatted)
        outside = nanoseconds + (nanoseconds.negative? ? -1 : 1)
        expect { CEL.compile("duration('#{outside}ns')").execute }.to raise_error(CEL::ExecutionError)
      end
    end

    it "preserves the widened duration range and exact decimal parsing" do
      [-315_576_000_000, -10_000_000_000, 10_000_000_000, 315_576_000_000].each do |seconds|
        duration = CEL.compile("duration('#{seconds}s')").execute
        expect(duration.total_seconds).to eq(seconds.to_f)
        expect(duration.to_s).to eq("#{seconds}s")
        expect(duration).to eq(CEL::Duration.new(seconds))
        context = CEL::Context.build(delay: duration)
        expect(CEL.compile("delay == duration('#{seconds}s')").execute(context)).to eq(true)
      end
      expect(CEL.compile("string(duration('4.02us'))").execute).to eq("0.00000402s")
      expect(CEL.compile("string(duration('315576000000.999999999s'))").execute)
        .to eq("315576000000.999999999s")
      expect { CEL.compile("duration('315576000001s')").execute }.to raise_error(CEL::ExecutionError)
      [315_576_000_001, -315_576_000_001, Float::NAN].each do |seconds|
        expect { CEL::Duration.new(seconds) }.to raise_error(CEL::TypeError)
      end
    end

    it "raises documented CEL error classes on secondary Ruby threads" do
      errors = Thread.new do
        [
          -> { CEL.compile("1 +") },
          -> { CEL.compile("1 / 0").execute },
          -> { CEL.compile("optional.none()").execute }
        ].map do |operation|
          operation.call
        rescue => e
          e.class
        end
      end.value
      expect(errors).to eq([CEL::ParseError, CEL::ExecutionError, CEL::TypeError])
    end

    it "bounds total nested iterations with a fresh budget for every execution" do
      expression = "[1, 2].map(x, [3, 4].filter(y, y > x))"
      program = CEL.compile(expression, max_iterations: 6)
      [nil, CEL::Context.new, CEL::Context.new(true)].each do |context|
        2.times { expect(program.execute(context)).to eq([[3, 4], [3, 4]]) }
        expect { CEL.compile(expression, max_iterations: 5).execute(context) }
          .to raise_error(CEL::ExecutionError, /iteration.*5/i)
      end
      expect(CEL.compile(expression).execute).to eq([[3, 4], [3, 4]])
    end

    it "does not let logical or optional expressions absorb budget failures" do
      [
        "[1, 2].all(x, x > 0) || true",
        "[1, 2].all(x, x > 0) && false",
        "[[1, 2].all(x, x > 0)][?0].hasValue()"
      ].each do |expression|
        expect { CEL.compile(expression, max_iterations: 1).execute }
          .to raise_error(CEL::ExecutionError, /iteration/i)
      end
    end

    it "rejects invalid iteration budgets and timeouts" do
      [-1, 1.5, nil, "3"].each do |budget|
        expect { CEL.compile("1", max_iterations: budget) }.to raise_error(ArgumentError)
      end
      expect { CEL.compile("1", max_iterations: 2**64) }.to raise_error(RangeError)
      program = CEL.compile("1")
      [-1, Float::INFINITY, Float::NAN, 1e100].each do |timeout|
        expect { program.execute(timeout: timeout) }.to raise_error(ArgumentError, /timeout/)
      end
      expect { program.execute(interrupt: Object.new) }.to raise_error(TypeError)
    end

    it "applies cooperative timeouts per call without poisoning later executions" do
      program = CEL.compile("['ABC'].map(x, x.lowerAscii())", extensions: [:strings])
      context = CEL::Context.new
      expect { program.execute(context, timeout: 0) }.to raise_error(CEL::ExecutionError, /interrupt/i)
      expect(program.execute(context, timeout: 1)).to eq(["abc"])
      expect(program.call(timeout: 1)).to eq(["abc"])
      expect(program.execute_with_context(context, timeout: 1)).to eq(["abc"])
      expect(program.execute(context)).to eq(["abc"])
      expect { program.execute(timeout: 0, interrupt: CEL::CancellationToken.new) }
        .to raise_error(CEL::ExecutionError, /interrupt/i)
      expect { program.execute(CEL::Context.new(true), timeout: 0) }
        .to raise_error(CEL::ExecutionError, /interrupt/i)
      expect(CEL.compile("1 + 1").execute(timeout: 0)).to eq(2)
    end

    it "reports native compile and evaluation time for successes and failures" do
      context = CEL::Context.build(items: [1, 2]) do |ctx|
        ctx.define_function("delay") do
          sleep(0.02)
          true
        end
      end
      metrics = CEL::Metrics.new
      expect([metrics.compile_elapsed, metrics.evaluation_elapsed]).to eq([nil, nil])

      program = CEL.compile("delay() && items.all(x, x > 0)", metrics: metrics)
      compile_elapsed = metrics.compile_elapsed
      expect(compile_elapsed).to be_a(Float).and(be > 0)
      expect(metrics.evaluation_elapsed).to be_nil

      expect(program.execute(context, metrics: metrics)).to eq(true)
      expect(metrics.evaluation_elapsed).to be_a(Float).and(be >= 0.02)
      expect(metrics.compile_elapsed).to eq(compile_elapsed)

      failed = CEL::Metrics.new
      expect { program.execute(context, timeout: 0.001, metrics: failed) }
        .to raise_error(CEL::ExecutionError, /interrupt/i)
      expect(failed.evaluation_elapsed).to be >= 0.02
      expect { CEL::Program.compile("1 +", metrics: failed) }.to raise_error(CEL::ParseError)
      expect(failed.compile_elapsed).to be_a(Float)

      other = CEL::Metrics.new
      expect(CEL.compile("1 + 1").call(metrics: other)).to eq(2)
      expect(other.evaluation_elapsed).to be_a(Float)
      expect(program.execute_with_context(context, metrics: other)).to eq(true)
      expect(other.evaluation_elapsed).to be >= 0.02
      expect { program.execute(metrics: Object.new) }.to raise_error(TypeError)
      expect { CEL.compile("1", metrics: Object.new) }.to raise_error(TypeError)
    end

    it "keeps evaluation time when a Ruby thread interrupt arrives as the GVL returns" do
      metrics = CEL::Metrics.new
      program = CEL.compile("items.map(x, items.map(y, x + y).size()).size()")
      context = CEL::Context.build(items: Array.new(2_000, 1))
      runner = Thread.new do
        program.execute(context, metrics: metrics)
        :completed
      rescue Interrupt
        :interrupted
      end
      until runner.status == "sleep"
        raise "execution finished before interruption" unless runner.alive?
        Thread.pass
      end
      runner.raise(Interrupt)
      expect(runner.value).to eq(:interrupted)
      expect(metrics.evaluation_elapsed).to be_a(Float).and(be > 0)
    end

    it "observes an elapsed deadline after a Ruby callback returns" do
      returned = false
      context = CEL::Context.build do |ctx|
        ctx.define_function("delay") do
          sleep(0.02)
          returned = true
        end
      end
      program = CEL.compile("delay() && [1, 2].all(x, x > 0)")
      expect { program.execute(context, timeout: 0.001) }
        .to raise_error(CEL::ExecutionError, /interrupt/i)
      expect(returned).to eq(true)
    end

    it "cancels an evaluation from another Ruby thread and keeps other runs independent" do
      token = CEL::CancellationToken.new
      expect(token.cancelled?).to eq(false)
      started = Queue.new
      resume = Queue.new
      context = CEL::Context.build(items: [1, 2]) do |ctx|
        ctx.define_function("started") do
          started << true
          resume.pop
          true
        end
      end
      program = CEL.compile("started() && items.all(x, items.exists(y, y > x)) || true")
      runner = Thread.new do
        program.execute(context, interrupt: token)
      rescue CEL::ExecutionError => e
        e
      end
      started.pop
      token.cancel!
      resume << true
      expect(token.cancelled?).to eq(true)
      expect(runner.value).to be_a(CEL::ExecutionError).and(have_attributes(message: /interrupt/i))

      control = CEL::Context.build(items: [1, 2]) do |ctx|
        ctx.define_function("started") { true }
      end
      expect(program.execute(control)).to eq(true)
      expect(program.execute(control, interrupt: CEL::CancellationToken.new)).to eq(true)
      expect { program.execute(control, interrupt: token) }.to raise_error(CEL::ExecutionError, /interrupt/i)
    end

    it "registers max and min by default" do
      tests = {
        "max(2, 9, -3)" => 9,
        "min(2, 9, -3)" => -3,
        "max([2, 9, -3])" => 9,
        "min([2, 9, -3])" => -3,
        "max()" => nil,
        "min([])" => nil
      }

      [nil, CEL::Context.new].each do |context|
        tests.each do |expression, expected|
          expect(CEL.compile(expression).execute(context)).to eq(expected)
        end
      end
    end

    it "leaves max and min out of empty contexts and allows custom callbacks" do
      ["max", "min"].each do |name|
        program = CEL.compile("#{name}(2, 9)")
        empty = CEL::Context.new(true)
        expect { program.execute(empty) }.to raise_error(CEL::ExecutionError)

        [empty, CEL::Context.new].each do |context|
          context.define_function(name) { |a, b| a + b }
          expect(program.execute(context)).to eq(11)
        end
      end
    end

    it "ports core CEL suite behavior examples" do
      tests = {
        "size([1,2,3]) == 3" => true,
        "[1,2,3].map(x, x * 2)" => [2, 4, 6],
        "[1,2,3].filter(x, x > 1)" => [2, 3],
        "[1,2,3].exists(x, x == 2)" => true,
        "[1,2,3].all(x, x > 0)" => true,
        "'a' in {'a': 1}" => true,
        "optional.of(1).hasValue()" => true,
        "size('café😊')" => 5,
        "{'name': 'Ada'}.?name.optMap(n, n.size()).orValue(0)" => 3,
        "{}.?name.optMap(n, n.size()).orValue(0)" => 0,
        "{'user': {'name': 'Ada'}}.?user.optFlatMap(u, u.?name).orValue('missing')" => "Ada",
        "[2, 1].exists(e, 6 / (2 - e) == 6)" => true
      }

      tests.each do |expr, expected|
        expect(CEL.compile(expr).execute).to eq(expected)
      end
    end

    it "marshals current CEL scalar value variants back to ruby" do
      bytes = CEL.compile("b'abc'").execute
      expect(bytes).to eq("abc".b)
      expect(bytes.encoding).to eq(Encoding::ASCII_8BIT)

      timestamp = CEL.compile("timestamp('2023-05-29T00:00:00Z')").execute
      expect(timestamp).to be_a(Time)
      expect(timestamp.getutc.iso8601).to eq("2023-05-29T00:00:00Z")

      duration = CEL.compile("duration('1m30s')").execute
      expect(duration).to be_a(CEL::Duration)
      expect(duration.total_seconds).to eq(90.0)
      expect(duration).to eq(CEL::Duration.new(90))
    end

    it "returns execution errors as CEL::ExecutionError" do
      program = CEL.compile("1 / 0")
      expect { program.execute }.to raise_error(CEL::ExecutionError)
    end

    it "rejects duplicate map literal keys" do
      expect { CEL.compile("{'a': 1, 'a': 2}").execute }.to raise_error(CEL::ExecutionError)
    end

    it "releases GVL so other ruby threads can progress" do
      context = CEL::Context.new
      context.add_variable("items", Array.new(15_000, 1))
      program = CEL.compile("items.map(x, x + 1)")

      marker = Queue.new
      worker = Thread.new do
        100.times do
          marker << :tick
          sleep(0.001)
        end
      end

      runner = Thread.new { program.execute(context) }

      sleep(0.01)
      expect(marker.size).to be > 0

      runner.join
      worker.join
    end

    it "executes the same program concurrently with independent contexts" do
      program = CEL.compile("items.map(x, x + offset).filter(x, x > cutoff).size() + id", max_iterations: 400)
      ready = Queue.new
      start = Queue.new

      threads = Array.new(8) do |id|
        Thread.new do
          ready << true
          start.pop

          offset = id % 3
          context = CEL::Context.build(
            id: id,
            items: Array.new(200, id),
            offset: offset,
            cutoff: id
          )

          25.times.map { program.execute(context) }
        end
      end
      8.times { ready.pop }
      8.times { start << true }
      results = threads.map(&:value)

      expected = Array.new(8) do |id|
        offset = id % 3
        value = (offset.zero? ? 0 : 200) + id
        Array.new(25, value)
      end

      expect(results).to eq(expected)
    end
  end
end
