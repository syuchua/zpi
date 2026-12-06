//! Minimal standalone Zig native plugin for Zpi (experimental C ABI v1).
const std = @import("std");
const abi = @import("zpi_abi.zig");

const alloc = std.heap.c_allocator;

const Instance = struct {
    live_ops: usize = 0,
    live_outputs: usize = 0,
};

const Operation = struct {
    owner: *Instance,
    name: []u8,
    canceled: bool = false,
};

const OwnedOutput = struct {
    owner: *Instance,
    text: []u8,
};

const name_prop = [_]abi.Entry{
    .{
        .key = abi.Span.fromSlice("type"),
        .value = .{ .tag = @backingInt(abi.Tag.string), .payload = .{ .span = abi.Span.fromSlice("string") } },
    },
};

const props_entries = [_]abi.Entry{
    .{
        .key = abi.Span.fromSlice("name"),
        .value = .{ .tag = @backingInt(abi.Tag.object), .payload = .{ .object = .{ .ptr = &name_prop, .len = name_prop.len } } },
    },
};

const root_schema = [_]abi.Entry{
    .{
        .key = abi.Span.fromSlice("type"),
        .value = .{ .tag = @backingInt(abi.Tag.string), .payload = .{ .span = abi.Span.fromSlice("object") } },
    },
    .{
        .key = abi.Span.fromSlice("properties"),
        .value = .{ .tag = @backingInt(abi.Tag.object), .payload = .{ .object = .{ .ptr = &props_entries, .len = props_entries.len } } },
    },
    .{
        .key = abi.Span.fromSlice("additionalProperties"),
        .value = .{ .tag = @backingInt(abi.Tag.bool), .payload = .{ .boolean = 0 } },
    },
};

fn create(host: *const abi.Host, out: *?*anyopaque) callconv(.c) i32 {
    if (host.abi_major != abi.abi_major or (host.capabilities & abi.cap_tools) == 0) return 1;
    const inst = alloc.create(Instance) catch return 2;
    inst.* = .{};
    out.* = inst;
    return 0;
}

fn shutdown(opaque_inst: ?*anyopaque) callconv(.c) i32 {
    const inst: *Instance = @ptrCast(@alignCast(opaque_inst orelse return 1));
    if (inst.live_ops != 0 or inst.live_outputs != 0) return 1;
    alloc.destroy(inst);
    return 0;
}

fn toolCount(opaque_inst: ?*anyopaque) callconv(.c) u32 {
    return if (opaque_inst != null) 1 else 0;
}

fn toolAt(opaque_inst: ?*anyopaque, index: u32, out: *abi.Tool) callconv(.c) i32 {
    if (opaque_inst == null or index != 0) return 1;
    out.* = .{
        .name = abi.Span.fromSlice("native_zig_hello"),
        .description = abi.Span.fromSlice("Return a greeting from a standalone Zig native plugin."),
        .parameters = .{
            .tag = @backingInt(abi.Tag.object),
            .payload = .{ .object = .{ .ptr = &root_schema, .len = root_schema.len } },
        },
    };
    return 0;
}

fn releaseOutput(opaque_out: ?*anyopaque) callconv(.c) void {
    const out_obj: *OwnedOutput = @ptrCast(@alignCast(opaque_out orelse return));
    out_obj.owner.live_outputs -= 1;
    alloc.free(out_obj.text);
    alloc.destroy(out_obj);
}

fn start(opaque_inst: ?*anyopaque, index: u32, call: *const abi.Call, out_op: *?*anyopaque) callconv(.c) i32 {
    const inst: *Instance = @ptrCast(@alignCast(opaque_inst orelse return 1));
    if (index != 0) return 1;

    var name_slice: []const u8 = "world";
    if (call.arguments.tag == @backingInt(abi.Tag.object)) {
        const obj = call.arguments.payload.object;
        if (obj.ptr) |ptr| {
            for (ptr[0..obj.len]) |entry| {
                const k = entry.key.asSlice() orelse continue;
                if (std.mem.eql(u8, k, "name") and entry.value.tag == @backingInt(abi.Tag.string)) {
                    if (entry.value.payload.span.asSlice()) |v| {
                        if (v.len > 0 and v.len <= 256) name_slice = v;
                    }
                    break;
                }
            }
        }
    }

    const op = alloc.create(Operation) catch return 2;
    const copied = alloc.dupe(u8, name_slice) catch {
        alloc.destroy(op);
        return 2;
    };
    op.* = .{ .owner = inst, .name = copied };
    inst.live_ops += 1;
    out_op.* = op;
    return 0;
}

fn poll(opaque_inst: ?*anyopaque, opaque_op: ?*anyopaque, out: *abi.Poll) callconv(.c) i32 {
    const inst: *Instance = @ptrCast(@alignCast(opaque_inst orelse return 1));
    const op: *Operation = @ptrCast(@alignCast(opaque_op orelse return 1));
    out.* = std.mem.zeroes(abi.Poll);
    if (op.canceled) {
        out.state = abi.poll_canceled;
        return 0;
    }
    const text = std.fmt.allocPrint(alloc, "Hello from Zig native plugin, {s}!", .{op.name}) catch return 2;
    const owned = alloc.create(OwnedOutput) catch {
        alloc.free(text);
        return 2;
    };
    owned.* = .{ .owner = inst, .text = text };
    inst.live_outputs += 1;
    out.state = abi.poll_complete;
    out.output = .{
        .value = .{ .tag = @backingInt(abi.Tag.string), .payload = .{ .span = abi.Span.fromSlice(text) } },
        .context = owned,
        .release = releaseOutput,
    };
    return 0;
}

fn cancel(_: ?*anyopaque, opaque_op: ?*anyopaque) callconv(.c) i32 {
    const op: *Operation = @ptrCast(@alignCast(opaque_op orelse return 1));
    op.canceled = true;
    return 0;
}

fn destroy(opaque_inst: ?*anyopaque, opaque_op: ?*anyopaque) callconv(.c) void {
    const inst: *Instance = @ptrCast(@alignCast(opaque_inst orelse return));
    const op: *Operation = @ptrCast(@alignCast(opaque_op orelse return));
    alloc.free(op.name);
    alloc.destroy(op);
    inst.live_ops -= 1;
}

const descriptor: abi.PluginTable = .{
    .abi_major = abi.abi_major,
    .abi_minor = abi.abi_minor,
    .struct_size = @sizeOf(abi.PluginTable),
    .reserved = 0,
    .required_capabilities = abi.cap_values | abi.cap_tools,
    .create = create,
    .shutdown = shutdown,
    .tool_count = toolCount,
    .tool_at = toolAt,
    .start = start,
    .poll = poll,
    .cancel = cancel,
    .destroy = destroy,
    .name = abi.Span.fromSlice("native-hello-zig"),
};

export fn zpi_plugin_descriptor_v1() ?*const abi.Header {
    return @ptrCast(&descriptor);
}
