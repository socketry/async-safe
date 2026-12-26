# frozen_string_literal: true

# Released under the MIT License.
# Copyright, 2025, by Samuel Williams.

require "async/safe"

class MockTracePoint
	def initialize(object, method_id, defined_class, path, lineno, event = nil)
		@self = object
		@method_id = method_id
		@defined_class = defined_class
		@path = path
		@lineno = lineno
		@event = event
	end
	
	attr :self
	attr :method_id
	attr :defined_class
	attr :path
	attr :lineno
	attr :event
end

describe Async::Safe::Monitor do
	let(:body_class) do
		Class.new do
			const_set(:ASYNC_SAFE, false)
			
			def initialize(chunks)
				@chunks = chunks
				@index = 0
			end
			
			def read
				chunk = @chunks[@index]
				@index += 1
				chunk
			end
		end
	end
	
	let(:monitor) {subject.new}
	
	it "records guard on first access" do
		body = body_class.new(["a", "b"])
		trace_point = MockTracePoint.new(body, :read, body_class, "test.rb", 1)
		
		monitor.__send__(:check_call, trace_point)
		
		# Simple tracking (no guard symbols) - just stores the fiber
		expect(monitor.guards[body]).to be == Fiber.current
	end
	
	it "allows same fiber to access again" do
		body = body_class.new(["a", "b"])
		trace_point = MockTracePoint.new(body, :read, body_class, "test.rb", 1)
		
		monitor.__send__(:check_call, trace_point)
		monitor.__send__(:check_call, trace_point)
		
		# Simple tracking (no guard symbols) - just stores the fiber
		expect(monitor.guards[body]).to be == Fiber.current
	end
	
	it "allows different fiber to access after method completes" do
		body = body_class.new(["a", "b"])
		trace_point = MockTracePoint.new(body, :read, body_class, "test.rb", 1)
		
		# First access from main fiber
		monitor.__send__(:check_call, trace_point)
		expect(monitor.guards[body]).to be == Fiber.current
		
		# Complete the call (release guard)
		monitor.__send__(:check_return, trace_point)
		
		# Should be cleared now
		expect(monitor.guards[body]).to be == nil
		
		# Second access from different fiber - should work (guard released)
		Fiber.new do
			monitor.__send__(:check_call, trace_point)
			expect(monitor.guards[body]).to be == Fiber.current
			monitor.__send__(:check_return, trace_point)
		end.resume
	end
	
	it "tracks access using real trace point events" do
		tracked_class = Class.new do
			const_set(:ASYNC_SAFE, false)
			
			def read
				yield
			end
		end
		
		body = tracked_class.new
		
		monitor.enable!
		
		body.read do
			expect(monitor.guards[body]).to be == Fiber.current
		end
		
		expect(monitor.guards[body]).to be == nil
	ensure
		monitor.disable!
	end
	
	it "dispatches explicit trace point event objects" do
		body = body_class.new(["a", "b"])
		call_trace_point = MockTracePoint.new(body, :read, body_class, "test.rb", 1, :call)
		return_trace_point = MockTracePoint.new(body, :read, body_class, "test.rb", 1, :return)
		
		monitor.__send__(:check_trace_point, call_trace_point)
		expect(monitor.guards[body]).to be == Fiber.current
		
		monitor.__send__(:check_trace_point, return_trace_point)
		expect(monitor.guards[body]).to be == nil
	end
	
	it "detects concurrent access for simple guards" do
		body = body_class.new(["a", "b"])
		trace_point = MockTracePoint.new(body, :read, body_class, "test.rb", 1)
		
		monitor.__send__(:check_call, trace_point)
		
		expect do
			Fiber.new do
				monitor.__send__(:check_call, trace_point)
			end.resume
		end.to raise_exception(Async::Safe::ViolationError) do |error|
			expect(error.method).to be == :read
			expect(error.target).to be == body
		end
	end
	
	it "skips Class objects" do
		klass = Class.new
		trace_point = MockTracePoint.new(klass, :new, Class, "test.rb", 1)
		
		# Should return early and not track
		monitor.__send__(:check_call, trace_point)
		
		expect(monitor.guards[klass]).to be == nil
	end
	
	it "skips Module objects" do
		mod = Module.new
		trace_point = MockTracePoint.new(mod, :included, Module, "test.rb", 1)
		
		# Should return early and not track
		monitor.__send__(:check_call, trace_point)
		
		expect(monitor.guards[mod]).to be == nil
	end
	
	it "allows access to objects with ASYNC_SAFE constant" do
		safe_class = Class.new do
			def read
				"data"
			end
		end
		safe_class.async_safe!
		
		instance = safe_class.new
		trace_point = MockTracePoint.new(instance, :read, safe_class, "test.rb", 1)
		
		# Verify the constant is set
		expect(safe_class.const_get(:ASYNC_SAFE)).to be == true
		
		# First access
		monitor.__send__(:check_call, trace_point)
		
		# Different fiber should be OK
		Fiber.new do
			monitor.__send__(:check_call, trace_point)
		end.resume
		
		# Should not track at all
		expect(monitor.guards[instance]).to be == nil
	end
	
	it "allows access to methods marked async_safe via hash" do
		mixed_class = Class.new do
			const_set(:ASYNC_SAFE, {safe_read: true, unsafe_write: false}.freeze)
			
			def safe_read
				"data"
			end
			
			def unsafe_write
				"data"
			end
		end
		
		instance = mixed_class.new
		trace_point = MockTracePoint.new(instance, :safe_read, mixed_class, "test.rb", 1)
		
		# First access
		monitor.__send__(:check_call, trace_point)
		
		# Different fiber should be OK for async_safe method
		Fiber.new do
			monitor.__send__(:check_call, trace_point)
		end.resume
		
		# Should not track for async_safe methods
		expect(monitor.guards[instance]).to be == nil
	end
	
	with "guard-based concurrency control" do
		it "allows concurrent access to different guards" do
			stream_class = Class.new do
				def self.async_safe?(method)
					case method
					when :read then :readable
					when :write then :writable
					else false
					end
				end
				
				const_set(:ASYNC_SAFE, false)
				
				def read
					"reading"
				end
				
				def write
					"writing"
				end
			end
			
			stream = stream_class.new
			read_tp = MockTracePoint.new(stream, :read, stream_class, "test.rb", 1)
			write_tp = MockTracePoint.new(stream, :write, stream_class, "test.rb", 2)
			
			main_fiber = Fiber.current
			
			# Start a read operation (guard: :readable)
			monitor.__send__(:check_call, read_tp)
			expect(monitor.guards[stream]).to be == {readable: main_fiber}
			
			# Concurrent write should work (guard: :writable)
			write_fiber = Fiber.new do
				monitor.__send__(:check_call, write_tp)
				# Both guards should be held, different fibers
				expect(monitor.guards[stream]).to be == {readable: main_fiber, writable: Fiber.current}
			end
			write_fiber.resume
		end
		
		it "releases guard-based access when the method completes" do
			stream_class = Class.new do
				def self.async_safe?(method)
					method == :read ? :readable : false
				end
				
				const_set(:ASYNC_SAFE, false)
				
				def read
					"reading"
				end
			end
			
			stream = stream_class.new
			trace_point = MockTracePoint.new(stream, :read, stream_class, "test.rb", 1)
			
			monitor.__send__(:check_call, trace_point)
			expect(monitor.guards[stream]).to be == {readable: Fiber.current}
			
			monitor.__send__(:check_return, trace_point)
			expect(monitor.guards[stream]).to be == nil
		end
		
		it "detects concurrent access within the same guard" do
			stream_class = Class.new do
				def self.async_safe?(method)
					method == :read ? :readable : false
				end
				
				const_set(:ASYNC_SAFE, false)
				
				def read
					"reading"
				end
			end
			
			stream = stream_class.new
			read_tp = MockTracePoint.new(stream, :read, stream_class, "test.rb", 1)
			
			# Start a read operation (guard: :readable)
			monitor.__send__(:check_call, read_tp)
			
			# Concurrent read should fail (same guard: :readable)
			expect do
				Fiber.new do
					monitor.__send__(:check_call, read_tp)
				end.resume
			end.to raise_exception(Async::Safe::ViolationError) do |error|
				expect(error.message).to include("guard: readable")
			end
		end
		
		with "garbage collection" do
			let(:stream_class) do
				Class.new do
					def self.async_safe?(method)
						case method
						when :read, :each_chunk, :finish then :readable
						else false
						end
					end
					
					const_set(:ASYNC_SAFE, false)
					
					def read
						"reading"
					end
					
					def drain
						"draining"
					end
					
					def consume
						"consuming"
					end
					
					def each_chunk
						3.times{|index| yield index}
					end
					
					def finish
						freeze
					end
				end
			end
			
			let(:stream) {stream_class.new}
			
			def trace_point(method)
				MockTracePoint.new(stream, method, stream_class, "test.rb", 1)
			end
			
			it "does not report a guard holder's unguarded call after another fiber's" do
				# A fiber starts a read, and is suspended in it, e.g. waiting for data:
				monitor.__send__(:check_call, trace_point(:read))
				
				GC.start
				
				# Another fiber calls an unguarded method, and is suspended in it, e.g. writing:
				Fiber.new do
					monitor.__send__(:check_call, trace_point(:drain))
				end.resume
				
				# The read continues, and calls another unguarded method, as it did before the other fiber started:
				monitor.__send__(:check_call, trace_point(:consume))
				
				expect(monitor.guards[stream]).to be == {readable: Fiber.current}
			end
			
			it "still detects concurrent access within the same guard" do
				monitor.__send__(:check_call, trace_point(:read))
				
				GC.start
				
				expect do
					Fiber.new do
						monitor.__send__(:check_call, trace_point(:read))
					end.resume
				end.to raise_exception(Async::Safe::ViolationError) do |error|
					expect(error.message).to include("guard: readable")
				end
			end
			
			it "does not keep the guards of an abandoned fiber alive" do
				# Other implementations keep an abandoned enumerator's fiber, and so its object, alive even without the monitor:
				skip "Abandoned fibers are not collected on #{RUBY_ENGINE}." unless RUBY_ENGINE == "ruby"
				
				streams = ObjectSpace::WeakMap.new
				
				monitor.enable!
				
				100.times do
					stream = stream_class.new
					streams[stream] = true
					
					# The enumerator's fiber holds the guard, and is abandoned in the middle of `each_chunk`:
					stream.enum_for(:each_chunk).next
				end
				
				monitor.disable!
				GC.start
				
				# Conservative stack scanning may keep a few alive:
				expect(streams.keys.size).to be < 10
			ensure
				monitor.disable!
			end
			
			it "can track a guarded method called from a frozen fiber" do
				monitor.enable!
				
				result = Fiber.new{stream.read}.tap(&:freeze).resume
				
				expect(result).to be == "reading"
				expect(monitor.guards[stream]).to be == nil
			ensure
				monitor.disable!
			end
			
			it "releases the guard of an object frozen during a guarded method" do
				held = Fiber.current.instance_variable_get(Async::Safe::Monitor::HELD_GUARDS)&.size || 0
				
				monitor.enable!
				stream.finish
				monitor.disable!
				
				expect(stream).to be(:frozen?)
				expect(monitor.guards[stream]).to be == nil
				expect(Fiber.current.instance_variable_get(Async::Safe::Monitor::HELD_GUARDS)&.size || 0).to be == held
			ensure
				monitor.disable!
			end
		end
	end
end
