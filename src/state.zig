const std = @import("std");
const Allocator = std.mem.Allocator;

pub const State = struct {
    allocator: Allocator,
    top_decls: std.ArrayList([]const u8),
    body_lines: std.ArrayList([]const u8),
    /// Tracks whether the last addInput went to top_decls (true) or body_lines (false)
    last_was_top_level: bool = false,

    pub fn init(allocator: Allocator) State {
        return .{
            .allocator = allocator,
            .top_decls = .{},
            .body_lines = .{},
        };
    }

    pub fn deinit(self: *State) void {
        for (self.top_decls.items) |item| {
            self.allocator.free(item);
        }
        self.top_decls.deinit(self.allocator);
        for (self.body_lines.items) |item| {
            self.allocator.free(item);
        }
        self.body_lines.deinit(self.allocator);
    }

    /// Classify input and append to the appropriate zone.
    pub fn addInput(self: *State, line: []const u8) !void {
        const duped = try self.allocator.dupe(u8, line);
        errdefer self.allocator.free(duped);

        if (isTopLevel(line)) {
            try self.top_decls.append(self.allocator, duped);
            self.last_was_top_level = true;
        } else {
            try self.body_lines.append(self.allocator, duped);
            self.last_was_top_level = false;
        }
    }

    /// Remove the last added input (used on compile failure).
    pub fn rollback(self: *State) void {
        if (self.last_was_top_level) {
            if (self.top_decls.items.len > 0) {
                const removed = self.top_decls.pop().?;
                self.allocator.free(removed);
            }
        } else {
            if (self.body_lines.items.len > 0) {
                const removed = self.body_lines.pop().?;
                self.allocator.free(removed);
            }
        }
    }

    /// Clear all accumulated state.
    pub fn reset(self: *State) void {
        for (self.top_decls.items) |item| {
            self.allocator.free(item);
        }
        self.top_decls.clearRetainingCapacity();
        for (self.body_lines.items) |item| {
            self.allocator.free(item);
        }
        self.body_lines.clearRetainingCapacity();
    }

    /// Generate the full .zig source file from accumulated state.
    pub fn generateSource(self: *const State) ![]const u8 {
        var buf: std.ArrayList(u8) = .{};
        defer buf.deinit(self.allocator);
        var writer = buf.writer(self.allocator);

        try writer.writeAll("const std = @import(\"std\");\n");

        // Top-level declarations
        for (self.top_decls.items) |decl| {
            try writer.writeAll(decl);
            try writer.writeByte('\n');
        }

        try writer.writeAll("\npub fn main() !void {\n");

        // Body lines — also suppress unused variable warnings
        for (self.body_lines.items) |line| {
            try writer.writeAll("    ");
            try writer.writeAll(line);
            try writer.writeByte('\n');

            // If this is a const/var declaration, add `_ = &name;` to suppress unused warnings
            if (extractBindingName(line)) |name| {
                try writer.writeAll("    _ = &");
                try writer.writeAll(name);
                try writer.writeAll(";\n");
            }
        }

        try writer.writeAll("}\n");

        return try self.allocator.dupe(u8, buf.items);
    }

    /// Extract the variable name from a const/var declaration line.
    /// E.g. "const x: i32 = 42;" -> "x", "var y = 10;" -> "y"
    fn extractBindingName(line: []const u8) ?[]const u8 {
        const trimmed = std.mem.trim(u8, line, " \t");
        var rest: []const u8 = undefined;

        if (std.mem.startsWith(u8, trimmed, "const ")) {
            rest = trimmed["const ".len..];
        } else if (std.mem.startsWith(u8, trimmed, "var ")) {
            rest = trimmed["var ".len..];
        } else {
            return null;
        }

        // Find end of identifier: first non-alphanumeric/underscore char
        var end: usize = 0;
        for (rest) |c| {
            if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_') {
                end += 1;
            } else {
                break;
            }
        }
        if (end == 0) return null;
        return rest[0..end];
    }

    /// Classification heuristic: determine if input is a top-level declaration.
    pub fn isTopLevel(line: []const u8) bool {
        const trimmed = std.mem.trim(u8, line, " \t");

        // fn / pub fn -> top-level
        if (std.mem.startsWith(u8, trimmed, "fn ") or std.mem.startsWith(u8, trimmed, "pub fn ")) {
            return true;
        }

        // pub const / pub var with struct/enum/union -> top-level
        if (std.mem.startsWith(u8, trimmed, "pub const ") or std.mem.startsWith(u8, trimmed, "pub var ")) {
            if (containsTypeDef(trimmed)) return true;
        }

        // const with struct/enum/union definition -> top-level
        if (std.mem.startsWith(u8, trimmed, "const ")) {
            if (containsTypeDef(trimmed)) return true;
        }

        // @import statements as top-level
        if (std.mem.startsWith(u8, trimmed, "const ") and std.mem.indexOf(u8, trimmed, "@import(") != null) {
            return true;
        }

        return false;
    }

    fn containsTypeDef(line: []const u8) bool {
        if (std.mem.indexOf(u8, line, "= struct") != null) return true;
        if (std.mem.indexOf(u8, line, "= enum") != null) return true;
        if (std.mem.indexOf(u8, line, "= union") != null) return true;
        return false;
    }
};

