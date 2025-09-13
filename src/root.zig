const std = @import("std");
const benchmark = @import("benchmark");

const ThreadPool = std.Thread.Pool;
const WaitGroup = std.Thread.WaitGroup;

const testing = std.testing;

/// Holds a list of systems that can be executed sequentially or in parallel.
/// This struct is zero-sized because systems are comptime-known (for performance reasons.)
pub fn Dispatcher(comptime systems: anytype) type {
    return struct {
        /// Runs all systems sequentially using data from the provided world.
        /// References to data matching the type of the system arguments are
        /// automatically made when calling the system.
        pub fn runSeq(_: *const @This(), world: anytype) void {
            inline for (systems) |sys| {
                //try callSystem(world, sys, null);
                callSystem(world, sys, null);
            }
        }

        /// Runs systems in parallel blocks when possible, otherwise sequentially.
        /// The specific mechanism is a bit complex but the short version is that if a system takes in a mutable argument, no other system taking that same argument (even immutably) can run in parallel with it.
        /// Aka, if you don't need to modify something, make sure the argument is a const.
        pub fn runPar(_: *const @This(), world: anytype, thread_pool: *ThreadPool) !void {
            @setEvalBranchQuota(10000000); // ...

            const system_count = systems.len;
            var waitgroups: [system_count]WaitGroup = @splat(WaitGroup{});
            comptime var runnings: [system_count]bool = @splat(false);

            // Iter over systems
            inline for (systems, 0..) |system, i| {
                const system_borrows = systemArgs(system);
                comptime var j: usize = 0;
                inline while (j < system_borrows.count) : (j += 1) {
                    const borrow = system_borrows.types[j];
                    // Check that no currently running systems borrows it too in
                    // an incompatible way.
                    inline for (&runnings, 0..) |*running, dep_i| {
                        if (!running.*) {
                            continue;
                        }
                        // Check borrows
                        const running_borrows = comptime systemArgs(systems[i]);

                        // Force the system to complete before we run our system?
                        comptime var force_complete = false;
                        inline for (running_borrows.types[0..running_borrows.count]) |running_borrow| {
                            if (borrow.ty == running_borrow.ty) {
                                if (borrow.mut or running_borrow.mut) {
                                    force_complete = true;
                                    break;
                                }
                            }
                        }
                        if (force_complete) {
                            thread_pool.waitAndWork(&waitgroups[dep_i]);
                            running.* = false;
                        }
                    }
                }
                //thread_pool.spawnWg(&waitgroups[i], callSystem, .{world, system});
                waitgroups[i].start();
                errdefer waitgroups[i].finish();
                try thread_pool.spawn(callSystem, .{ world, system, &waitgroups[i] });
                runnings[i] = true;
            }

            // Await remaining systems
            inline for (&runnings, 0..) |*running, i| {
                if (running.*) {
                    thread_pool.waitAndWork(&waitgroups[i]);
                    running.* = false;
                }
            }
        }
    };
}

const MAX_BORROWS = 128;
const ResBorrows = struct {
    types: [MAX_BORROWS]ResBorrow = undefined,
    count: usize = 0,
};

const ResBorrow = struct {
    ty: type,
    mut: bool,
    is_component: bool,
};

/// Returns the list of arguments that a function takes as well as their mutability.
/// All arguments must be pointers.
pub fn systemArgs(system: anytype) ResBorrows {
    const fn_info = @typeInfo(@TypeOf(system));
    comptime var borrows = ResBorrows{};
    inline for (fn_info.@"fn".params) |arg| {
        //inline for (std.meta.ArgsTuple(@TypeOf(system))) |arg| {
        const arg_type = arg.type orelse @compileError("Argument has no type, are you using anytype parameters?");
        const arg_info = @typeInfo(arg_type);
        if (arg_info == .pointer) {
            borrows.types[borrows.count].ty = arg_info.pointer.child;
            borrows.types[borrows.count].mut = !arg_info.pointer.is_const;
            borrows.types[borrows.count].is_component = false;
            borrows.count += 1;
        } else if (arg_info == .Struct) { // Not supported yet.
            @compileError("Old code for an archetypal-based ecs. Not complete. Use pointers to resources only.");
            //// Query(.{...}) struct
            //const query_types = innerTypesFromPointersTuple(arg_type.TYPES);
            //const query_muts = innerMutabilityFromPointersTuple(arg_type.TYPES);
            //inline for (query_types, 0..) |ty, k| {
            //    // check if already exist
            //    comptime var dupe = false;
            //    comptime var j: usize = 0;
            //    while (j < borrows.count) : (j += 1) {
            //        if (borrows.types[j].ty == ty) {
            //            if (query_muts[k]) {
            //                borrows.types[j].mut = true;
            //            }
            //            if (!borrows.types[j].is_component) {
            //                @compileError("The same type is used in both world and archetypes! This is an error. Type: " ++ @typeName(borrows.types[j].ty));
            //            }
            //            dupe = true;
            //        }
            //    }
            //    if (!dupe) {
            //        // add because it doesn't exist already
            //        borrows.types[borrows.count].ty = ty;
            //        borrows.types[borrows.count].mut = query_muts[k];
            //        borrows.types[borrows.count].is_component = true;
            //        borrows.count += 1;
            //    }
            //}
        } else {
            @compileError("System arguments must be pointers.");
        }
    }
    return borrows;
}

