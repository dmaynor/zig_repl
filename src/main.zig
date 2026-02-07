const std = @import("std");
const State = @import("state.zig").State;
const Evaluator = @import("evaluator.zig").Evaluator;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var state = State.init(allocator);
    defer state.deinit();

    var evaluator = try Evaluator.init(allocator);
    defer evaluator.deinit();

    const stdin_file = std.fs.File.stdin();
    const stdout_file = std.fs.File.stdout();

    // Banner
    try stdout_file.writeAll("Zig REPL v0.1.0 (compile-and-run)\n");
    try stdout_file.writeAll("Type :help for commands, :q to quit.\n\n");

    var history: std.ArrayList([]const u8) = .{};
    defer {
        for (history.items) |item| {
            allocator.free(item);
        }
        history.deinit(allocator);
    }

    while (true) {
        try stdout_file.writeAll("zig> ");

        // Read input, handling multi-line
        const input = readLine(stdin_file, allocator) catch |err| {
            if (err == error.EndOfStream) break;
            return err;
        };

        if (input == null) break;
        const line = input.?;
        defer allocator.free(line);

        const trimmed = std.mem.trim(u8, line, " \t\n\r");
        if (trimmed.len == 0) continue;

        // Multi-line: check brace/paren balance
        var full_input: std.ArrayList(u8) = .{};
        defer full_input.deinit(allocator);
        try full_input.appendSlice(allocator, trimmed);

        var depth: i32 = 0;
        for (trimmed) |c| {
            if (c == '{' or c == '(') depth += 1;
            if (c == '}' or c == ')') depth -= 1;
        }

        while (depth > 0) {
            try stdout_file.writeAll("...  ");

            const cont_line = readLine(stdin_file, allocator) catch |err| {
                if (err == error.EndOfStream) break;
                return err;
            };
            if (cont_line == null) break;
            const cl = cont_line.?;
            defer allocator.free(cl);

            const ct = std.mem.trim(u8, cl, " \t\n\r");
            try full_input.appendSlice(allocator, " ");
            try full_input.appendSlice(allocator, ct);

            for (ct) |c| {
                if (c == '{' or c == '(') depth += 1;
                if (c == '}' or c == ')') depth -= 1;
            }
        }

        const final_input = full_input.items;

        // Save to history
        const hist_copy = try allocator.dupe(u8, final_input);
        try history.append(allocator, hist_copy);

        // Command dispatch
        if (final_input.len > 0 and final_input[0] == ':') {
            const should_quit = try handleCommand(final_input, &state, stdout_file, allocator);
            if (should_quit) break;
            continue;
        }

        // Evaluate
        const result = evaluator.evaluate(&state, final_input) catch |err| {
            var err_buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&err_buf, "Internal error: {}\n", .{err}) catch "Internal error\n";
            stdout_file.writeAll(msg) catch {};
            continue;
        };
        defer result.deinit();

        if (result.output.len > 0) {
            if (result.is_error) {
                try stdout_file.writeAll("Error:\n");
                try stdout_file.writeAll(result.output);
                try stdout_file.writeAll("\n");
            } else {
                try stdout_file.writeAll(result.output);
                try stdout_file.writeAll("\n");
            }
        }
    }

    try stdout_file.writeAll("Goodbye!\n");
}

/// Read a single line from stdin. Returns null on EOF.
fn readLine(file: std.fs.File, allocator: std.mem.Allocator) !?[]const u8 {
    var buf: std.ArrayList(u8) = .{};
    defer buf.deinit(allocator);

    var byte: [1]u8 = undefined;
    while (true) {
        const n = file.read(&byte) catch |err| {
            if (buf.items.len > 0) break;
            return err;
        };
        if (n == 0) {
            // EOF
            if (buf.items.len > 0) break;
            return null;
        }
        if (byte[0] == '\n') break;
        try buf.append(allocator, byte[0]);
    }

    return try allocator.dupe(u8, buf.items);
}

/// Handle REPL commands. Returns true if the REPL should quit.
fn handleCommand(input: []const u8, state: *State, stdout_file: std.fs.File, allocator: std.mem.Allocator) !bool {
    if (std.mem.eql(u8, input, ":quit") or std.mem.eql(u8, input, ":q")) {
        return true;
    }

    if (std.mem.eql(u8, input, ":reset")) {
        state.reset();
        try stdout_file.writeAll("State cleared.\n");
        return false;
    }

    if (std.mem.eql(u8, input, ":show")) {
        const source = try state.generateSource();
        defer allocator.free(source);
        try stdout_file.writeAll("--- Generated Source ---\n");
        try stdout_file.writeAll(source);
        try stdout_file.writeAll("--- End ---\n");
        return false;
    }

    if (std.mem.eql(u8, input, ":help")) {
        try stdout_file.writeAll(
            \\Commands:
            \\  :help   - Show this help message
            \\  :quit   - Exit the REPL (also :q)
            \\  :reset  - Clear all accumulated state
            \\  :show   - Display the current generated source
            \\
            \\Enter Zig expressions or statements. Expressions without ';'
            \\are automatically printed. Functions and type definitions are
            \\added to the top level.
            \\
        );
        return false;
    }

    // Unknown command
    try stdout_file.writeAll("Unknown command: ");
    try stdout_file.writeAll(input);
    try stdout_file.writeAll("\n");
    return false;
}
