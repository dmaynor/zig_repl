const std = @import("std");
const State = @import("state.zig").State;
const Allocator = std.mem.Allocator;

pub const EvalResult = struct {
    output: []const u8,
    is_error: bool,
    allocator: Allocator,

    pub fn deinit(self: *const EvalResult) void {
        self.allocator.free(self.output);
    }
};

pub const Evaluator = struct {
    allocator: Allocator,
    tmp_path: []const u8,

    pub fn init(allocator: Allocator) !Evaluator {
        const ts = std.time.timestamp();
        const path = try std.fmt.allocPrint(allocator, "/tmp/zig_repl_{d}.zig", .{ts});
        return .{
            .allocator = allocator,
            .tmp_path = path,
        };
    }

    pub fn deinit(self: *Evaluator) void {
        // Clean up temp file
        std.fs.cwd().deleteFile(self.tmp_path) catch {};
        self.allocator.free(self.tmp_path);
    }

    pub fn evaluate(self: *Evaluator, state: *State, input: []const u8) !EvalResult {
        const trimmed = std.mem.trim(u8, input, " \t\n\r");
        if (trimmed.len == 0) {
            return EvalResult{
                .output = try self.allocator.dupe(u8, ""),
                .is_error = false,
                .allocator = self.allocator,
            };
        }

        // Determine if input is an expression that should be auto-printed
        const is_expr = isExpression(trimmed);

        if (is_expr) {
            // Wrap expression in auto-print block
            const wrapped = try std.fmt.allocPrint(
                self.allocator,
                "{{ const _repl_result = {s}; std.debug.print(\"{{any}}\\n\", .{{_repl_result}}); }}",
                .{trimmed},
            );
            defer self.allocator.free(wrapped);
            try state.addInput(wrapped);
        } else {
            try state.addInput(trimmed);
        }

        // Generate source
        const source = try state.generateSource();
        defer self.allocator.free(source);

        // Expressions are ephemeral — always remove after generating source.
        // They only exist for this single evaluation cycle.
        if (is_expr) {
            state.rollback();
        }

        // Write to temp file
        {
            const file = try std.fs.cwd().createFile(self.tmp_path, .{});
            defer file.close();
            try file.writeAll(source);
        }

        // Spawn zig run
        var child = std.process.Child.init(
            &.{ "zig", "run", self.tmp_path },
            self.allocator,
        );
        child.stdout_behavior = .Pipe;
        child.stderr_behavior = .Pipe;

        try child.spawn();

        // Collect output
        var stdout_buf: std.ArrayList(u8) = .{};
        defer stdout_buf.deinit(self.allocator);
        var stderr_buf: std.ArrayList(u8) = .{};
        defer stderr_buf.deinit(self.allocator);

        try child.collectOutput(self.allocator, &stdout_buf, &stderr_buf, 1024 * 1024);
        const term = try child.wait();

        const success = term == .Exited and term.Exited == 0;

        if (success) {
            // Combine stdout and stderr (debug.print goes to stderr)
            var combined: std.ArrayList(u8) = .{};
            defer combined.deinit(self.allocator);
            if (stdout_buf.items.len > 0) {
                try combined.appendSlice(self.allocator, stdout_buf.items);
            }
            if (stderr_buf.items.len > 0) {
                try combined.appendSlice(self.allocator, stderr_buf.items);
            }

            // Trim trailing newline for cleaner display
            var end = combined.items.len;
            while (end > 0 and combined.items[end - 1] == '\n') {
                end -= 1;
            }

            return EvalResult{
                .output = try self.allocator.dupe(u8, combined.items[0..end]),
                .is_error = false,
                .allocator = self.allocator,
            };
        } else {
            // Compilation failed — rollback state (only for non-expressions,
            // since expressions were already rolled back above)
            if (!is_expr) {
                state.rollback();
            }

            // Clean up error message: replace temp path with <repl>
            const cleaned = try cleanError(self.allocator, stderr_buf.items, self.tmp_path);

            return EvalResult{
                .output = cleaned,
                .is_error = true,
                .allocator = self.allocator,
            };
        }
    }

    fn cleanError(allocator: Allocator, err_text: []const u8, tmp_path: []const u8) ![]const u8 {
        var result: std.ArrayList(u8) = .{};
        defer result.deinit(allocator);

        var remaining = err_text;
        while (std.mem.indexOf(u8, remaining, tmp_path)) |idx| {
            try result.appendSlice(allocator, remaining[0..idx]);
            try result.appendSlice(allocator, "<repl>");
            remaining = remaining[idx + tmp_path.len ..];
        }
        try result.appendSlice(allocator, remaining);

        // Trim trailing whitespace
        var end = result.items.len;
        while (end > 0 and (result.items[end - 1] == '\n' or result.items[end - 1] == '\r' or result.items[end - 1] == ' ')) {
            end -= 1;
        }

        return try allocator.dupe(u8, result.items[0..end]);
    }

    /// Heuristic: treat input as an expression if it doesn't end with `;`
    /// and doesn't start with a declaration/control keyword.
    pub fn isExpression(input: []const u8) bool {
        // If it ends with semicolon, it's a statement
        if (input.len > 0 and input[input.len - 1] == ';') return false;

        // If it ends with closing brace, it's likely a block/definition
        if (input.len > 0 and input[input.len - 1] == '}') return false;

        const keywords = [_][]const u8{
            "const ",
            "var ",
            "fn ",
            "pub fn ",
            "pub const ",
            "pub var ",
            "if ",
            "if(",
            "while ",
            "while(",
            "for ",
            "for(",
            "switch ",
            "switch(",
            "return ",
            "return;",
            "break",
            "continue",
            "defer ",
            "try ",
        };

        for (&keywords) |kw| {
            if (std.mem.startsWith(u8, input, kw)) return false;
        }

        return true;
    }
};

// --- Tests ---

test "isExpression identifies expressions" {
    try std.testing.expect(Evaluator.isExpression("1 + 2"));
    try std.testing.expect(Evaluator.isExpression("x"));
    try std.testing.expect(Evaluator.isExpression("add(3, 4)"));
    try std.testing.expect(Evaluator.isExpression("@as(i32, 42)"));
}

test "isExpression rejects statements" {
    try std.testing.expect(!Evaluator.isExpression("const x: i32 = 42;"));
    try std.testing.expect(!Evaluator.isExpression("var y: i32 = 10;"));
    try std.testing.expect(!Evaluator.isExpression("fn foo() void {}"));
    try std.testing.expect(!Evaluator.isExpression("return 42;"));
    try std.testing.expect(!Evaluator.isExpression("if (true) {}"));
}

test "cleanError replaces temp path" {
    const allocator = std.testing.allocator;
    const result = try Evaluator.cleanError(
        allocator,
        "/tmp/zig_repl_123.zig:5:10: error: expected ';'\n",
        "/tmp/zig_repl_123.zig",
    );
    defer allocator.free(result);

    try std.testing.expect(std.mem.indexOf(u8, result, "<repl>:5:10: error: expected ';'") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "/tmp/") == null);
}