/// Calls a system using the provided world's data.
/// Arguments of the system will be references to the world's fields during execution.
///
/// World should be a pointer to the world.
/// System should be a function. All arguments of this function should be pointers.
///
/// Generics cannot be used. For this, create a wrapping generic struct that will create
/// a concrete function.
//fn callSystem(world: anytype, comptime system: anytype, waitgroup: ?*WaitGroup) !void {
fn callSystem(world: anytype, comptime system: anytype, waitgroup: ?*WaitGroup) void {
    const fn_info = @typeInfo(@TypeOf(system));

    // check that the input is a function.
    if (fn_info != .@"fn") {
        @compileError("System must be a function.");
    }

    // get the ptr types of all the system args.
    comptime var types: [fn_info.@"fn".params.len]type = undefined;
    inline for (fn_info.@"fn".params, 0..) |arg, i| {
        const arg_type = arg.type orelse @compileError("Argument has no type, are you using a generic?");
        const arg_info = @typeInfo(arg_type);
        if (arg_info != .pointer) {
            @compileError("System arguments must be pointers. Got type: " ++ @typeName(arg_type));
        }
        types[i] = arg_info.pointer.child;
    }

    var world_pointers: std.meta.ArgsTuple(@TypeOf(system)) = undefined;
    inline for (types, 0..) |t, i| {
        // returns a pointer to a field of type t in world.
        const new_ptr = pointer_to_struct_type(t, world) orelse @panic("Provided world misses a field of the following type that the system requires: " ++ @typeName(t));
        world_pointers[i] = new_ptr;
    }

    @call(.auto, system, world_pointers);
    if (waitgroup) |w| {
        w.finish();
    }
}

/// Returns the number of fields inside of the provided type.
fn countFields(comptime types: anytype) usize {
    return types.len;
}

/// Converts a tuple pointers to a slice of the inner types.
fn innerTypesFromPointersTuple(comptime tuple: anytype) [countFields(tuple)]type {
    const tuple_fields = std.meta.fields(@TypeOf(tuple));

    comptime var user_types: [countFields(tuple)]type = undefined;
    inline for (tuple_fields, 0..) |field, i| {
        const field_type = @field(tuple, field.name);
        const field_info = @typeInfo(field_type);
        // We have a tuple of types, where the types are pointers to type
        if (field_info != .Pointer) {
            @compileError("Iter arguments must be tuple of pointers. Got " ++ @typeName(field_type));
        }
        user_types[i] = field_info.Pointer.child;
    }
    return user_types;
}

fn innerMutabilityFromPointersTuple(comptime tuple: anytype) [countFields(tuple)]bool {
    const tuple_fields = std.meta.fields(@TypeOf(tuple));

    comptime var user_types: [countFields(tuple)]bool = undefined;
    inline for (tuple_fields, 0..) |field, i| {
        const field_type = @field(tuple, field.name);
        const field_info = @typeInfo(field_type);
        // We have a tuple of types, where the types are pointers to type
        if (field_info != .Pointer) {
            @compileError("Iter arguments must be tuple of pointers. Got " ++ @typeName(field_type));
        }
        user_types[i] = !field_info.Pointer.is_const;
    }
    return user_types;
}

