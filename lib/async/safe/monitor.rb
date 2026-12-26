# frozen_string_literal: true

# Released under the MIT License.
# Copyright, 2025, by Samuel Williams.

require_relative "violation_error"

module Async
	module Safe
		# Monitors for concurrent access to objects across fibers.
		#
		# This monitor detects when multiple fibers try to execute methods on the same
		# object simultaneously (actual data races). Sequential access across fibers is
		# allowed - objects can be passed between fibers freely.
		#
		# Uses TracePoint to track in-flight method calls and detect concurrent access.
		class Monitor
			ASYNC_SAFE = true
			
			IS_A = Kernel.instance_method(:is_a?)
			FROZEN = Kernel.instance_method(:frozen?)
			CLASS = Kernel.instance_method(:class)
			
			# The fiber instance variable which holds the guards hashes that fiber holds guards in.
			HELD_GUARDS = :@async_safe_held_guards
			
			# Initialize a new concurrency monitor.
			def initialize
				@guards = ObjectSpace::WeakMap.new  # Tracks {object => fiber} or {object => {guard => fiber}}
				@mutex = Thread::Mutex.new
				@trace_point = nil
			end
			
			attr :guards
			
			# Enable the monitor by activating the TracePoint.
			def enable!
				return if @trace_point
				
				@trace_point = TracePoint.new(:call, :return, &method(:check_trace_point))
				
				@trace_point.enable
			end
			
			# Disable the monitor by deactivating the TracePoint.
			def disable!
				if trace_point = @trace_point
					@trace_point = nil
					trace_point.disable
				end
			end
			
			# Transfer has no effect in concurrency monitoring.
			#
			# Objects can move freely between fibers. This method exists for
			# backward compatibility but does nothing.
			#
			# @parameter objects [Array(Object)] The objects to transfer (ignored).
			def transfer(*objects)
				# No-op - objects move freely between fibers
			end
			
			# Check a trace point event for guard acquisition or release.
			#
			# @parameter trace_point [TracePoint] The trace point containing event information.
			private def check_trace_point(trace_point)
				if trace_point.event == :call
					check_call(trace_point)
				else
					check_return(trace_point)
				end
			end
			
			# Check method call for concurrent access violations.
			#
			# @parameter trace_point [TracePoint] The trace point containing call information.
			private def check_call(trace_point)
				object = trace_point.self
				
				# Skip tracking class/module methods:
				return if IS_A.bind_call(object, Module)
				
				# Skip frozen objects:
				return if FROZEN.bind_call(object)
				
				method = trace_point.method_id
				
				# Check the object's actual class:
				klass = CLASS.bind_call(object)
				
				# Check if the class or method is marked as async-safe:
				# Returns: true (skip), false (simple tracking), or Symbol (guard-based tracking)
				safe = klass.async_safe?(method)
				return if safe == true
				
				current = Fiber.current
				
				@mutex.synchronize do
					if safe == false
						# Simple tracking (single guard)
						if fiber = @guards[object]
							if fiber != current && !fiber.is_a?(Hash)
								# Concurrent access detected!
								raise ViolationError.new(
									"Concurrent access detected!",
									target: object,
									method: method,
									owner: fiber,
									current: current,
								)
							end
						else
							# Acquire the guard
							@guards[object] = current
						end
					else
						# Multi-guard tracking
						guard = safe
						
						# Get or create the guards hash for this object
						entry = @guards[object]
						if entry.nil? || !entry.is_a?(Hash)
							guards = @guards[object] = {}
						else
							guards = entry
						end
						
						# Check if another fiber currently holds this guard
						if fiber = guards[guard]
							if fiber != current
								# Concurrent access detected within the same guard!
								raise ViolationError.new(
									"Concurrent access detected (guard: #{guard})!",
									target: object,
									method: method,
									owner: fiber,
									current: current,
								)
							end
						else
							# Acquire this guard
							guards[guard] = current
							retain_guards(current, guards)
						end
					end
				end
			end
			
			# Check method return to release guard.
			#
			# @parameter trace_point [TracePoint] The trace point containing return information.
			private def check_return(trace_point)
				object = trace_point.self
				
				# Skip tracking class/module methods:
				return if IS_A.bind_call(object, Module)
				
				# Unlike `check_call`, don't skip frozen objects: an object may have been frozen during the method, and any guard it acquired before then must still be released.
				method = trace_point.method_id
				
				# Check the object's actual class:
				klass = CLASS.bind_call(object)
				
				# Check if the class or method is marked as async-safe:
				safe = klass.async_safe?(method)
				return if safe == true
				
				current = Fiber.current
				
				@mutex.synchronize do
					entry = @guards[object]
					
					# No guard held, nothing to release:
					return unless entry
					
					if safe == false
						# Simple tracking (single guard)
						# Release if this fiber holds it
						clear_guard(object) if entry == current
					else
						# Multi-guard tracking
						guard = safe
						
						if entry.is_a?(Hash)
							if entry[guard] == current
								entry.delete(guard)
								release_guards(current, entry)
							end
							
							# Clean up empty guards hash
							clear_guard(object) if entry.empty?
						end
					end
				end
			end
			
			# `ObjectSpace::WeakMap` holds its values weakly, so a guards hash which is only referenced by `@guards` could be garbage collected while its guards are held. So each fiber which holds a guard keeps the guards hash alive, until it releases its last guard in it. If the fiber is abandoned, both can be garbage collected.
			#
			# @parameter fiber [Fiber] The fiber which acquired a guard.
			# @parameter guards [Hash] The guards hash it acquired the guard in.
			private def retain_guards(fiber, guards)
				# We can't keep a frozen fiber's guards alive, so they may be garbage collected while held, as before:
				return if FROZEN.bind_call(fiber)
				
				unless held = fiber.instance_variable_get(HELD_GUARDS)
					held = fiber.instance_variable_set(HELD_GUARDS, {}.compare_by_identity)
				end
				
				held[guards] = true
			end
			
			# Stop keeping a guards hash alive for a fiber, unless it still holds another guard in it.
			#
			# @parameter fiber [Fiber] The fiber which released a guard.
			# @parameter guards [Hash] The guards hash it released the guard in.
			private def release_guards(fiber, guards)
				return if guards.value?(fiber)
				
				fiber.instance_variable_get(HELD_GUARDS)&.delete(guards)
			end
			
			if ObjectSpace::WeakMap.method_defined?(:delete)
				private def clear_guard(object)
					@guards.delete(object)
				end
			else
				private def clear_guard(object)
					# Ruby 3.2's ObjectSpace::WeakMap does not implement #delete.
					@guards[object] = nil
				end
			end
		end
	end
end
