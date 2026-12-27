//! Stock Zig is an identity transform. Tokenization recognizes the one new
//! modifier; every edit inside a selected function is anchored to an AST node.
const std = @import("std");
const Ast = std.zig.Ast;
const Index = Ast.Node.Index;
const Allocator = std.mem.Allocator;
const rt = "@import(\"ziggc\")";

const Edit = struct {
    start: usize,
    end: usize,
    text: []const u8,
    priority: u8 = 0,
    opens_at: usize = 0,
    fn before(_: void, a: Edit, b: Edit) bool {
        if (a.start == b.start and a.end == b.end and a.opens_at != b.opens_at) return a.opens_at > b.opens_at;
        return a.start < b.start or (a.start == b.start and (a.end < b.end or (a.end == b.end and a.priority < b.priority)));
    }
};
const Scope = struct {
    start: u32,
    end: u32,
    result: ?[]const u8,
    fn before(_: void, a: Scope, b: Scope) bool {
        return a.start < b.start or (a.start == b.start and a.end > b.end);
    }
};
const Lower = struct {
    a: Allocator,
    t: Ast,
    path: []const u8,
    prefix: []const u8,
    edits: std.ArrayList(Edit) = .empty,
    value_jumps: std.ArrayList(u32) = .empty,
    comptime_vars: std.ArrayList(struct { name: u32, end: u32 }) = .empty,
    fn fmt(l: *Lower, comptime format: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(l.a, format, args);
    }
    fn end(l: *Lower, tok: u32) usize {
        return l.t.tokenStart(tok) + l.t.tokenSlice(tok).len;
    }
    fn edit(l: *Lower, start: usize, stop: usize, s: []const u8) !void {
        try l.edits.append(l.a, .{ .start = start, .end = stop, .text = s });
    }
    fn insert(l: *Lower, pos: usize, s: []const u8) !void {
        try l.edit(pos, pos, s);
    }
    // Close nested wrappers from the inside out, even when their final
    // token is shared by a capture body, a store and a return.
    fn close(l: *Lower, node: Index, text: []const u8) !void {
        try l.insert(l.end(l.t.lastToken(node)), text);
        l.edits.items[l.edits.items.len - 1].opens_at = l.t.tokenStart(l.t.firstToken(node)) + 1;
    }
    fn diagnostic(l: *Lower, token: u32, message: []const u8) error{InvalidSource} {
        const loc = l.t.tokenLocation(0, token);
        std.debug.print("{s}:{d}:{d}: error: {s}\n", .{ l.path, loc.line + 1, loc.column + 1, message });
        return error.InvalidSource;
    }

    // Compute the instantiated return type without evaluating a recursive call.
    // A typed result argument gives literals and inferred errors their original
    // result location. Pin it in the caller before Zig evaluates any defers.
    fn enter(l: *Lower, proto: Ast.full.FnProto, body: Index) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(l.a);
        var args: std.Io.Writer.Allocating = .init(l.a);
        const frame = try l.fmt("{s}frame{d}", .{ l.prefix, proto.ast.fn_token });
        try out.writer.print(" var {s}: " ++ rt ++ ".Frame = undefined; {s}.enter(); defer {s}.leave(); ", .{ frame, frame, frame });
        var it = proto.iterate(&l.t);
        while (it.next()) |p| {
            const token = p.name_token orelse return l.diagnostic(proto.ast.fn_token, "gc fn requires named parameters");
            var name = l.t.tokenSlice(token);
            if (std.mem.eql(u8, name, "_")) {
                name = try l.fmt("{s}unused{d}", .{ l.prefix, token });
                try l.edit(l.t.tokenStart(token), l.end(token), name);
            }
            if (args.written().len != 0) try args.writer.writeAll(", ");
            try args.writer.writeAll(name);
            try out.writer.print("{s}.argument({s}); ", .{ frame, name });
        }
        try l.insert(l.end(l.t.firstToken(body)), out.written());
        return l.fmt(" {s}.result(@TypeOf({s}({s})), ", .{ frame, l.t.tokenSlice(proto.name_token.?), args.written() });
    }

    // Whether a valued break or continue can leave this body. Its result may
    // contain a local's edges, so those pins must outlive the local's slot.
    fn escapes(l: *Lower, body: Index) bool {
        var buf: [2]Index = undefined;
        const first = if (l.t.blockStatements(&buf, body) != null) l.t.nodeMainToken(body) else l.t.firstToken(body);
        for (l.value_jumps.items) |jump| {
            if (jump >= first and jump <= l.t.lastToken(body) and !l.targetsInnerBlock(jump, first)) return true;
        }
        return false;
    }
    fn targetsInnerBlock(l: *Lower, jump: u32, first: u32) bool {
        if (l.t.tokenTag(jump + 1) != .colon) return false;
        const label = l.t.tokenSlice(jump + 2);
        var depth: usize = 0;
        var tok = jump;
        while (tok > first) : (tok -= 1) switch (l.t.tokenTag(tok)) {
            .r_brace => depth += 1,
            .l_brace => if (depth != 0) {
                depth -= 1;
            } else if (l.t.tokenTag(tok - 1) == .colon and std.mem.eql(u8, l.t.tokenSlice(tok - 2), label)) return true,
            else => {},
        };
        return false;
    }
    fn mayPin(l: *Lower, first: u32, stop: u32) bool {
        const tags = l.t.tokens.items(.tag)[first..stop];
        return std.mem.indexOfScalar(std.zig.Token.Tag, tags, .l_paren) != null or
            std.mem.indexOfScalar(std.zig.Token.Tag, tags, .keyword_break) != null;
    }
    // Bound temporaries to one iteration, including after a continue.
    fn loopScope(l: *Lower, body: Index) !void {
        var buf: [2]Index = undefined;
        if (l.t.blockStatements(&buf, body) == null or l.escapes(body)) return;
        const brace = l.t.nodeMainToken(body);
        if (!l.mayPin(brace, l.t.lastToken(body))) return;
        const mark = try l.fmt("{s}loop{d}", .{ l.prefix, brace });
        try l.insert(l.end(brace), try l.fmt(" const {s} = " ++ rt ++ ".tempMark(); defer " ++ rt ++ ".finishTemps({s}); ", .{ mark, mark }));
    }
    fn isComptimeVar(l: *Lower, token: u32) bool {
        for (l.comptime_vars.items) |v| {
            if (token > v.name and token <= v.end and std.mem.eql(u8, l.t.tokenSlice(token), l.t.tokenSlice(v.name))) return true;
        }
        return false;
    }

    fn bind(l: *Lower, name_token: u32, pos: usize, block: Index) !void {
        const name = l.t.tokenSlice(name_token);
        if (std.mem.eql(u8, name, "_")) return;
        const can_escape = l.escapes(block);
        const slot = try l.fmt("{s}slot{d}", .{ l.prefix, name_token });
        try l.insert(pos, try l.fmt(" var {s}: " ++ rt ++ ".Slot = undefined; {s}.bind(&{s}); defer {s}.unbind(@TypeOf({s}), {}); ", .{ slot, slot, name, slot, name, can_escape }));
    }
    fn captures(l: *Lower, first: u32, body: Index) !void {
        var buf: [2]Index = undefined;
        const t = l.t;
        const block = t.blockStatements(&buf, body) != null;
        const pos = if (block) l.end(t.nodeMainToken(body)) else t.tokenStart(t.firstToken(body));
        const statement = switch (t.nodeTag(body)) {
            .assign, .assign_add, .assign_sub, .assign_mul, .assign_div, .assign_mod, .assign_bit_and, .assign_bit_or, .assign_bit_xor, .assign_shl, .assign_shr, .assign_add_wrap, .assign_sub_wrap, .assign_mul_wrap, .assign_add_sat, .assign_sub_sat, .assign_mul_sat, .assign_shl_sat, .@"return", .@"break", .@"continue" => true,
            else => false,
        };
        const label = try l.fmt("{s}capture{d}", .{ l.prefix, first });
        const first_edit = l.edits.items.len;
        if (!block) try l.insert(pos, if (statement) "({ " else try l.fmt("({s}: {{ ", .{label}));
        var tok = first;
        while (t.tokenTag(tok) != .pipe) : (tok += 1) {
            if (t.tokenTag(tok) == .identifier) try l.bind(tok, pos, body);
        }
        if (!block) {
            if (!statement) try l.insert(pos, try l.fmt("break :{s} ", .{label}));
            for (l.edits.items[first_edit..]) |*e| e.priority = 1;
            try l.close(body, "; })");
        }
    }
    fn bodyNode(l: *Lower, node: Index, result: []const u8) !void {
        const t = l.t;
        var buf: [2]Index = undefined;
        if (t.blockStatements(&buf, node)) |stmts| for (stmts) |stmt| {
            const decl = t.fullVarDecl(stmt);
            if (decl) |v| if (v.comptime_token != null) continue;
            const semi = t.lastToken(stmt) + 1;
            if (t.tokenTag(semi) != .semicolon) continue;
            switch (t.nodeTag(stmt)) {
                .assign, .call, .call_comma, .call_one, .call_one_comma, .@"try" => {},
                else => if (decl == null) continue,
            }
            // An ordinary scalar store introduces no runtime calls or
            // temporaries. Only expressions that can produce temps get a mark.
            const needs_mark = l.mayPin(t.firstToken(stmt), semi);
            const mark = try l.fmt("{s}mark{d}", .{ l.prefix, semi });
            if (needs_mark) {
                try l.insert(t.tokenStart(t.firstToken(stmt)), try l.fmt("const {s} = " ++ rt ++ ".tempMark(); ", .{mark}));
                l.edits.items[l.edits.items.len - 1].priority = 2;
            }
            if (decl) |v| {
                const name_token = v.ast.mut_token + 1;
                if (v.ast.init_node.unwrap()) |n| {
                    if (std.mem.eql(u8, t.getNodeSource(n), "undefined")) {
                        const name = t.tokenSlice(name_token);
                        try l.insert(l.end(semi), try l.fmt(" if (comptime " ++ rt ++ ".needsRoot(@TypeOf({s}))) @compileError(\"initialize pointer-bearing gc fn locals before binding\"); ", .{name}));
                    } else try l.bind(name_token, l.end(semi), node);
                }
            }
            if (needs_mark) try l.insert(l.end(semi), try l.fmt(" " ++ rt ++ ".finishTemps({s}); ", .{mark}));
        };
        if (t.builtinCallParams(&buf, node) != null) {
            const tok = t.nodeMainToken(node);
            const name = t.tokenSlice(tok);
            if (std.mem.eql(u8, name, "@memcpy")) try l.edit(t.tokenStart(tok), l.end(tok), rt ++ ".copy");
            if (std.mem.eql(u8, name, "@memset")) try l.edit(t.tokenStart(tok), l.end(tok), rt ++ ".fill");
            inline for (.{ "@atomicStore", "@atomicRmw", "@cmpxchgWeak", "@cmpxchgStrong" }) |atomic| {
                if (std.mem.eql(u8, name, atomic)) return l.diagnostic(tok, "use a synchronized Zig helper for atomic mutations in a gc fn");
            }
        }
        var call_buf: [1]Index = undefined;
        if (t.fullCall(&call_buf, node)) |call| {
            // Hold typed borrows evaluated before later argument side effects.
            // Contextual literals and result-location builtins keep the callee's
            // expected type. Allocations and gc fn returns already own a temp.
            for (call.ast.params) |arg| switch (t.nodeTag(arg)) {
                .identifier, .field_access, .array_access, .unwrap_optional, .deref => {
                    try l.insert(t.tokenStart(t.firstToken(arg)), rt ++ ".held(");
                    l.edits.items[l.edits.items.len - 1].priority = 2;
                    try l.close(arg, ")");
                },
                else => {},
            };
        }
        if (t.fullIf(node)) |v| if (v.payload_token) |tok| try l.captures(tok, v.ast.then_expr);
        if (t.fullWhile(node)) |v| {
            if (v.payload_token) |tok| try l.captures(tok, v.ast.then_expr);
            try l.loopScope(v.ast.then_expr);
        }
        if (t.fullFor(node)) |v| {
            try l.captures(v.payload_token, v.ast.then_expr);
            try l.loopScope(v.ast.then_expr);
        }
        if (t.fullSwitchCase(node)) |v| if (v.payload_token) |tok| try l.captures(tok, v.ast.target_expr);
        if (t.nodeTag(node) == .@"return" and t.nodeData(node).opt_node.unwrap() != null) {
            try l.insert(l.end(t.nodeMainToken(node)), result);
            try l.close(node, ")");
            return;
        }
        if (t.nodeTag(node) == .@"break") {
            // A borrow must survive defers between evaluation and binding
            // of a labeled block result, even if it has no named local.
            if (t.nodeData(node).opt_token_and_opt_node[1].unwrap()) |value| switch (t.nodeTag(value)) {
                .identifier, .field_access, .array_access, .unwrap_optional, .deref => {
                    try l.insert(t.tokenStart(t.firstToken(value)), rt ++ ".held(");
                    try l.close(value, ")");
                },
                else => {},
            };
        }
        const op = switch (t.nodeTag(node)) {
            .assign => ".assign(&(",
            .assign_add => ".addAssign(&(",
            .assign_sub => ".subAssign(&(",
            .assign_destructure => return l.diagnostic(t.nodeMainToken(node), "split destructuring stores in a gc fn"),
            else => return,
        };
        const pair = t.nodeData(node).node_and_node;
        if (std.mem.eql(u8, t.getNodeSource(pair[0]), "_")) return;
        if (t.nodeTag(pair[0]) == .identifier and l.isComptimeVar(t.firstToken(pair[0]))) return;
        const eq = t.nodeMainToken(node);
        try l.insert(t.tokenStart(t.firstToken(pair[0])), try std.mem.concat(l.a, u8, &.{ rt, op }));
        l.edits.items[l.edits.items.len - 1].priority = 3;
        try l.edit(t.tokenStart(eq), l.end(eq), "),");
        try l.close(node, ")");
    }
};