/// Returns a pointer to the first field of the provided runtime structure that has
/// the type Target, if any.
/// The structure should be a pointer to a struct.
fn pointer_to_struct_type(comptime Target: type, structure: anytype) ?*Target {
    //comptime const ptr_info = @typeInfo(@TypeOf(structure));
    //if (ptr_info != .Pointer) {
    //    @compileError("Expected a pointer to a struct.");
    //}

    //comptime const struct_info = @typeInfo(ptr_info.Pointer.child);
    const struct_info = @typeInfo(@TypeOf(structure.*));
    if (struct_info != .@"struct") {
        @compileError("Expected a struct.");
    }

    inline for (struct_info.@"struct".fields) |field| {
        if (field.type == Target) {
            return &@field(structure.*, field.name);
        }
    }
    return null;
}

fn bench_system(a: *const u64, b: *const i32, count: *const usize) void {
    var sum: u64 = 0;
    for (0..count.*) |i| {
        _ = i;
        sum += a.* + @as(u64, @intCast(b.*));
        benchmark.doNotOptimize(a.*);
    }
    benchmark.doNotOptimize(sum);
}
fn test_system(a: *u64, _: *const i32) void {
    a.* = 5;
}
fn test_system_empty() void {}
fn test_system2(a: *u64) void {
    a.* += 1;
}

fn TestGeneric(comptime T: type) type {
    return struct {
        fn test_generic(_: *T) void {}
    };
}

const TestWorld = struct {
    test_a: u64 = 0,
    test_b: i32 = 1,
    test_c: usize = 1000,
};

test "Basic system call from world data" {
    var world = TestWorld{};

    callSystem(&world, test_system, null);

    try std.testing.expect(world.test_a == 5);
}

test "Empty system" {
    var world = TestWorld{};

    callSystem(&world, test_system_empty, null);
}

test "Basic generic system" {
    var world = TestWorld{};

    callSystem(&world, TestGeneric(u64).test_generic, null);
}

test "Bench medium system" {
    const b = struct {
        fn bench(ctx: *benchmark.Context) void {
            var world = TestWorld{};

            while (ctx.runExplicitTiming()) {
                ctx.startTimer();
                callSystem(&world, bench_system, null);
                ctx.stopTimer();
            }
        }
    }.bench;
    benchmark.benchmark("medium system", b);
}

test "Dispatcher run seq" {
    var world = TestWorld{};

    const systems = .{ test_system, test_system2 };
    var dispatcher = Dispatcher(systems){};
    dispatcher.runSeq(&world);
}

test "Dispatcher run par" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;

    var world = TestWorld{};
    var thread_pool = ThreadPool{
        .allocator = std.testing.allocator,
        .threads = undefined,
        .ids = .{},
    };
    try thread_pool.init(.{ .allocator = std.testing.allocator });
    defer thread_pool.deinit();

    const systems = .{ test_system, test_system2 };
    var dispatcher = Dispatcher(systems){};
    try dispatcher.runPar(&world, &thread_pool);
}

test "Bench Dispatcher 100 systems seq" {
    const b = struct {
        fn bench(ctx: *benchmark.Context) void {
            var world = TestWorld{};
            const dispatch = Dispatcher(.{bench_system} ** 100){};

            while (ctx.runExplicitTiming()) {
                ctx.startTimer();
                dispatch.runSeq(&world);
                ctx.stopTimer();
            }
        }
    }.bench;
    benchmark.benchmark("dispatcher seq", b);
}

test "Bench Dispatcher 100 systems par" {
    //const THREAD_BUF_SIZE = 32 * 1024 * 1024;

    const b = struct {
        fn bench(ctx: *benchmark.Context) void {
            var world = TestWorld{};
            const dispatch = Dispatcher(.{bench_system} ** 100){};

            // 32MB
            //const mem = try std.testing.allocator.alloc(u8, THREAD_BUF_SIZE);
            //defer std.testing.allocator.free(mem);
            //var fixed = std.heap.FixedBufferAllocator.init(mem);
            //const alloc = fixed.allocator();
            const alloc = std.testing.allocator;
            //const alloc = std.heap.c_allocator;

            var thread_pool = ThreadPool{
                .allocator = alloc,
                .threads = undefined,
                .ids = .{},
            };
            thread_pool.init(.{ .allocator = alloc }) catch {
                @panic("Failed to create thread pool in test.");
            };
            defer thread_pool.deinit();

            while (ctx.runExplicitTiming()) {
                ctx.startTimer();
                dispatch.runPar(&world, &thread_pool) catch @panic("Failed to run parallel dispatcher");
                ctx.stopTimer();
            }
        }
    }.bench;
    benchmark.benchmark("dispatcher par", b);
}