// --- Tests ---

test "isTopLevel identifies function declarations" {
    try std.testing.expect(State.isTopLevel("fn add(a: i32, b: i32) i32 { return a + b; }"));
    try std.testing.expect(State.isTopLevel("pub fn foo() void {}"));
}

test "isTopLevel identifies struct/enum/union declarations" {
    try std.testing.expect(State.isTopLevel("const Point = struct { x: f64, y: f64 };"));
    try std.testing.expect(State.isTopLevel("const Color = enum { red, green, blue };"));
}

test "isTopLevel identifies imports" {
    try std.testing.expect(State.isTopLevel("const math = @import(\"std\").math;"));
}

test "isTopLevel rejects body statements" {
    try std.testing.expect(!State.isTopLevel("const x: i32 = 42;"));
    try std.testing.expect(!State.isTopLevel("var y: i32 = 10;"));
    try std.testing.expect(!State.isTopLevel("x + y"));
    try std.testing.expect(!State.isTopLevel("std.debug.print(\"hello\", .{});"));
}

test "addInput classifies correctly" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();

    try state.addInput("fn add(a: i32, b: i32) i32 { return a + b; }");
    try state.addInput("const x: i32 = 42;");
    try state.addInput("const Point = struct { x: f64, y: f64 };");

    try std.testing.expectEqual(@as(usize, 2), state.top_decls.items.len);
    try std.testing.expectEqual(@as(usize, 1), state.body_lines.items.len);
}

test "rollback removes last added input" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();

    try state.addInput("const x: i32 = 42;");
    try std.testing.expectEqual(@as(usize, 1), state.body_lines.items.len);

    state.rollback();
    try std.testing.expectEqual(@as(usize, 0), state.body_lines.items.len);
}

test "reset clears all state" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();

    try state.addInput("fn foo() void {}");
    try state.addInput("const x: i32 = 42;");

    state.reset();
    try std.testing.expectEqual(@as(usize, 0), state.top_decls.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.body_lines.items.len);
}

test "generateSource produces valid structure" {
    var state = State.init(std.testing.allocator);
    defer state.deinit();

    try state.addInput("fn add(a: i32, b: i32) i32 { return a + b; }");
    try state.addInput("const x: i32 = 42;");

    const source = try state.generateSource();
    defer std.testing.allocator.free(source);

    try std.testing.expect(std.mem.indexOf(u8, source, "const std = @import(\"std\");") != null);
    try std.testing.expect(std.mem.indexOf(u8, source, "fn add(") != null);
    try std.testing.expect(std.mem.indexOf(u8, source, "pub fn main() !void {") != null);
    try std.testing.expect(std.mem.indexOf(u8, source, "    const x: i32 = 42;") != null);
}