fn lower(a: Allocator, path: []const u8, src: [:0]u8) ![]const u8 {
    var tokens = std.zig.Tokenizer.init(src);
    var marked: std.AutoHashMapUnmanaged(usize, void) = .empty;
    var previous = tokens.next();
    while (previous.tag != .eof) {
        const tok = tokens.next();
        if (tok.tag == .keyword_fn and previous.tag == .identifier and std.mem.eql(u8, src[previous.loc.start..previous.loc.end], "gc")) {
            try marked.put(a, tok.loc.start, {});
            @memset(src[previous.loc.start..previous.loc.end], ' ');
        }
        previous = tok;
    }
    if (marked.count() == 0) return src;
    const t = try Ast.parse(a, src, .{});
    if (t.errors.len != 0) {
        for (t.errors) |e| {
            var message: std.Io.Writer.Allocating = .init(a);
            try t.renderError(e, &message.writer);
            const loc = t.tokenLocation(0, e.token);
            std.debug.print("{s}:{d}:{d}: error: {s}\n", .{ path, loc.line + 1, loc.column + 1 + t.errorOffset(e), message.written() });
        }
        return error.InvalidSource;
    }
    var prefix: []const u8 = "__zgc_";
    while (std.mem.indexOf(u8, src, prefix) != null) prefix = try std.mem.concat(a, u8, &.{ prefix, "x" });
    var l = Lower{ .a = a, .t = t, .path = path, .prefix = prefix };
    var scopes: std.ArrayList(Scope) = .empty;
    for (1..t.nodes.len) |i| {
        const n: Index = @fromBackingInt(@intCast(i));
        var buf: [2]Index = undefined;
        if (t.blockStatements(&buf, n)) |stmts| for (stmts) |stmt| {
            const decl = t.fullVarDecl(stmt) orelse continue;
            if (decl.comptime_token != null) try l.comptime_vars.append(a, .{ .name = decl.ast.mut_token + 1, .end = t.lastToken(n) });
        };
        switch (t.nodeTag(n)) {
            .@"break", .@"continue" => if (t.nodeData(n).opt_token_and_opt_node[1].unwrap() != null) try l.value_jumps.append(a, t.nodeMainToken(n)),
            else => {},
        }
        if (t.nodeTag(n) == .fn_decl) {
            const proto = t.fullFnProto(buf[0..1], n).?;
            const body = t.nodeData(n).node_and_node[1];
            const managed = marked.remove(t.tokenStart(proto.ast.fn_token));
            const result = if (managed) try l.enter(proto, body) else null;
            try scopes.append(a, .{ .start = t.firstToken(body), .end = t.lastToken(body), .result = result });
        } else if (t.nodeTag(n) == .@"comptime" or t.fullContainerDecl(&buf, n) != null) {
            try scopes.append(a, .{ .start = t.firstToken(n), .end = t.lastToken(n), .result = null });
        }
    }
    if (marked.count() != 0) {
        var it = marked.keyIterator();
        const pos = it.next().?.*;
        for (t.tokens.items(.start), 0..) |start, i| if (start == pos) return l.diagnostic(@intCast(i), "gc fn requires a function body");
    }
    const enabled = try a.alloc(?[]const u8, t.tokens.len);
    @memset(enabled, null);
    std.mem.sort(Scope, scopes.items, {}, Scope.before);
    for (scopes.items) |s| @memset(enabled[s.start .. s.end + 1], s.result);
    for (1..t.nodes.len) |i| {
        const n: Index = @fromBackingInt(@intCast(i));
        if (enabled[t.nodeMainToken(n)]) |result| try l.bodyNode(n, result);
    }
    std.mem.sort(Edit, l.edits.items, {}, Edit.before);
    var out: std.Io.Writer.Allocating = .init(a);
    var pos: usize = 0;
    for (l.edits.items) |e| {
        std.debug.assert(pos <= e.start);
        try out.writer.writeAll(src[pos..e.start]);
        try out.writer.writeAll(e.text);
        pos = e.end;
    }
    try out.writer.writeAll(src[pos..]);
    return out.written();
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var args = try init.minimal.args.iterateAllocator(a);
    _ = args.skip();
    const arg = args.next() orelse return usage();
    const pretty = std.mem.eql(u8, arg, "--pretty");
    const path = if (pretty) args.next() orelse return usage() else arg;
    const dest = args.next() orelse return usage();
    if (args.next() != null) return usage();
    const input = try std.Io.Dir.cwd().readFileAllocOptions(init.io, path, a, .limited(std.math.maxInt(u32)), .of(u8), 0);
    const out = lower(a, path, input) catch |err| switch (err) {
        error.InvalidSource => std.process.exit(1),
        else => return err,
    };
    const bytes = if (pretty) try (try Ast.parse(a, try a.dupeSentinel(u8, out, 0), .{})).renderAlloc(a) else out;
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = dest, .data = bytes });
}
fn usage() error{InvalidArguments} {
    std.debug.print("usage: zgc [--pretty] INPUT.zgc OUTPUT.zig\n", .{});
    return error.InvalidArguments;
}
