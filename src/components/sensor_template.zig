//! A small Jinja2-subset template engine matching Moonraker's config Jinja
//! environment (`template.py`: `jinja2.Environment('{%', '%}', '{', '}')`):
//!
//!   * `{% ... %}`  statements   (set, do, if/elif/else/endif, for/else/endfor, raw)
//!   * `{ ... }`    expressions   (rendered into the output text)
//!   * `{# ... #}`  comments
//!
//! A `-` inside a delimiter (`{%-`, `-}`) strips the whitespace outside it.
//!
//! `Template.init` parses the statement structure and checks the syntax of
//! every expression (a malformed template fails there, like Moonraker's
//! `config.gettemplate`). `Template.render` serves the MQTT sensors: it
//! provides `payload` and a `set_result(name, value)` callable that records
//! numeric measurements, and discards the text. Expressions are parsed again
//! and evaluated on each render.
//!
//! This is not full Jinja: inheritance, macros, imports and the sandbox are
//! missing. It implements the language subset Moonraker realistically uses.
//! Tuple and attribute targets, block `set`, changing a list in place, and the
//! filters that lay out text (`indent`, `wordwrap`, `batch`, `groupby`) are among
//! what is missing. Render state lives in an arena per render; a template keeps
//! only its source and statement tree.

const std = @import("std");
const confighelper = @import("../config/confighelper.zig");
const jv = @import("../json/value.zig");
const unicode_case = @import("../util/unicode_case.zig");
const python_float = @import("../util/python_float.zig");
const rounding = @import("../util/rounding.zig");
const sort_strings = @import("../util/sort_strings.zig");
const Value = std.json.Value;
// JSON numbers cannot be empty. Use this render-only sentinel for missing
// keys, keeping explicit JSON null distinct. Never pass it to native calls.
const missing_value: Value = .{ .number_string = "" };
fn missing(v: Value) bool {
    return v == .number_string and v.number_string.len == 0;
}

pub const RenderError = error{ ParseError, EvalError, OutOfMemory };

/// Native calls receive render-scoped arguments and return render-scoped values.
pub const Native = struct {
    ctx: *anyopaque,
    call: *const fn (*anyopaque, []const u8, []const Value, std.json.ObjectMap, std.mem.Allocator) RenderError!Value,
    /// The variable whose `__setitem__` is a native call. Its map needs capacity
    /// even when it is empty.
    dict: []const u8 = "",
};

/// Temporary render storage stays on the bounded handler stack.
const max_render_bytes = 64 * 1024;
/// Counts executed nodes, loop iterations and expression operands per render.
const max_render_steps = 10_000;

// ===========================================================================
// Public API
// ===========================================================================

/// A parsed template. Owns a copy of its source and its statement tree.
pub const Template = struct {
    arena: std.heap.ArenaAllocator,
    nodes: []const Node,

    pub fn init(gpa: std.mem.Allocator, src: []const u8) RenderError!Template {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const nodes = try parse(a, try a.dupe(u8, src));
        return .{ .arena = arena, .nodes = nodes };
    }

    pub fn deinit(self: *Template) void {
        self.arena.deinit();
    }

    /// Caller owns the text, stripped of surrounding whitespace as template.py
    /// does. Evaluation and output are bounded. Variables are borrowed and stay
    /// as they are, but a native `__setitem__` replaces entries of its object.
    pub fn renderText(self: *const Template, alloc: std.mem.Allocator, vars: std.json.ObjectMap, native: ?Native) RenderError![]const u8 {
        var storage: [max_render_bytes]u8 = undefined;
        var bounded = std.heap.FixedBufferAllocator.init(&storage);
        const scratch = bounded.allocator();
        var scope: Scope = .{};
        var ctx = Ctx{ .arena = scratch, .scope = &scope, .out = null, .native = native, .dict = if (native) |n| vars.get(n.dict) orelse .null else .null };
        var it = vars.iterator();
        while (it.next()) |entry| try scope.vars.put(scratch, entry.key_ptr.*, entry.value_ptr.*);
        var output: [max_render_bytes]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&output);
        try exec(&ctx, self.nodes, &writer);
        return alloc.dupe(u8, unicode_case.trim(writer.buffered()));
    }

    /// Execute with `payload` and `set_result`, recording measurements into
    /// `out` as `.integer` or `.float` under their names. Only results enter
    /// `arena`; temporary evaluation uses at most `max_render_bytes` and
    /// `max_render_steps`.
    pub fn render(self: *const Template, arena: std.mem.Allocator, payload: []const u8, out: *std.json.ObjectMap) RenderError!void {
        var storage: [max_render_bytes]u8 = undefined;
        var bounded = std.heap.FixedBufferAllocator.init(&storage);
        const scratch = bounded.allocator();
        var results: std.json.ObjectMap = .empty;
        var scope: Scope = .{};
        var ctx = Ctx{ .arena = scratch, .scope = &scope, .out = &results };
        try scope.vars.put(scratch, "payload", .{ .string = payload });
        var sink = std.Io.Writer.Discarding.init(&.{});
        try exec(&ctx, self.nodes, &sink.writer);
        var it = results.iterator();
        while (it.next()) |entry| try out.put(arena, try arena.dupe(u8, entry.key_ptr.*), entry.value_ptr.*);
    }
};

// ===========================================================================
// AST
// ===========================================================================

const Node = union(enum) {
    text: []const u8,
    output: []const u8, // expression source
    set: struct { name: []const u8, expr: []const u8 },
    expr_stmt: []const u8, // bare expression (side effects, e.g. set_result)
    if_: struct { branches: []Branch, else_body: ?[]Node },
    for_: struct { vars: [2][]const u8, nvars: u8, seq: []const u8, body: []Node, else_body: ?[]Node },
};

const Branch = struct { cond: []const u8, body: []Node };

// ===========================================================================
// Tokenizer and parser, which build the AST
// ===========================================================================

const Token = union(enum) {
    text: []const u8,
    output: []const u8, // inner of { ... }
    stmt: []const u8, // inner of {% ... %}
};

/// `depth` counts open if/for blocks; parsing rejects nesting past `Ctx.max_depth`.
const TokList = struct { items: []Token, pos: usize = 0, depth: u16 = 0 };

fn tokenize(arena: std.mem.Allocator, src: []const u8) RenderError![]Token {
    var list: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    // A closing `-` or `raw` moves this past the whitespace that follows.
    var text_start: usize = 0;
    while (std.mem.findScalarPos(u8, src, i, '{')) |open| {
        const kind: u8 = if (open + 1 < src.len) src[open + 1] else 0;
        const tag = try findTag(src, open, switch (kind) {
            '%' => "%}",
            '#' => "#}",
            else => "}",
        });
        try appendText(arena, &list, src[text_start..open], tag.strip_before);
        text_start = tag.next;
        if (kind == '%' and std.mem.eql(u8, tag.inner, "raw")) {
            var at = tag.next;
            const end, const end_tag = while (std.mem.findPos(u8, src, at, "{%")) |end| : (at = end + 2) {
                const end_tag = findTag(src, end, "%}") catch continue;
                if (std.mem.eql(u8, end_tag.inner, "endraw")) break .{ end, end_tag };
            } else return error.ParseError;
            try appendText(arena, &list, src[tag.next..end], end_tag.strip_before);
            text_start = end_tag.next;
        } else if (kind == '%') {
            try list.append(arena, .{ .stmt = tag.inner });
        } else if (kind != '#') {
            try list.append(arena, .{ .output = tag.inner });
        }
        i = text_start;
    }
    try appendText(arena, &list, src[text_start..], false);
    return list.toOwnedSlice(arena);
}

fn appendText(arena: std.mem.Allocator, list: *std.ArrayList(Token), text: []const u8, strip: bool) RenderError!void {
    const kept = if (strip) unicode_case.trimEnd(text) else text;
    if (kept.len != 0) try list.append(arena, .{ .text = kept });
}

const Tag = struct { inner: []const u8, strip_before: bool, next: usize };

/// The tag that starts at `open` and ends at `close`. A `-` or `+` next to a
/// delimiter belongs to it, except the `+` before a plain `}`.
fn findTag(src: []const u8, open: usize, close: []const u8) RenderError!Tag {
    var start = open + close.len;
    const sign: u8 = if (start < src.len) src[start] else 0;
    if (sign == '-' or sign == '+') start += 1;
    const end = (if (close[0] == '#') std.mem.findPos(u8, src, start, close) else findTagEnd(src, start, close)) orelse return error.ParseError;
    const after = end + close.len;
    const last: u8 = if (end > start) src[end - 1] else 0;
    const signed = last == '-' or (last == '+' and close.len == 2);
    return .{
        .inner = unicode_case.trim(src[start .. end - @intFromBool(signed)]),
        .strip_before = sign == '-',
        .next = if (last == '-') src.len - unicode_case.trimStartWhere(src[after..], unicode_case.isWhitespace).len else after,
    };
}

/// The `close` that ends an expression, past any inside strings and dict
/// literals.
fn findTagEnd(src: []const u8, start: usize, close: []const u8) ?usize {
    var depth: usize = 0;
    var i = start;
    while (i < src.len) : (i += 1) {
        if (depth == 0 and std.mem.startsWith(u8, src[i..], close)) return i;
        switch (src[i]) {
            '"', '\'' => i = findQuote(src, i + 1, src[i]) orelse return null,
            '{' => depth += 1,
            '}' => depth = std.math.sub(usize, depth, 1) catch return null,
            else => {},
        }
    }
    return null;
}

/// The next unescaped `quote` at or after `start`.
fn findQuote(src: []const u8, start: usize, quote: u8) ?usize {
    var i = start;
    while (i < src.len) : (i += 1) {
        if (src[i] == '\\') i += 1 else if (src[i] == quote) return i;
    }
    return null;
}

fn parse(arena: std.mem.Allocator, src: []const u8) RenderError![]Node {
    const toks = try tokenize(arena, src);
    var tl = TokList{ .items = toks };
    return parseNodes(arena, &tl, &.{});
}

/// Parse nodes until a statement whose keyword is in `stop` (consumed by the
/// caller, left at tl.pos). `stop` keywords: endif/elif/else/endfor.
fn parseNodes(arena: std.mem.Allocator, tl: *TokList, stop: []const []const u8) RenderError![]Node {
    var nodes: std.ArrayList(Node) = .empty;
    while (tl.pos < tl.items.len) {
        const t = tl.items[tl.pos];
        switch (t) {
            .text => |s| {
                tl.pos += 1;
                try nodes.append(arena, .{ .text = s });
            },
            .output => |s| {
                tl.pos += 1;
                try checkSyntax(s, Parser.parseExpr);
                try nodes.append(arena, .{ .output = s });
            },
            .stmt => |s| {
                const kw = firstWord(s);
                if (kw.len == 0) return error.ParseError;
                for (stop) |k| if (std.mem.eql(u8, kw, k)) return nodes.toOwnedSlice(arena);
                tl.pos += 1;
                if (std.mem.eql(u8, kw, "set")) {
                    try nodes.append(arena, try parseSet(s));
                } else if (std.mem.eql(u8, kw, "if") or std.mem.eql(u8, kw, "for")) {
                    tl.depth += 1;
                    defer tl.depth -= 1;
                    if (tl.depth > Ctx.max_depth) return error.ParseError;
                    try nodes.append(arena, try if (std.mem.eql(u8, kw, "if")) parseIf(arena, tl, s) else parseFor(arena, tl, s));
                } else if (std.mem.eql(u8, kw, "do")) {
                    const src = unicode_case.trim(s[2..]);
                    try checkSyntax(src, Parser.parseExpr);
                    try nodes.append(arena, .{ .expr_stmt = src });
                } else return error.ParseError;
            },
        }
    }
    return nodes.toOwnedSlice(arena);
}

/// Parse an expression without evaluating it, so that a mistake is found when
/// the template is loaded.
fn checkSyntax(src: []const u8, comptime rule: fn (*Parser) RenderError!Value) RenderError!void {
    var storage: [max_render_bytes]u8 = undefined;
    var bounded = std.heap.FixedBufferAllocator.init(&storage);
    var scope: Scope = .{};
    var ctx = Ctx{ .arena = bounded.allocator(), .scope = &scope, .out = null };
    var p = Parser{ .src = src, .ctx = &ctx, .skip = 1 };
    _ = try rule(&p);
    if (p.peek() != null) return error.ParseError;
}

fn parseSet(s: []const u8) RenderError!Node {
    const rest = unicode_case.trim(s[3..]);
    const eq = std.mem.findScalar(u8, rest, '=') orelse return error.ParseError;
    const expr = unicode_case.trim(rest[eq + 1 ..]);
    try checkSyntax(expr, Parser.parseExpr);
    return .{ .set = .{ .name = try targetName(rest[0..eq]), .expr = expr } };
}

fn parseIf(arena: std.mem.Allocator, tl: *TokList, first_stmt: []const u8) RenderError!Node {
    var branches: std.ArrayList(Branch) = .empty;
    var cond = unicode_case.trim(first_stmt[2..]);
    const stops = [_][]const u8{ "elif", "else", "endif" };
    while (true) {
        try checkSyntax(cond, Parser.parseExpr);
        const body = try parseNodes(arena, tl, &stops);
        try branches.append(arena, .{ .cond = cond, .body = body });
        const closer = currentStmt(tl) orelse return error.ParseError;
        const kw = firstWord(closer);
        tl.pos += 1;
        if (std.mem.eql(u8, kw, "elif")) {
            cond = unicode_case.trim(closer[4..]);
            continue;
        }
        if (std.mem.eql(u8, kw, "else")) {
            const else_body = try parseNodes(arena, tl, &[_][]const u8{"endif"});
            _ = currentStmt(tl) orelse return error.ParseError;
            tl.pos += 1; // consume endif
            return .{ .if_ = .{ .branches = try branches.toOwnedSlice(arena), .else_body = else_body } };
        }
        // endif
        return .{ .if_ = .{ .branches = try branches.toOwnedSlice(arena), .else_body = null } };
    }
}

fn parseFor(arena: std.mem.Allocator, tl: *TokList, stmt: []const u8) RenderError!Node {
    // for VAR [, VAR2] in EXPR
    const rest = unicode_case.trim(stmt[3..]);
    const sep = findInSeparator(rest) orelse return error.ParseError;
    const vars_src = unicode_case.trim(rest[0..sep.vars_end]);
    const seq = unicode_case.trim(rest[sep.seq_start..]);
    try checkSyntax(seq, Parser.parseLoopItems);
    var vnames: [2][]const u8 = .{ "", "" };
    var nv: u8 = 0;
    var vit = std.mem.splitScalar(u8, vars_src, ',');
    while (vit.next()) |v| {
        if (nv >= 2) return error.ParseError;
        vnames[nv] = try targetName(v);
        nv += 1;
    }
    const body = try parseNodes(arena, tl, &[_][]const u8{ "else", "endfor" });
    const closer = currentStmt(tl) orelse return error.ParseError;
    tl.pos += 1;
    var else_body: ?[]Node = null;
    if (std.mem.eql(u8, firstWord(closer), "else")) {
        else_body = try parseNodes(arena, tl, &[_][]const u8{"endfor"});
        _ = currentStmt(tl) orelse return error.ParseError;
        tl.pos += 1; // consume endfor
    }
    return .{ .for_ = .{ .vars = vnames, .nvars = nv, .seq = seq, .body = body, .else_body = else_body } };
}

/// A plain variable name. Jinja's other targets (`set a, b`, `set ns.x`,
/// `for (k, v) in`) are refused, since binding their text would lose the value.
fn targetName(src: []const u8) RenderError![]const u8 {
    const name = unicode_case.trim(src);
    return if (name.len != 0 and identifierLen(name) == name.len) name else error.ParseError;
}

/// Bytes of the Jinja/Python identifier (`str.isidentifier`) at the start of
/// `src`: a Unicode letter, then letters, digits, marks or connectors.
fn identifierLen(src: []const u8) usize {
    var len: usize = 0;
    while (len < src.len) {
        const d = unicode_case.decodeCodepointAt(src, len) orelse break;
        if (!(if (len == 0) unicode_case.isIdentifierStart(d.cp) else unicode_case.isIdentifierContinue(d.cp))) break;
        len += d.len;
    }
    return len;
}

/// Span of the `in` keyword in a for-header: whitespace code point,
/// "in", whitespace code point (any Unicode space qualifies, as in Jinja).
fn findInSeparator(rest: []const u8) ?struct { vars_end: usize, seq_start: usize } {
    var i: usize = 0;
    while (i + 2 <= rest.len) {
        const d = unicode_case.decodeCodepointAt(rest, i) orelse break;
        if (unicode_case.isWhitespace(d.cp) and i + d.len + 2 <= rest.len and
            std.mem.eql(u8, rest[i + d.len ..][0..2], "in"))
        {
            const after = i + d.len + 2;
            if (after < rest.len) {
                if (unicode_case.decodeCodepointAt(rest, after)) |w| {
                    if (unicode_case.isWhitespace(w.cp)) return .{ .vars_end = i, .seq_start = after + w.len };
                }
            }
        }
        i += d.len;
    }
    return null;
}

fn currentStmt(tl: *TokList) ?[]const u8 {
    if (tl.pos >= tl.items.len) return null;
    return switch (tl.items[tl.pos]) {
        .stmt => |s| s,
        else => null,
    };
}

fn firstWord(s: []const u8) []const u8 {
    return s[0..identifierLen(s)];
}

// ===========================================================================
// Execution
// ===========================================================================

/// A loop opens a scope: names it sets end with the iteration.
const Scope = struct {
    vars: std.StringHashMapUnmanaged(Value) = .empty,
    parent: ?*Scope = null,

    fn find(self: *Scope, name: []const u8) ?*Value {
        var scope: ?*Scope = self;
        while (scope) |s| : (scope = s.parent) if (s.vars.getPtr(name)) |value| return value;
        return null;
    }
};

const Ctx = struct {
    arena: std.mem.Allocator,
    scope: *Scope,
    out: ?*std.json.ObjectMap, // set_result target (sensor path); null otherwise
    native: ?Native = null,
    /// The map of `Native.dict`, or null. A template may give its name to another value.
    dict: Value = .null,
    /// Entries of the maps that `dict` replaced, which variables and lists may still hold.
    replaced: std.ArrayList([*]const u8) = .empty,
    depth: u16 = 0,
    steps_left: usize = max_render_steps,

    const max_depth: u16 = 64;

    /// Whether `v` is the native map, also as it was before a key was added.
    fn isDict(self: *const Ctx, v: Value) bool {
        if (v != .object or self.dict != .object or v.object.entries.capacity == 0) return false;
        const entries = v.object.entries.bytes;
        return entries == self.dict.object.entries.bytes or std.mem.findScalar([*]const u8, self.replaced.items, entries) != null;
    }

    fn step(self: *Ctx) RenderError!void {
        if (self.steps_left == 0) return error.EvalError;
        self.steps_left -= 1;
    }
};

fn exec(ctx: *Ctx, nodes: []const Node, w: *std.Io.Writer) RenderError!void {
    ctx.depth += 1;
    defer ctx.depth -= 1;
    if (ctx.depth > Ctx.max_depth) return error.EvalError;
    for (nodes) |node| {
        try ctx.step();
        switch (node) {
            .text => |s| w.writeAll(s) catch return error.OutOfMemory,
            .output => |src| {
                const v = try evalExprSrc(ctx, src);
                const s = try toString(ctx.arena, v);
                w.writeAll(s) catch return error.OutOfMemory;
            },
            .set => |st| {
                const v = try evalExprSrc(ctx, st.expr);
                if (!std.mem.eql(u8, st.name, "_")) {
                    try ctx.scope.vars.put(ctx.arena, try ctx.arena.dupe(u8, st.name), v);
                }
            },
            .expr_stmt => |src| _ = try evalExprSrc(ctx, src),
            .if_ => |node_if| {
                var taken = false;
                for (node_if.branches) |br| {
                    if (truthy(try evalExprSrc(ctx, br.cond))) {
                        try exec(ctx, br.body, w);
                        taken = true;
                        break;
                    }
                }
                if (!taken) if (node_if.else_body) |eb| try exec(ctx, eb, w);
            },
            .for_ => |node_for| {
                // Jinja reads a trailing `if` as a filter on the items here,
                // not as an inline conditional.
                var p = Parser{ .src = node_for.seq, .ctx = ctx };
                const seq = try p.parseOr();
                const condition = if (p.match("if")) p.src[p.pos..] else null;
                if (condition == null and p.peek() != null) return error.ParseError;
                var items: []const Value = switch (seq) {
                    .array => |a| a.items,
                    .object, .string => (try applyFilter(ctx.arena, .list, seq, @splat(null))).array.items,
                    else => if (missing(seq)) &.{} else return error.EvalError,
                };
                var scope: Scope = .{ .parent = ctx.scope };
                ctx.scope = &scope;
                defer ctx.scope = scope.parent.?;
                if (condition) |source| {
                    var kept: std.ArrayList(Value) = .empty;
                    for (items) |item| {
                        try bindTargets(ctx, node_for, item);
                        if (truthy(try evalExprSrc(ctx, source))) try kept.append(ctx.arena, item);
                    }
                    items = kept.items;
                }
                var loop: std.json.ObjectMap = .empty;
                for (items, 0..) |item, idx| {
                    scope.vars.clearRetainingCapacity();
                    try ctx.step();
                    try bindTargets(ctx, node_for, item);
                    try bindLoop(ctx, &loop, idx, items.len);
                    try exec(ctx, node_for.body, w);
                }
                if (items.len == 0) if (node_for.else_body) |eb| {
                    // A `set` in the else body stays inside the block.
                    scope.vars.clearRetainingCapacity();
                    try exec(ctx, eb, w);
                };
            },
        }
    }
}

fn bindTargets(ctx: *Ctx, nf: anytype, item: Value) RenderError!void {
    if (nf.nvars == 2) {
        // `for k, v in obj` over an array of [k,v] pairs is unusual; support
        // index unpacking only when item is a 2-element array.
        switch (item) {
            .array => |a| if (a.items.len == 2) {
                try ctx.scope.vars.put(ctx.arena, nf.vars[0], a.items[0]);
                try ctx.scope.vars.put(ctx.arena, nf.vars[1], a.items[1]);
            } else return error.EvalError,
            else => return error.EvalError,
        }
    } else {
        try ctx.scope.vars.put(ctx.arena, nf.vars[0], item);
    }
}

/// `loop` keeps its storage across iterations: evaluation memory is bounded
/// and never freed during a render.
fn bindLoop(ctx: *Ctx, loop: *std.json.ObjectMap, idx: usize, total: usize) RenderError!void {
    try loop.put(ctx.arena, "index", .{ .integer = @intCast(idx + 1) });
    try loop.put(ctx.arena, "index0", .{ .integer = @intCast(idx) });
    try loop.put(ctx.arena, "revindex", .{ .integer = @intCast(total - idx) });
    try loop.put(ctx.arena, "revindex0", .{ .integer = @intCast(total - idx - 1) });
    try loop.put(ctx.arena, "first", .{ .bool = idx == 0 });
    try loop.put(ctx.arena, "last", .{ .bool = idx + 1 == total });
    try loop.put(ctx.arena, "length", .{ .integer = @intCast(total) });
    try ctx.scope.vars.put(ctx.arena, "loop", .{ .object = loop.* });
}

fn evalExprSrc(ctx: *Ctx, src: []const u8) RenderError!Value {
    var p = Parser{ .src = src, .ctx = ctx };
    const v = try p.parseExpr();
    if (p.peek() != null) return error.ParseError;
    return v;
}

// ===========================================================================
// Expression parser/evaluator (precedence climbing)
//
//   expr    := or ('if' or ('else' expr)?)?   (Jinja inline conditional)
//   or      := and ('or' and)*
//   and     := not_ ('and' not_)*
//   not_    := 'not' not_ | cmp
//   cmp     := concat (('=='|'!='|'<'|'<='|'>'|'>='|'in'|'not' 'in') concat)*
//   concat  := add ('~' add)*
//   add     := mul (('+'|'-') mul)*
//   mul     := pow (('*'|'/'|'//'|'%') pow)*
//   pow     := unary ('**' unary)*   (left-associative, Jinja)
//   unary   := ('-' | '+') unary_nofilter filters | postfix
//   postfix := primary ('.' ident | '[' expr ']' | '[' expr? ':' expr? (':' expr?)? ']'
//              | '|' filter | 'is' 'not'? test)*
//   primary := number | string | '[' items ']' | '{' key ':' expr, ... '}' | ident
//              | ident '(' args ')' | '(' expr ')' | '(' expr ',' items ')'
//
// A tuple is an array. `%` formats when its left operand is a string.
//
// Jinja binds filters looser than unary minus (`-5|abs` is 5), and `and`/`or`
// return the deciding operand without evaluating the other one.
// ===========================================================================

/// Nesting bound for recursive expression rules (parentheses, lists, `not`,
/// unary minus).
const max_expr_depth = 64;
const max_call_args = 8;

const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    ctx: *Ctx,
    rdepth: u16 = 0,
    /// Nonzero while parsing an operand that short-circuiting leaves
    /// unevaluated: syntax is still checked, operations yield `.null`, and
    /// `set_result` records nothing.
    skip: u16 = 0,

    fn skipWs(self: *Parser) void {
        // Jinja/Python `\s` between tokens: newlines and Unicode spaces,
        // not just ' ' and '\t' (multiline and NBSP-padded expressions).
        while (self.pos < self.src.len) {
            const d = unicode_case.decodeCodepointAt(self.src, self.pos) orelse break;
            if (!unicode_case.isWhitespace(d.cp)) break;
            self.pos += d.len;
        }
    }
    fn peek(self: *Parser) ?u8 {
        self.skipWs();
        return if (self.pos < self.src.len) self.src[self.pos] else null;
    }
    /// Match a keyword/operator token at the cursor (word-bounded for alpha ops).
    fn match(self: *Parser, tok: []const u8) bool {
        self.skipWs();
        if (self.pos + tok.len > self.src.len) return false;
        if (!std.mem.eql(u8, self.src[self.pos .. self.pos + tok.len], tok)) return false;
        // Alphabetic operators (and/or/not/in/is) must be word-bounded:
        // a Unicode identifier-continue char (e.g. `in` in `in\u{e9}`) keeps
        // the preceding name a single identifier, exactly as Jinja lexes it.
        if (std.ascii.isAlphabetic(tok[0])) {
            const after = self.pos + tok.len;
            if (after < self.src.len) {
                if (unicode_case.decodeCodepointAt(self.src, after)) |d| {
                    if (unicode_case.isIdentifierContinue(d.cp)) return false;
                }
            }
        }
        self.pos += tok.len;
        return true;
    }

    /// Arithmetic unless skipping.
    fn binop(self: *Parser, op: u8, l: Value, r: Value) RenderError!Value {
        return if (self.skip > 0) .null else arith(self.ctx.arena, op, l, r);
    }

    /// Parse an operand that short-circuiting leaves unevaluated.
    fn skipOperand(self: *Parser, comptime rule: fn (*Parser) RenderError!Value) RenderError!void {
        self.skip += 1;
        defer self.skip -= 1;
        _ = try rule(self);
    }

    fn parseExpr(self: *Parser) RenderError!Value {
        self.rdepth += 1;
        defer self.rdepth -= 1;
        if (self.rdepth > max_expr_depth) return error.ParseError;
        return self.parseConditional();
    }

    /// Jinja inline conditional: `A if cond else B`, or `A if cond`
    /// (undefined when cond is false). The true branch must not be
    /// evaluated until the condition is known. So parse A in skip mode to
    /// find `if`, evaluate cond, then rewind and parse only the chosen
    /// branch for real. The unchosen branch is still syntax-checked in
    /// skip mode. A skipped expression is parsed once: probing it again
    /// would double the work at every nesting level.
    fn parseConditional(self: *Parser) RenderError!Value {
        const start = self.pos;
        const outer_skip = self.skip;
        // Probe: does an `if` follow the true-branch expression?
        self.skip += 1;
        const probed = self.parseOr() catch |err| {
            self.skip = outer_skip;
            return err;
        };
        const has_if = self.match("if");
        self.skip = outer_skip;
        if (!has_if) {
            if (outer_skip > 0) return probed;
            // No conditional: parse for real from the start.
            self.pos = start;
            return self.parseOr();
        }
        if (outer_skip > 0) {
            // The whole conditional is skipped: parse cond and the else
            // branch in skip mode and discard them.
            _ = self.parseOr() catch |err| return err;
            if (self.match("else")) _ = try self.parseExpr();
            return .null;
        }
        const cond = try self.parseOr();
        if (truthy(cond)) {
            self.pos = start;
            const v = try self.parseOr();
            // Consume `if cond`; cond is parsed again in skip mode.
            if (!self.match("if")) return error.ParseError;
            try self.skipOperand(parseOr);
            if (self.match("else")) try self.skipOperand(parseExpr);
            return v;
        }
        // cond is false: the true branch was already parsed in skip mode, so take the else.
        if (self.match("else")) return self.parseExpr();
        return missing_value;
    }

    /// The part of a for-header after `in`: items and an optional filter.
    fn parseLoopItems(self: *Parser) RenderError!Value {
        const items = try self.parseOr();
        return if (self.match("if")) self.parseExpr() else items;
    }

    fn parseOr(self: *Parser) RenderError!Value {
        var v = try self.parseAnd();
        while (self.match("or")) {
            if (truthy(v)) try self.skipOperand(parseAnd) else v = try self.parseAnd();
        }
        return v;
    }
    fn parseAnd(self: *Parser) RenderError!Value {
        var v = try self.parseNot();
        while (self.match("and")) {
            if (!truthy(v)) try self.skipOperand(parseNot) else v = try self.parseNot();
        }
        return v;
    }
    fn parseNot(self: *Parser) RenderError!Value {
        if (self.match("not")) {
            self.rdepth += 1;
            defer self.rdepth -= 1;
            if (self.rdepth > max_expr_depth) return error.ParseError;
            const r = try self.parseNot();
            return .{ .bool = !truthy(r) };
        }
        return self.parseCmp();
    }
    fn parseCmp(self: *Parser) RenderError!Value {
        const l = try self.parseConcat();
        if (self.match("not")) {
            if (!self.match("in")) return error.ParseError;
            const r = try self.parseConcat();
            return .{ .bool = self.skip == 0 and !try compare("in", l, r) };
        }
        const ops = [_][]const u8{ "==", "!=", "<=", ">=", "<", ">", "in" };
        // Chained comparisons (Python/Jinja): `a < b < c` is
        // `(a < b) and (b < c)` with b evaluated once; a false link
        // short-circuits the rest (parsed in skip mode).
        var left = l;
        var result: ?bool = null;
        while (true) {
            var matched: ?[]const u8 = null;
            inline for (ops) |op| {
                if (matched == null and self.match(op)) matched = op;
            }
            const op = matched orelse break;
            const r = try self.parseConcat();
            if (self.skip == 0) {
                const link = try compare(op, left, r);
                result = (result orelse true) and link;
                if (!link) try self.skipChainedRest(&ops);
            }
            left = r;
            if (result != null and result.? == false) break;
            if (self.skip > 0) {
                // In skip mode keep consuming chained links so the
                // caller sees the full expression consumed.
                continue;
            }
        }
        if (result) |b| return .{ .bool = self.skip == 0 and b };
        return l;
    }

    /// Consume remaining chained-comparison links in skip mode after a
    /// false link short-circuited the chain.
    fn skipChainedRest(self: *Parser, comptime ops: []const []const u8) RenderError!void {
        self.skip += 1;
        defer self.skip -= 1;
        while (true) {
            var matched = false;
            inline for (ops) |op| {
                if (self.match(op)) matched = true;
            }
            if (!matched) break;
            _ = try self.parseConcat();
        }
    }

    fn parseConcat(self: *Parser) RenderError!Value {
        var v = try self.parseAdd();
        while (self.match("~")) {
            const r = try self.parseAdd();
            if (self.skip > 0) continue;
            const a = try toString(self.ctx.arena, v);
            const b = try toString(self.ctx.arena, r);
            v = .{ .string = self.ctx.arena.print("{s}{s}", .{ a, b }) catch return error.OutOfMemory };
        }
        return v;
    }
    fn parseAdd(self: *Parser) RenderError!Value {
        var v = try self.parseMul();
        while (true) {
            if (self.match("+")) {
                v = try self.binop('+', v, try self.parseMul());
            } else if (self.match("-")) {
                v = try self.binop('-', v, try self.parseMul());
            } else break;
        }
        return v;
    }
    fn parseMul(self: *Parser) RenderError!Value {
        var v = try self.parsePow();
        while (true) {
            if (self.match("//")) {
                v = try self.binop('F', v, try self.parsePow()); // floor div
            } else if (self.match("*")) {
                v = try self.binop('*', v, try self.parsePow());
            } else if (self.match("/")) {
                v = try self.binop('/', v, try self.parsePow());
            } else if (self.match("%")) {
                const r = try self.parsePow();
                v = if (self.skip == 0 and v == .string) try formatString(self.ctx.arena, v.string, r) else try self.binop('%', v, r);
            } else break;
        }
        return v;
    }
    /// Jinja `**`: left-associative (unlike Python: `2 ** 3 ** 2` is 64),
    /// looser than filters/unary minus on the left (`-2 ** 2` is 4);
    /// each exponent may itself be unary (`2 ** -2`).
    fn parsePow(self: *Parser) RenderError!Value {
        var v = try self.parseUnary(true);
        while (self.match("**")) {
            v = try self.binop('P', v, try self.parseUnary(true));
        }
        return v;
    }
    fn parseUnary(self: *Parser, with_filter: bool) RenderError!Value {
        const op: u8 = if (self.match("-")) '-' else if (self.match("+")) '+' else return self.parsePostfix(with_filter);
        self.rdepth += 1;
        defer self.rdepth -= 1;
        if (self.rdepth > max_expr_depth) return error.ParseError;
        const operand = try self.parseUnary(false);
        // A float is negated directly: `0 - x` would lose the sign of zero.
        const v: Value = if (op == '-' and operand == .float) .{ .float = -operand.float } else try self.binop(op, .{ .integer = 0 }, operand);
        return if (with_filter) self.postfixOps(v, true) else v;
    }

    fn parsePostfix(self: *Parser, with_filter: bool) RenderError!Value {
        return self.postfixOps(try self.parsePrimary(), with_filter);
    }

    fn postfixOps(self: *Parser, start: Value, with_filter: bool) RenderError!Value {
        var v = start;
        while (true) {
            if (self.ctx.isDict(v)) v = self.ctx.dict;
            const c = self.peek() orelse break;
            try self.ctx.step();
            switch (c) {
                '.' => {
                    self.pos += 1;
                    const name = try self.parseIdent();
                    if (self.peek() == '(') {
                        const prefix: ?Value = if (v != .object)
                            null
                        else if (std.mem.eql(u8, name, "__setitem__") and self.ctx.isDict(v))
                            .{ .string = self.ctx.native.?.dict }
                        else
                            v.object.get("__native");
                        const path = if (prefix) |p| if (p == .string) try self.ctx.arena.print("{s}.{s}", .{ p.string, name }) else name else name;
                        if (self.skip == 0 and prefix == null and v == .object and (std.mem.eql(u8, name, "items") or std.mem.eql(u8, name, "keys") or std.mem.eql(u8, name, "values"))) {
                            self.pos += 1;
                            if (self.peek() != ')') return error.ParseError;
                            self.pos += 1;
                            v = try applyFilter(self.ctx.arena, std.meta.stringToEnum(Filter, name).?, v, @splat(null));
                        } else if (prefix == null and v == .object and std.mem.eql(u8, name, "get")) {
                            self.pos += 1;
                            const key = try self.parseExpr();
                            var fallback: Value = .null;
                            if (self.peek() == ',') {
                                self.pos += 1;
                                fallback = try self.parseExpr();
                            }
                            if (self.peek() != ')') return error.ParseError;
                            self.pos += 1;
                            v = if (self.skip > 0) .null else if (key == .string) v.object.get(key.string) orelse fallback else return error.EvalError;
                        } else v = if (v == .string) try self.callStringMethod(v, name) else try self.parseCall(path);
                    } else v = if (self.skip > 0) .null else try member(v, name);
                },
                '[' => {
                    self.pos += 1;
                    var parts: [3]?Value = @splat(null);
                    var colons: usize = 0;
                    while (self.peek() != ']') {
                        if (self.peek() == ':') {
                            self.pos += 1;
                            colons += 1;
                            if (colons == parts.len) return error.ParseError;
                        } else if (parts[colons] == null) {
                            parts[colons] = try self.parseExpr();
                        } else return error.ParseError;
                    }
                    self.pos += 1;
                    if (colons == 0 and parts[0] == null) return error.ParseError;
                    v = if (self.skip > 0) .null else if (colons == 0) try indexValue(v, parts[0].?) else try sliceValue(self.ctx.arena, v, parts);
                },
                // `2 * x is gt 3` is `2 * (x is gt 3)`.
                'i' => {
                    if (!with_filter or !self.match("is")) break;
                    const negate = self.match("not");
                    const result = try self.parseTest(v);
                    v = if (self.skip > 0) .null else .{ .bool = result != negate };
                },
                '|' => {
                    if (!with_filter) break;
                    self.pos += 1;
                    v = try self.parseFilter(v);
                },
                else => break,
            }
        }
        return v;
    }

    fn parsePrimary(self: *Parser) RenderError!Value {
        try self.ctx.step();
        const c = self.peek() orelse return error.ParseError;
        if (c == '(') {
            self.pos += 1;
            if (self.peek() == ')') return self.parseItems(null, ')');
            const v = try self.parseExpr();
            const after = self.peek();
            self.pos += 1;
            if (after == ',') return self.parseItems(v, ')');
            return if (after == ')') v else error.ParseError;
        }
        if (c == '[') {
            self.pos += 1;
            return self.parseItems(null, ']');
        }
        if (c == '{') return self.parseDict();
        if (c == '"' or c == '\'') return self.parseString();
        if (std.ascii.isDigit(c)) return self.parseNumber();
        const name = try self.parseIdent();
        if (self.peek() == '(') return self.parseCall(name);
        if (std.mem.eql(u8, name, "none") or std.mem.eql(u8, name, "None")) return .null;
        if (std.mem.eql(u8, name, "true") or std.mem.eql(u8, name, "True")) return .{ .bool = true };
        if (std.mem.eql(u8, name, "false") or std.mem.eql(u8, name, "False")) return .{ .bool = false };
        // In Jinja an undefined name has the special "undefined" value: it
        // renders empty, `is defined` is false, and `|default(x)` replaces it.
        // Only an operation on it (member, index, arithmetic) is an error.
        return if (self.ctx.scope.find(name)) |value| value.* else missing_value;
    }

    /// Comma separated items up to `close`; a trailing comma is allowed.
    fn parseItems(self: *Parser, first: ?Value, close: u8) RenderError!Value {
        var arr: std.json.Array = .init(self.ctx.arena);
        if (first) |v| try arr.append(if (missing(v)) .null else v);
        while (self.peek() != close) {
            const item = try self.parseExpr();
            if (self.skip == 0) try arr.append(if (missing(item)) .null else item);
            try self.endItem(close);
        }
        self.pos += 1;
        return .{ .array = arr };
    }

    fn endItem(self: *Parser, close: u8) RenderError!void {
        if (self.peek() == ',') self.pos += 1 else if (self.peek() != close) return error.ParseError;
    }

    fn parseDict(self: *Parser) RenderError!Value {
        self.pos += 1; // '{'
        var object: std.json.ObjectMap = .empty;
        while (self.peek() != '}') {
            const key = try self.parseExpr();
            if (self.peek() != ':') return error.ParseError;
            self.pos += 1;
            const v = try self.parseExpr();
            if (self.skip == 0) {
                if (key != .string) return error.EvalError;
                try object.put(self.ctx.arena, key.string, if (missing(v)) .null else v);
            }
            try self.endItem('}');
        }
        self.pos += 1;
        return .{ .object = object };
    }

    fn parseIdent(self: *Parser) RenderError![]const u8 {
        self.skipWs();
        const start = self.pos;
        self.pos += identifierLen(self.src[start..]);
        if (self.pos == start) return error.ParseError;
        return self.src[start..self.pos];
    }

    /// Adjacent literals are one text, as in Python.
    fn parseString(self: *Parser) RenderError!Value {
        var text: ?[]const u8 = null;
        while (self.peek()) |quote| {
            if (quote != '"' and quote != '\'') break;
            self.pos += 1;
            const end = findQuote(self.src, self.pos, quote) orelse return error.ParseError;
            const raw = self.src[self.pos..end];
            self.pos = end + 1;
            const part = if (std.mem.findScalar(u8, raw, '\\') == null) raw else try unescape(self.ctx.arena, raw);
            text = if (text) |before| try std.mem.concat(self.ctx.arena, u8, &.{ before, part }) else part;
        }
        return .{ .string = text.? };
    }

    /// Unsigned literal; a leading `-` is unary minus.
    fn parseNumber(self: *Parser) RenderError!Value {
        const start = self.pos;
        self.skipDigits();
        const int_end = self.pos;
        if (self.digitAt(self.pos + 1) and self.src[self.pos] == '.') {
            self.pos += 1;
            self.skipDigits();
        }
        if (self.pos < self.src.len and (self.src[self.pos] == 'e' or self.src[self.pos] == 'E')) {
            const signed = self.pos + 1 < self.src.len and (self.src[self.pos + 1] == '-' or self.src[self.pos + 1] == '+');
            const digits = self.pos + 1 + @intFromBool(signed);
            if (self.digitAt(digits)) {
                self.pos = digits;
                self.skipDigits();
            }
        }
        const tok = self.src[start..self.pos];
        if (self.pos != int_end) return .{ .float = std.fmt.parseFloat(f64, tok) catch return error.ParseError };
        return .{ .integer = std.fmt.parseInt(i64, tok, 10) catch return error.ParseError };
    }

    fn digitAt(self: *const Parser, at: usize) bool {
        return at < self.src.len and std.ascii.isDigit(self.src[at]);
    }

    /// Digits, with single `_` separators between them.
    fn skipDigits(self: *Parser) void {
        while (self.digitAt(self.pos) or (self.digitAt(self.pos + 1) and self.src[self.pos] == '_')) self.pos += 1;
    }

    /// Arguments of a call; the cursor is at its '('. A trailing comma is allowed.
    fn parseArgs(self: *Parser, args: *[max_call_args]Value, kwargs: *std.json.ObjectMap) RenderError!usize {
        self.pos += 1; // '('
        var n: usize = 0;
        while (self.peek() != ')') {
            const start = self.pos;
            const key = self.parseIdent() catch "";
            if (key.len != 0 and self.peek() == '=' and !std.mem.startsWith(u8, self.src[self.pos..], "==")) {
                self.pos += 1;
                try kwargs.put(self.ctx.arena, key, try self.parseExpr());
            } else {
                self.pos = start;
                if (n >= args.len) return error.ParseError;
                args[n] = try self.parseExpr();
                n += 1;
            }
            try self.endItem(')');
        }
        self.pos += 1; // ')'
        return n;
    }

    /// The Python string methods configs use; most equal a filter.
    fn callStringMethod(self: *Parser, v: Value, name: []const u8) RenderError!Value {
        var args: [max_call_args]Value = undefined;
        var kwargs: std.json.ObjectMap = .empty;
        const n = try self.parseArgs(&args, &kwargs);
        if (self.skip > 0) return .null;
        return callMethod(self.ctx.arena, v.string, name, args[0..n], kwargs);
    }

    fn parseCall(self: *Parser, name: []const u8) RenderError!Value {
        var args: [max_call_args]Value = undefined;
        var kwargs: std.json.ObjectMap = .empty;
        const n = try self.parseArgs(&args, &kwargs);
        if (self.skip > 0) return .null;
        if (std.mem.eql(u8, name, "set_result")) {
            const out = self.ctx.out orelse return error.EvalError;
            if (n != 2) return error.EvalError;
            const key = switch (args[0]) {
                .string => |s| s,
                else => return error.EvalError,
            };
            try out.put(self.ctx.arena, try self.ctx.arena.dupe(u8, key), try toNumber(args[1]));
            return .null;
        }
        if (std.mem.eql(u8, name, "range")) return makeRange(self.ctx.arena, args[0..n]);
        if (std.mem.eql(u8, name, "dict") and n == 0) return .{ .object = kwargs };
        if (self.ctx.native) |native| {
            for ([_][]Value{ args[0..n], kwargs.values() }) |group| for (group) |*arg| {
                if (missing(arg.*)) arg.* = .null;
                try checkWalk(arg.*);
            };
            const sets = std.mem.endsWith(u8, name, ".__setitem__");
            if (sets) for (args[0..n]) |arg| if (holdsDict(self.ctx, arg)) return error.EvalError;
            const result = try native.call(native.ctx, name, args[0..n], kwargs, self.ctx.arena);
            if (sets and n == 2 and args[0] == .string) {
                const old = self.ctx.dict;
                if (old != .object) return result;
                if (old.object.getPtr(args[0].string)) |slot| {
                    slot.* = args[1];
                } else {
                    // Copies of the map share its index, which cannot
                    // hold an entry that only one of them has.
                    var grown = try old.object.clone(self.ctx.arena);
                    try grown.put(self.ctx.arena, args[0].string, args[1]);
                    try self.ctx.replaced.append(self.ctx.arena, old.object.entries.bytes);
                    self.ctx.dict = .{ .object = grown };
                }
            }
            return result;
        }
        return error.EvalError;
    }

    fn parseTest(self: *Parser, v: Value) RenderError!bool {
        const name = try self.parseIdent();
        var args: [max_call_args]Value = undefined;
        var kwargs: std.json.ObjectMap = .empty;
        var n: usize = 0;
        if (self.peek() == '(') {
            n = try self.parseArgs(&args, &kwargs);
        } else if (self.atTestArgument()) {
            args[0] = try self.parsePostfix(false);
            n = 1;
        }
        if (self.skip > 0) return false;
        if (kwargs.count() != 0) return error.EvalError;
        return applyTest(self.ctx.arena, name, v, args[0..n]);
    }

    /// Whether an argument without parentheses follows, as in `is divisibleby 3`.
    fn atTestArgument(self: *Parser) bool {
        const c = self.peek() orelse return false;
        if (std.ascii.isDigit(c) or std.mem.findScalar(u8, "\"'[{", c) != null) return true;
        const word = self.src[self.pos..][0..identifierLen(self.src[self.pos..])];
        if (word.len == 0) return false;
        for ([_][]const u8{ "and", "else", "if", "in", "is", "not", "or" }) |keyword| if (std.mem.eql(u8, word, keyword)) return false;
        return true;
    }

    fn parseFilter(self: *Parser, v: Value) RenderError!Value {
        const name = try self.parseIdent();
        var positional: [max_call_args]Value = undefined;
        var kwargs: std.json.ObjectMap = .empty;
        const n = if (self.peek() == '(') try self.parseArgs(&positional, &kwargs) else 0;
        if (self.skip > 0) return .null;
        return callFilter(self.ctx.arena, name, v, positional[0..n], kwargs);
    }
};

fn makeRange(arena: std.mem.Allocator, args: []const Value) RenderError!Value {
    if (args.len == 0 or args.len > 3) return error.EvalError;
    var numbers: [3]i64 = .{ 0, 0, 1 };
    if (args.len == 1) {
        numbers[1] = toInt(args[0]) orelse return error.EvalError;
    } else for (args, numbers[0..args.len]) |arg, *number| number.* = toInt(arg) orelse return error.EvalError;
    const lo, const hi, const step = numbers;
    if (step == 0) return error.EvalError;
    // i128, so that a hostile bound (i64.min) cannot overflow.
    const distance = if (step > 0) @as(i128, hi) - lo else @as(i128, lo) - hi;
    const count = if (distance <= 0) 0 else @divFloor(distance - 1, @as(i128, @abs(step))) + 1;
    if (count > 100_000) return error.EvalError;
    const items = try arena.alloc(Value, @intCast(count));
    for (items, 0..) |*item, i| item.* = .{ .integer = @intCast(lo + @as(i128, step) * @as(i128, @intCast(i))) };
    return newArray(arena, items);
}

/// The Python string methods configs use; some equal a filter.
fn callMethod(arena: std.mem.Allocator, text: []const u8, name: []const u8, args: []const Value, kwargs: std.json.ObjectMap) RenderError!Value {
    const method = std.meta.stringToEnum(enum { capitalize, count, endswith, find, format, index, isdigit, join, lower, lstrip, replace, rstrip, split, startswith, strip, title, upper, zfill }, name) orelse return error.EvalError;
    if (method == .format) return formatFields(arena, text, args, kwargs);
    const limits: [2]usize = switch (method) {
        .format => unreachable,
        .capitalize, .isdigit, .lower, .title, .upper => .{ 0, 0 },
        .count, .endswith, .find, .index, .join, .startswith, .zfill => .{ 1, 1 },
        .lstrip, .rstrip, .strip => .{ 0, 1 },
        .split => .{ 0, 2 },
        .replace => .{ 2, 3 },
    };
    if (kwargs.count() != 0 or args.len < limits[0] or args.len > limits[1]) return error.EvalError;
    // `split(none)` splits at whitespace.
    const arg: ?[]const u8 = if (args.len == 0 or (method == .split and args[0] == .null)) null else if (args[0] == .string) args[0].string else if (method == .join or method == .zfill) null else return error.EvalError;
    var filter_args: FilterArgs = @splat(null);
    for (args, filter_args[0..args.len]) |value, *slot| slot.* = value;
    switch (method) {
        .format => unreachable,
        .startswith => return .{ .bool = std.mem.startsWith(u8, text, arg.?) },
        .endswith => return .{ .bool = std.mem.endsWith(u8, text, arg.?) },
        .find, .index => {
            const at = std.mem.find(u8, text, arg.?) orelse return if (method == .find) .{ .integer = -1 } else error.EvalError;
            return .{ .integer = @intCast(unicode_case.codepointCount(text[0..at])) };
        },
        .count => return .{ .integer = @intCast(if (arg.?.len == 0) unicode_case.codepointCount(text) + 1 else std.mem.count(u8, text, arg.?)) },
        .isdigit => {
            var rest = text;
            while (rest.len != 0) {
                const d = unicode_case.decodeCodepointAt(rest, 0) orelse return .{ .bool = false };
                if (unicode_case.decimalDigit(d.cp) == null) return .{ .bool = false };
                rest = rest[d.len..];
            }
            return .{ .bool = text.len != 0 };
        },
        .join => {
            const items = try iterate(arena, args[0]);
            for (items) |item| if (item != .string) return error.EvalError;
            return .{ .string = try joinArray(arena, newArray(arena, try arena.dupe(Value, items)), text) };
        },
        .zfill => {
            var out: std.ArrayList(u8) = .empty;
            const width = std.math.cast(usize, toInt(args[0]) orelse return error.EvalError) orelse 0;
            try appendPadded(&out, arena, text, true, .{ .fill = "0", .alignment = .after_sign, .width = width });
            return .{ .string = out.items };
        },
        .title => return .{ .string = try unicode_case.title(arena, text) },
        .split => {
            const limit = if (args.len < 2) null else std.math.cast(usize, toInt(args[1]) orelse return error.EvalError);
            var parts: std.json.Array = .init(arena);
            if (arg) |separator| {
                if (separator.len == 0) return error.EvalError;
                var it = std.mem.splitSequence(u8, text, separator);
                while (parts.items.len != limit) try parts.append(.{ .string = it.next() orelse break });
                if (it.index != null) try parts.append(.{ .string = it.rest() });
                return .{ .array = parts };
            }
            var rest = unicode_case.trimStartWhere(text, unicode_case.isWhitespace);
            while (rest.len != 0) {
                const len = if (parts.items.len == limit) rest.len else unicode_case.findWhere(rest, unicode_case.isWhitespace);
                try parts.append(.{ .string = rest[0..len] });
                rest = unicode_case.trimStartWhere(rest[len..], unicode_case.isWhitespace);
            }
            return .{ .array = parts };
        },
        .lstrip, .rstrip => {
            const kept = if (arg) |chars| trimChars(text, chars) else unicode_case.trim(text);
            if (kept.len == 0) return .{ .string = "" };
            const start = @intFromPtr(kept.ptr) - @intFromPtr(text.ptr);
            return .{ .string = if (method == .lstrip) text[start..] else text[0 .. start + kept.len] };
        },
        .strip => return applyFilter(arena, .trim, .{ .string = text }, filter_args),
        inline .capitalize, .lower, .upper, .replace => |same| return applyFilter(arena, @field(Filter, @tagName(same)), .{ .string = text }, filter_args),
    }
}

/// Jinja's tests, also under the names `select` knows them by.
const Test = enum {
    boolean,
    defined,
    divisibleby,
    eq,
    equalto,
    even,
    false,
    float,
    ge,
    greaterthan,
    gt,
    in,
    integer,
    iterable,
    le,
    lessthan,
    lower,
    lt,
    mapping,
    ne,
    none,
    number,
    odd,
    sameas,
    sequence,
    string,
    true,
    undefined,
    upper,
    @"!=",
    @"<",
    @"<=",
    @"==",
    @">",
    @">=",
};

fn applyTest(arena: std.mem.Allocator, name: []const u8, v: Value, args: []const Value) RenderError!bool {
    const which = std.meta.stringToEnum(Test, name) orelse return error.EvalError;
    const operator: ?[]const u8 = switch (which) {
        .eq, .equalto, .@"==" => "==",
        .ne, .@"!=" => "!=",
        .lt, .lessthan, .@"<" => "<",
        .le, .@"<=" => "<=",
        .gt, .greaterthan, .@">" => ">",
        .ge, .@">=" => ">=",
        .in => "in",
        .divisibleby, .sameas => "",
        else => null,
    };
    if (args.len != @intFromBool(operator != null)) return error.EvalError;
    if (operator) |op| if (op.len != 0) return compare(op, v, args[0]);
    return switch (which) {
        .defined => !missing(v),
        .undefined => missing(v),
        .none => v == .null,
        .string => v == .string,
        .number => v == .integer or v == .float or v == .bool,
        .integer => v == .integer,
        .float => v == .float,
        .boolean => v == .bool,
        .true => v == .bool and v.bool,
        .false => v == .bool and !v.bool,
        .mapping => v == .object,
        .iterable, .sequence => v == .array or v == .string or v == .object or missing(v),
        .even, .odd => valueEql(try arith(arena, '%', v, .{ .integer = 2 }), .{ .integer = @intFromBool(which == .odd) }),
        .divisibleby => valueEql(try arith(arena, '%', v, args[0]), .{ .integer = 0 }),
        .sameas => std.meta.activeTag(v) == std.meta.activeTag(args[0]) and try compare("==", v, args[0]),
        .lower, .upper => {
            const text = try toString(arena, v);
            const lower = try unicode_case.lower(arena, text);
            const upper = try unicode_case.upper(arena, text);
            return !std.mem.eql(u8, lower, upper) and std.mem.eql(u8, text, if (which == .lower) lower else upper);
        },
        else => unreachable, // compared above
    };
}

/// Filters whose arguments name another filter or a test, or are values to format.
const VariadicFilter = enum { format, map, reject, rejectattr, select, selectattr };

fn callFilter(arena: std.mem.Allocator, name: []const u8, v: Value, positional: []const Value, kwargs: std.json.ObjectMap) RenderError!Value {
    if (std.meta.stringToEnum(VariadicFilter, name)) |filter| return callVariadic(arena, filter, v, positional, kwargs);
    const filter = std.meta.stringToEnum(Filter, name) orelse return error.EvalError;
    const names = filter.params();
    if (positional.len > names.len) return error.EvalError;
    var args: FilterArgs = @splat(null);
    for (positional, args[0..positional.len]) |value, *slot| slot.* = value;
    for (kwargs.keys(), kwargs.values()) |key, value| {
        const slot = for (names, 0..) |param, i| {
            if (std.mem.eql(u8, param, key)) break &args[i];
        } else return error.EvalError;
        if (slot.* != null) return error.EvalError;
        slot.* = value;
    }
    return applyFilter(arena, filter, v, args);
}

fn callVariadic(arena: std.mem.Allocator, filter: VariadicFilter, v: Value, args: []const Value, kwargs: std.json.ObjectMap) RenderError!Value {
    if (filter == .format) {
        if (kwargs.count() != 0) return error.EvalError;
        return formatString(arena, try toString(arena, v), newArray(arena, try arena.dupe(Value, args)));
    }
    const items: []const Value = if (truthy(v)) try iterate(arena, v) else &.{};
    var out: std.ArrayList(Value) = try .initCapacity(arena, items.len);
    if (filter == .map) {
        const attribute = kwargs.get("attribute");
        const fallback = kwargs.get("default");
        if (args.len == 0 and kwargs.count() != @as(usize, 1) + @intFromBool(fallback != null)) return error.EvalError;
        if (args.len != 0 and args[0] != .string) return error.EvalError;
        for (items) |item| {
            const mapped = if (args.len != 0) try callFilter(arena, args[0].string, item, args[1..], kwargs) else try attributeOf(item, attribute orelse return error.EvalError);
            out.appendAssumeCapacity(if (missing(mapped)) fallback orelse .null else mapped);
        }
        return newArray(arena, out.items);
    }
    const by_attribute = filter == .selectattr or filter == .rejectattr;
    const wanted = filter == .select or filter == .selectattr;
    if (kwargs.count() != 0 or (by_attribute and args.len == 0)) return error.EvalError;
    const condition = args[@intFromBool(by_attribute)..];
    if (condition.len != 0 and condition[0] != .string) return error.EvalError;
    for (items) |item| {
        const subject = if (by_attribute) try attributeOf(item, args[0]) else item;
        const holds = if (condition.len == 0) truthy(subject) else try applyTest(arena, condition[0].string, subject, condition[1..]);
        if (holds == wanted) out.appendAssumeCapacity(item);
    }
    return newArray(arena, out.items);
}

/// Jinja's `attribute` argument: a key, an index, or several joined by dots.
fn attributeOf(item: Value, attribute: Value) RenderError!Value {
    if (attribute == .integer) return indexValue(item, attribute);
    if (attribute != .string) return error.EvalError;
    var v = item;
    var parts = std.mem.splitScalar(u8, attribute.string, '.');
    while (parts.next()) |part| {
        const index = std.fmt.parseInt(i64, part, 10) catch null;
        v = try indexValue(v, if (index) |i| .{ .integer = i } else .{ .string = part });
    }
    return v;
}

/// What a Python loop visits: items, keys or characters; nothing for undefined.
fn iterate(arena: std.mem.Allocator, v: Value) RenderError![]const Value {
    if (v == .array) return v.array.items;
    return (try applyFilter(arena, .list, v, @splat(null))).array.items;
}

/// An item and what `sort`, `min`, `max` and `unique` compare it by.
const Keyed = struct {
    key: Value,
    item: Value,

    /// Text compares in lower case unless `case_sensitive`.
    fn all(arena: std.mem.Allocator, items: []const Value, attribute: ?Value, case_sensitive: ?Value) RenderError![]Keyed {
        const out = try arena.alloc(Keyed, items.len);
        const exact = if (case_sensitive) |c| truthy(c) else false;
        for (items, out) |item, *slot| {
            const key = if (attribute == null or attribute.? == .null) item else try attributeOf(item, attribute.?);
            slot.* = .{ .key = if (exact or key != .string) key else .{ .string = try unicode_case.lower(arena, key.string) }, .item = item };
        }
        return out;
    }

    /// Equal items keep their order, also in reverse, as in Python.
    fn sort(arena: std.mem.Allocator, entries: []Keyed, reverse: ?Value) RenderError!Value {
        var order: Order = .{ .before = if (reverse != null and truthy(reverse.?)) .gt else .lt };
        std.mem.sort(Keyed, entries, &order, Order.lessThan);
        if (order.failed) return error.EvalError;
        const items = try arena.alloc(Value, entries.len);
        for (items, entries) |*item, entry| item.* = entry.item;
        return newArray(arena, items);
    }

    const Order = struct {
        before: std.math.Order,
        failed: bool = false,

        fn lessThan(self: *Order, a: Keyed, b: Keyed) bool {
            const order = orderOf(a.key, b.key) orelse {
                self.failed = true;
                return false;
            };
            return order == self.before;
        }
    };
};

const FilterArgs = [4]?Value;

const Filter = enum {
    abs,
    capitalize,
    count,
    d,
    default,
    dictsort,
    e,
    escape,
    first,
    float,
    fromjson,
    int,
    items,
    join,
    keys,
    last,
    length,
    list,
    lower,
    max,
    min,
    replace,
    reverse,
    round,
    sort,
    string,
    sum,
    title,
    tojson,
    trim,
    truncate,
    unique,
    upper,
    urlencode,
    values,

    /// Jinja's parameter names, in positional order.
    fn params(self: Filter) []const []const u8 {
        return switch (self) {
            .default, .d => &.{ "default_value", "boolean" },
            .dictsort => &.{ "case_sensitive", "by", "reverse" },
            .float => &.{"default"},
            .int => &.{ "default", "base" },
            .join => &.{ "d", "attribute" },
            .max, .min, .unique => &.{ "case_sensitive", "attribute" },
            .replace => &.{ "old", "new", "count" },
            .round => &.{ "precision", "method" },
            .sort => &.{ "reverse", "case_sensitive", "attribute" },
            .sum => &.{ "attribute", "start" },
            .tojson => &.{"indent"},
            .trim => &.{"chars"},
            .truncate => &.{ "length", "killwords", "end", "leeway" },
            .abs, .capitalize, .count, .e, .escape, .first, .fromjson, .items, .keys, .last, .length, .list, .lower, .reverse, .string, .title, .upper, .urlencode, .values => &.{},
        };
    }
};

fn applyFilter(arena: std.mem.Allocator, filter: Filter, input: Value, args: FilterArgs) RenderError!Value {
    const arg, const arg2, const arg3, const arg4 = args;
    const v = if (input == .bool and (filter == .abs or filter == .round)) Value{ .integer = @intFromBool(input.bool) } else input;
    switch (filter) {
        .tojson => {
            if (missing(v)) return error.EvalError;
            try checkWalk(v);
            var out: std.Io.Writer.Allocating = .init(arena);
            writeJson(arena, &out.writer, v) catch return error.OutOfMemory;
            return .{ .string = out.written() };
        },
        .fromjson => {
            const s = switch (v) {
                .string => |str| str,
                else => return error.EvalError,
            };
            return parseJson(arena, s);
        },
        .float => {
            // A failed conversion yields the default (the argument as given, else
            // 0). Undefined without a default is an error, as
            // Jinja's Undefined raises on float().
            if (toFloat(v)) |f| return .{ .float = f };
            return arg orelse if (missing(v)) error.EvalError else .{ .float = 0 };
        },
        .int => {
            const base: i64 = if (arg2) |b| toInt(b) orelse return error.EvalError else 10;
            if (v == .string and base != 10) if (parseBase(v.string, base)) |i| return .{ .integer = i };
            if (toInt(v)) |i| return .{ .integer = i };
            return arg orelse if (missing(v)) error.EvalError else .{ .integer = 0 };
        },
        .abs => {
            // Jinja abs() on a string raises TypeError; only numbers pass.
            return switch (v) {
                // -i64.min overflows; promote that one case to float.
                .integer => |i| if (i == std.math.minInt(i64)) .{ .float = -@as(f64, @floatFromInt(i)) } else .{ .integer = if (i < 0) -i else i },
                .float => |f| .{ .float = @abs(f) },
                else => error.EvalError,
            };
        },
        .round => {
            // Jinja `round(value, precision=0, method='common')`: only numbers
            // round (strings raise TypeError in Jinja), 'common' is Python's
            // half-even, 'ceil'/'floor' scale then ceil/floor, anything else
            // is a FilterArgumentError. Precision truncates via int().
            const f = switch (v) {
                .integer => |i| @as(f64, @floatFromInt(i)),
                .float => |x| x,
                else => return error.EvalError,
            };
            if (!std.math.isFinite(f)) return error.EvalError;
            const nd: i64 = if (arg) |a| toInt(a) orelse return error.EvalError else 0;
            const method: []const u8 = if (arg2) |m| try toString(arena, m) else "common";
            if (std.mem.eql(u8, method, "common")) {
                if (v == .integer and nd >= 0) return v;
                const rounded = rounding.roundHalfEven(f, nd);
                // Python round(int, nd) stays int; round(float, nd) stays float.
                if (v == .integer) {
                    const as_int = jv.floatToInt(rounded) orelse return error.EvalError;
                    return .{ .integer = as_int };
                }
                return .{ .float = rounded };
            } else if (std.mem.eql(u8, method, "ceil") or std.mem.eql(u8, method, "floor")) {
                // nd is an int() already. Scale by 10^nd, within the domain of
                // roundHalfEven; a result that is not finite is an error.
                if (nd > 308 or nd < -308) return error.EvalError;
                const scale = std.math.pow(f64, 10, @floatFromInt(nd));
                const scaled = f * scale;
                if (!std.math.isFinite(scaled)) return error.EvalError;
                const r = if (std.mem.eql(u8, method, "ceil")) @ceil(scaled) else @floor(scaled);
                const result = r / scale;
                if (!std.math.isFinite(result)) return error.EvalError;
                return .{ .float = result };
            }
            return error.EvalError;
        },
        .default, .d => {
            // Jinja `default(value, default_value='', boolean=False)`: the
            // second argument, when true, also substitutes falsy values.
            const use_boolean = if (arg2) |b| truthy(b) else false;
            if (missing(v) or (use_boolean and !truthy(v))) return arg orelse .{ .string = "" };
            return v;
        },
        .urlencode => {
            var out: std.Io.Writer.Allocating = .init(arena);
            if (v == .object) {
                for (v.object.keys(), v.object.values(), 0..) |key, value, i| {
                    if (i != 0) out.writer.writeByte('&') catch return error.OutOfMemory;
                    writeQueryPart(&out.writer, key) catch return error.OutOfMemory;
                    out.writer.writeByte('=') catch return error.OutOfMemory;
                    writeQueryPart(&out.writer, try toString(arena, value)) catch return error.OutOfMemory;
                }
            } else std.Uri.Component.percentEncode(&out.writer, try toString(arena, v), isUnquoted) catch return error.OutOfMemory;
            return .{ .string = out.written() };
        },
        .string => {
            return .{ .string = try toString(arena, v) };
        },
        .upper => {
            return .{ .string = try unicode_case.upper(arena, try toString(arena, v)) };
        },
        .lower => {
            return .{ .string = try unicode_case.lower(arena, try toString(arena, v)) };
        },
        .trim => {
            const s = try toString(arena, v);
            // Jinja trim(value, chars=None): with chars, strip those code
            // points (Python str.strip(chars)); without, Unicode whitespace.
            if (arg) |a| {
                const chars = try toString(arena, a);
                return .{ .string = trimChars(s, chars) };
            }
            return .{ .string = unicode_case.trim(s) };
        },
        .capitalize => {
            return .{ .string = try (unicode_case.capitalize(arena, try toString(arena, v)) catch error.OutOfMemory) };
        },
        .title => {
            // Unlike `str.title`, a word ends only at a space, "-" or an opening bracket.
            var out: std.ArrayList(u8) = .empty;
            var rest: []const u8 = try toString(arena, v);
            while (rest.len != 0) {
                const start = unicode_case.trimStartWhere(rest, isWordGap);
                try out.appendSlice(arena, rest[0 .. rest.len - start.len]);
                const len = unicode_case.findWhere(start, isWordGap);
                try out.appendSlice(arena, try unicode_case.capitalize(arena, start[0..len]));
                rest = start[len..];
            }
            return .{ .string = out.items };
        },
        .e, .escape => {
            var out: std.ArrayList(u8) = .empty;
            for (try toString(arena, v)) |byte| switch (byte) {
                '&' => try out.appendSlice(arena, "&amp;"),
                '<' => try out.appendSlice(arena, "&lt;"),
                '>' => try out.appendSlice(arena, "&gt;"),
                '"' => try out.appendSlice(arena, "&#34;"),
                '\'' => try out.appendSlice(arena, "&#39;"),
                else => try out.append(arena, byte),
            };
            return .{ .string = out.items };
        },
        .truncate => {
            const text = try toString(arena, v);
            const end = if (arg3) |a| try toString(arena, a) else "...";
            const length = std.math.cast(usize, if (arg) |a| toInt(a) orelse return error.EvalError else 255) orelse return error.EvalError;
            const leeway = std.math.cast(usize, if (arg4) |a| toInt(a) orelse return error.EvalError else 5) orelse return error.EvalError;
            const kept = std.math.sub(usize, length, unicode_case.codepointCount(end)) catch return error.EvalError;
            if (unicode_case.codepointCount(text) <= length +| leeway) return .{ .string = text };
            var cut = text[0..byteOffset(text, kept)];
            if (arg2 == null or !truthy(arg2.?)) cut = cut[0 .. std.mem.findScalarLast(u8, cut, ' ') orelse cut.len];
            return .{ .string = try std.mem.concat(arena, u8, &.{ cut, end }) };
        },
        .sort => {
            try checkWalk(v);
            return Keyed.sort(arena, try Keyed.all(arena, try iterate(arena, v), arg3, arg2), arg);
        },
        .dictsort => {
            if (v != .object) return error.EvalError;
            try checkWalk(v);
            const by = if (arg2) |a| try toString(arena, a) else "key";
            const column: i64 = if (std.mem.eql(u8, by, "key")) 0 else if (std.mem.eql(u8, by, "value")) 1 else return error.EvalError;
            const pairs = try applyFilter(arena, .items, v, @splat(null));
            return Keyed.sort(arena, try Keyed.all(arena, pairs.array.items, .{ .integer = column }, arg), arg3);
        },
        .min, .max => {
            try checkWalk(v);
            const entries = try Keyed.all(arena, try iterate(arena, v), arg2, arg);
            if (entries.len == 0) return missing_value;
            var best = entries[0];
            for (entries[1..]) |entry| {
                const order = orderOf(entry.key, best.key) orelse return error.EvalError;
                if (order == @as(std.math.Order, if (filter == .min) .lt else .gt)) best = entry;
            }
            return best.item;
        },
        .sum => {
            var total: Value = arg2 orelse .{ .integer = 0 };
            for (try iterate(arena, v)) |item| total = try arith(arena, '+', total, if (arg) |a| try attributeOf(item, a) else item);
            return total;
        },
        .unique => {
            try checkWalk(v);
            const entries = try Keyed.all(arena, try iterate(arena, v), arg2, arg);
            var kept: std.ArrayList(Value) = .empty;
            for (entries, 0..) |entry, i| {
                const seen = for (entries[0..i]) |other| {
                    if (valueEql(entry.key, other.key)) break true;
                } else false;
                if (!seen) try kept.append(arena, entry.item);
            }
            return newArray(arena, kept.items);
        },
        .reverse => {
            const items = try arena.dupe(Value, try iterate(arena, v));
            std.mem.reverse(Value, items);
            const reversed = newArray(arena, items);
            return if (v == .string) .{ .string = try joinArray(arena, reversed, "") } else reversed;
        },
        .replace => {
            const text = try toString(arena, v);
            const from = try toString(arena, arg orelse return error.EvalError);
            const to = try toString(arena, arg2 orelse return error.EvalError);
            // Python replaces the empty string before every code point and at the end.
            const found = if (from.len == 0) unicode_case.codepointCount(text) + 1 else std.mem.count(u8, text, from);
            const limit: i64 = if (arg3) |count| if (count == .null) -1 else toInt(count) orelse return error.EvalError else -1;
            const times = if (limit < 0) found else @min(found, std.math.cast(usize, limit) orelse found);
            const growth = std.math.mul(usize, times, to.len) catch return error.OutOfMemory;
            const len = std.math.add(usize, text.len - times * from.len, growth) catch return error.OutOfMemory;
            var out = try std.ArrayList(u8).initCapacity(arena, len);
            var rest = text;
            for (0..times) |i| {
                const at = if (from.len != 0) std.mem.find(u8, rest, from).? else if (i == 0) 0 else unicode_case.firstCodepointLen(rest);
                out.appendSliceAssumeCapacity(rest[0..at]);
                out.appendSliceAssumeCapacity(to);
                rest = rest[at + from.len ..];
            }
            out.appendSliceAssumeCapacity(rest);
            return .{ .string = out.items };
        },
        .length, .count => {
            return .{
                .integer = switch (v) {
                    .array => |a| @intCast(a.items.len),
                    .object => |o| @intCast(o.count()),
                    .number_string => if (missing(v)) 0 else return error.EvalError,
                    // Jinja/Python len() counts code points, not UTF-8 bytes.
                    .string => |s| @intCast(unicode_case.codepointCount(s)),
                    else => return error.EvalError,
                },
            };
        },
        .first => {
            return switch (v) {
                .array => |a| if (a.items.len > 0) a.items[0] else missing_value,
                .string, .number_string => |s| if (s.len > 0) .{ .string = s[0..unicode_case.firstCodepointLen(s)] } else missing_value,
                .object => |o| blk: {
                    var it = o.iterator();
                    break :blk if (it.next()) |kv| .{ .string = kv.key_ptr.* } else missing_value;
                },
                else => error.EvalError,
            };
        },
        .last => {
            return switch (v) {
                .array => |a| if (a.items.len > 0) a.items[a.items.len - 1] else missing_value,
                .string, .number_string => |s| if (s.len > 0) .{ .string = s[s.len - unicode_case.lastCodepointLen(s) ..] } else missing_value,
                .object => |o| blk: {
                    var it = o.iterator();
                    var key: ?[]const u8 = null;
                    while (it.next()) |kv| key = kv.key_ptr.*;
                    break :blk if (key) |k| .{ .string = k } else missing_value;
                },
                else => error.EvalError,
            };
        },
        .join => {
            const sep = if (arg) |a| try toString(arena, a) else "";
            if (arg2 == null) return .{ .string = try joinArray(arena, v, sep) };
            const items = try arena.dupe(Value, try iterate(arena, v));
            for (items) |*item| item.* = try attributeOf(item.*, arg2.?);
            return .{ .string = try joinArray(arena, newArray(arena, items), sep) };
        },
        .list => {
            // Jinja list(): arrays pass through, objects list their keys,
            // strings list their code points, undefined gives an empty list;
            // none and other scalars are errors (not iterable).
            return switch (v) {
                .array => v,
                .object => applyFilter(arena, .keys, v, args),
                .string, .number_string => |s| blk: {
                    var arr: std.json.Array = .init(arena);
                    var pos: usize = 0;
                    while (pos < s.len) {
                        const len_bytes = unicode_case.firstCodepointLen(s[pos..]);
                        try arr.append(.{ .string = s[pos .. pos + len_bytes] });
                        pos += len_bytes;
                    }
                    break :blk .{ .array = arr };
                },
                else => error.EvalError,
            };
        },
        .items, .keys, .values => {
            if (missing(v)) return .{ .array = .init(arena) };
            if (v != .object) return error.EvalError;
            const items = try arena.alloc(Value, v.object.count());
            for (items, v.object.keys(), v.object.values()) |*item, key, value| item.* = switch (filter) {
                .keys => .{ .string = key },
                .values => value,
                else => newArray(arena, try arena.dupe(Value, &.{ .{ .string = key }, value })),
            };
            return newArray(arena, items);
        },
    }
}

/// What Jinja's `title` takes for the space between words.
fn isWordGap(cp: u21) bool {
    return unicode_case.isWhitespace(cp) or switch (cp) {
        '-', '(', '{', '[', '<' => true,
        else => false,
    };
}

/// JSON as Jinja's `tojson` writes it: sorted keys, and characters that HTML or
/// ASCII lack escaped. `v` has passed `checkWalk`.
fn writeJson(arena: std.mem.Allocator, w: *std.Io.Writer, v: Value) (std.Io.Writer.Error || error{OutOfMemory})!void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.print("{}", .{b}),
        .integer => |i| try w.print("{d}", .{i}),
        .float => |f| if (std.math.isFinite(f)) {
            try python_float.write(w, f);
        } else try w.writeAll(if (std.math.isNan(f)) "NaN" else if (f < 0) "-Infinity" else "Infinity"),
        .number_string => |text| try w.writeAll(text),
        .string => |text| try writeJsonText(w, text),
        .array => |a| {
            try w.writeByte('[');
            for (a.items, 0..) |item, i| {
                if (i != 0) try w.writeAll(", ");
                try writeJson(arena, w, item);
            }
            try w.writeByte(']');
        },
        .object => |o| {
            const keys = try arena.dupe([]const u8, o.keys());
            sort_strings.sort(keys);
            try w.writeByte('{');
            for (keys, 0..) |key, i| {
                if (i != 0) try w.writeAll(", ");
                try writeJsonText(w, key);
                try w.writeAll(": ");
                try writeJson(arena, w, o.get(key).?);
            }
            try w.writeByte('}');
        },
    }
}

fn writeJsonText(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    // The encoder requires valid UTF-8 to escape it.
    const options: std.json.Stringify.Options = .{ .escape_unicode = std.unicode.utf8ValidateSlice(text) };
    try w.writeByte('"');
    var start: usize = 0;
    for (text, 0..) |byte, i| switch (byte) {
        '<', '>', '&', '\'' => {
            try std.json.Stringify.encodeJsonStringChars(text[start..i], options, w);
            try w.print("\\u{x:0>4}", .{byte});
            start = i + 1;
        },
        else => {},
    };
    try std.json.Stringify.encodeJsonStringChars(text[start..], options, w);
    try w.writeByte('"');
}

/// JSON from a device or broker. Printing recurses, so deep nesting is refused.
pub fn parseJson(arena: std.mem.Allocator, text: []const u8) RenderError!Value {
    const value = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch return error.EvalError;
    return if (jv.exceedsDepth(value, jv.max_value_depth)) error.EvalError else value;
}

/// Python `int(text, base)`, whose prefix (`0x`) is optional.
fn parseBase(text: []const u8, base: i64) ?i64 {
    var digits = unicode_case.trim(text);
    const negative = std.mem.startsWith(u8, digits, "-");
    if (negative or std.mem.startsWith(u8, digits, "+")) digits = digits[1..];
    const prefix: []const u8 = switch (base) {
        2 => "0b",
        8 => "0o",
        16 => "0x",
        else => "",
    };
    if (std.ascii.startsWithIgnoreCase(digits, prefix)) digits = digits[prefix.len..];
    if (digits.len == 0 or !std.ascii.isAlphanumeric(digits[0]) or base < 2 or base > 36) return null;
    const value = std.fmt.parseInt(i64, digits, @intCast(base)) catch return null;
    return if (negative) -value else value;
}

fn isQueryUnquoted(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "_.-~", byte) != null;
}

/// Jinja's `urlencode` of a plain string keeps slashes.
fn isUnquoted(byte: u8) bool {
    return byte == '/' or isQueryUnquoted(byte);
}

fn writeQueryPart(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    var words = std.mem.splitScalar(u8, text, ' ');
    try std.Uri.Component.percentEncode(w, words.first(), isQueryUnquoted);
    while (words.next()) |word| {
        try w.writeByte('+');
        try std.Uri.Component.percentEncode(w, word, isQueryUnquoted);
    }
}

/// Python escapes of a string literal; unknown ones keep their backslash.
fn unescape(arena: std.mem.Allocator, raw: []const u8) RenderError![]const u8 {
    var out = try std.ArrayList(u8).initCapacity(arena, raw.len);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] != '\\') {
            out.appendAssumeCapacity(raw[i]);
            continue;
        }
        i += 1; // findQuote never ends a literal inside an escape
        switch (raw[i]) {
            'n' => out.appendAssumeCapacity('\n'),
            'r' => out.appendAssumeCapacity('\r'),
            't' => out.appendAssumeCapacity('\t'),
            '\\', '\'', '"' => |byte| out.appendAssumeCapacity(byte),
            'x', 'u' => |kind| {
                const digits: usize = if (kind == 'x') 2 else 4;
                if (raw.len - i <= digits) return error.ParseError;
                const cp = std.fmt.parseInt(u16, raw[i + 1 ..][0..digits], 16) catch return error.ParseError;
                var utf8: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &utf8) catch return error.ParseError;
                out.appendSliceAssumeCapacity(utf8[0..len]);
                i += digits;
            },
            else => |byte| out.appendSliceAssumeCapacity(&.{ '\\', byte }),
        }
    }
    return out.items;
}

const Format = struct {
    fill: []const u8 = " ",
    alignment: enum { default, left, right, center, after_sign } = .default,
    plus: bool = false,
    width: usize = 0,
    precision: ?u8 = null,
    /// 0 without one.
    conversion: u8 = 0,

    /// Width and precision at the start of `text`; returns what follows.
    fn takeSize(self: *Format, text: []const u8) RenderError![]const u8 {
        var rest = text;
        const width = rest[0 .. std.mem.findNone(u8, rest, "0123456789") orelse rest.len];
        if (width.len != 0) self.width = std.fmt.parseInt(u16, width, 10) catch return error.EvalError;
        rest = rest[width.len..];
        if (!std.mem.startsWith(u8, rest, ".")) return rest;
        const digits = rest[1..][0 .. std.mem.findNone(u8, rest[1..], "0123456789") orelse rest.len - 1];
        self.precision = if (digits.len == 0) 0 else std.fmt.parseInt(u8, digits, 10) catch return error.EvalError;
        return rest[1 + digits.len ..];
    }

    /// The part after ":" of a `str.format` field:
    /// `[[fill]align][sign][0][width][.precision][type]`.
    fn parseField(text: []const u8) RenderError!Format {
        var out: Format = .{};
        var rest = text;
        const first = unicode_case.firstCodepointLen(rest);
        if (rest.len > first and std.mem.findScalar(u8, "<>^", rest[first]) != null) {
            out.fill = rest[0..first];
            rest = rest[first..];
        }
        if (rest.len != 0 and std.mem.findScalar(u8, "<>^", rest[0]) != null) {
            out.alignment = switch (rest[0]) {
                '<' => .left,
                '>' => .right,
                else => .center,
            };
            rest = rest[1..];
        }
        if (rest.len != 0 and (rest[0] == '+' or rest[0] == '-')) {
            out.plus = rest[0] == '+';
            rest = rest[1..];
        }
        if (out.alignment == .default and std.mem.startsWith(u8, rest, "0")) {
            out.fill = "0";
            out.alignment = .after_sign;
        }
        rest = try out.takeSize(rest);
        if (rest.len > 1) return error.EvalError;
        if (rest.len == 1) out.conversion = rest[0];
        return out;
    }
};

/// Append `text`, a number with an optional sign or other text, in its width.
fn appendPadded(out: *std.ArrayList(u8), arena: std.mem.Allocator, text: []const u8, number: bool, format: Format) RenderError!void {
    const signed = number and text.len != 0 and (text[0] == '-' or text[0] == '+');
    const sign: []const u8 = if (signed) text[0..1] else if (number and format.plus) "+" else "";
    const body = text[@intFromBool(signed)..];
    const padding = format.width -| (sign.len + unicode_case.codepointCount(body));
    const before = switch (format.alignment) {
        .default => if (number) padding else 0,
        .left => 0,
        .right, .after_sign => padding,
        .center => padding / 2,
    };
    if (format.alignment == .after_sign) try out.appendSlice(arena, sign);
    for (0..before) |_| try out.appendSlice(arena, format.fill);
    if (format.alignment != .after_sign) try out.appendSlice(arena, sign);
    try out.appendSlice(arena, body);
    for (before..padding) |_| try out.appendSlice(arena, format.fill);
}

fn appendFormatted(out: *std.ArrayList(u8), arena: std.mem.Allocator, v: Value, format: Format) RenderError!void {
    const number = v == .integer or v == .float or v == .bool;
    switch (format.conversion) {
        0, 's' => {
            const text = try toString(arena, v);
            const digits = format.precision orelse return appendPadded(out, arena, text, number and format.conversion == 0, format);
            if (number and format.conversion == 0) return error.EvalError;
            return appendPadded(out, arena, text[0..byteOffset(text, digits)], false, format);
        },
        'd', 'i', 'x', 'X' => {
            if (!number or format.precision != null) return error.EvalError;
            const i = toInt(v) orelse return error.EvalError;
            const sign = if (i < 0) "-" else "";
            const text = switch (format.conversion) {
                'x' => try arena.print("{s}{x}", .{ sign, @abs(i) }),
                'X' => try arena.print("{s}{X}", .{ sign, @abs(i) }),
                else => try arena.print("{d}", .{i}),
            };
            return appendPadded(out, arena, text, true, format);
        },
        'f' => {
            if (!number) return error.EvalError;
            const digits: usize = format.precision orelse 6;
            const text = try arena.print("{[value]d:.[digits]}", .{ .value = rounding.roundHalfEven(toFloat(v).?, @intCast(digits)), .digits = digits });
            return appendPadded(out, arena, text, true, format);
        },
        else => return error.EvalError,
    }
}

/// Python `%` formatting with `%s`, `%d`, `%i`, `%x`, `%X`, `%f` and `%%`, each
/// with `-`, `+`, `0`, a width and a precision. An array operand supplies one
/// value per conversion, as a tuple does.
fn formatString(arena: std.mem.Allocator, format: []const u8, operand: Value) RenderError!Value {
    const single = [1]Value{operand};
    const values: []const Value = if (operand == .array) operand.array.items else &single;
    var out: std.ArrayList(u8) = .empty;
    var used: usize = 0;
    var rest = format;
    while (std.mem.findScalar(u8, rest, '%')) |at| {
        try out.appendSlice(arena, rest[0..at]);
        rest = rest[at + 1 ..];
        var spec: Format = .{ .alignment = .right };
        while (rest.len != 0) : (rest = rest[1..]) switch (rest[0]) {
            '-' => spec.alignment = .left,
            '+' => spec.plus = true,
            '0' => if (spec.alignment != .left) {
                spec.alignment = .after_sign;
                spec.fill = "0";
            },
            else => break,
        };
        if (spec.alignment == .left) spec.fill = " ";
        rest = try spec.takeSize(rest);
        if (rest.len == 0) return error.EvalError;
        spec.conversion = rest[0];
        rest = rest[1..];
        if (spec.conversion == '%') {
            try out.append(arena, '%');
            continue;
        }
        if (used == values.len) return error.EvalError;
        try appendFormatted(&out, arena, values[used], spec);
        used += 1;
    }
    try out.appendSlice(arena, rest);
    if (used != values.len) return error.EvalError;
    return .{ .string = out.items };
}

/// Python `str.format` with `{}`, `{0}` and `{name}`, each with an optional
/// format after ":".
fn formatFields(arena: std.mem.Allocator, text: []const u8, args: []const Value, kwargs: std.json.ObjectMap) RenderError!Value {
    var out: std.ArrayList(u8) = .empty;
    var next: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        const brace = c == '{' or c == '}';
        if (!brace or (i + 1 < text.len and text[i + 1] == c)) {
            try out.append(arena, c);
            i += @intFromBool(brace);
            continue;
        }
        const end = if (c == '{') std.mem.findScalarPos(u8, text, i, '}') orelse return error.EvalError else return error.EvalError;
        const field = text[i + 1 .. end];
        i = end;
        const colon = std.mem.findScalar(u8, field, ':') orelse field.len;
        const name = field[0..colon];
        const at: ?usize = if (name.len == 0) next else std.fmt.parseInt(usize, name, 10) catch null;
        if (name.len == 0) next += 1;
        const v = if (at) |index| if (index < args.len) args[index] else return error.EvalError else kwargs.get(name) orelse return error.EvalError;
        try appendFormatted(&out, arena, v, try .parseField(field[@min(colon + 1, field.len)..]));
    }
    return .{ .string = out.items };
}

// --- Operators ---

/// Jinja/Python `**`. Exact i64 for non-negative integer exponents that
/// fit; float otherwise (negative exponent, float operands). A negative
/// base with a fractional exponent (complex in Python) and 0 to a negative
/// power are EvalErrors, as is float overflow.
fn powValue(l: Value, r: Value) RenderError!Value {
    if (l == .integer and r == .integer and r.integer >= 0) {
        // Exponentiate in i128 with checked multiplies; a result that
        // leaves i64 range falls back to float pow (Python bignum parity
        // is out of scope for this bounded engine).
        var result: i128 = 1;
        var base: i128 = l.integer;
        var exp: u64 = @intCast(r.integer);
        while (exp != 0) : (exp >>= 1) {
            if (exp & 1 != 0) {
                const m1 = @mulWithOverflow(result, base);
                if (m1[1] != 0) return powFloat(l, r);
                result = m1[0];
                if (result > std.math.maxInt(i64) or result < std.math.minInt(i64)) return powFloat(l, r);
            }
            if (exp >> 1 != 0) {
                const m2 = @mulWithOverflow(base, base);
                if (m2[1] != 0) return powFloat(l, r);
                base = m2[0];
            }
        }
        return .{ .integer = @intCast(result) };
    }
    return powFloat(l, r);
}

fn powFloat(l: Value, r: Value) RenderError!Value {
    const a = toFloat(l) orelse return error.EvalError;
    const b = toFloat(r) orelse return error.EvalError;
    if (a == 0 and b < 0) return error.EvalError;
    if (a < 0 and b != @trunc(b)) return error.EvalError;
    const result = std.math.pow(f64, a, b);
    if (!std.math.isFinite(result)) return error.EvalError;
    return .{ .float = result };
}

/// Text and lists join with `+` and repeat with `*`. Text is never read as a
/// number here, as Python refuses that.
fn arith(arena: std.mem.Allocator, op: u8, left: Value, right: Value) RenderError!Value {
    // Python counts a boolean as the integer 0 or 1.
    const l: Value = if (left == .bool) .{ .integer = @intFromBool(left.bool) } else left;
    const r: Value = if (right == .bool) .{ .integer = @intFromBool(right.bool) } else right;
    if (op == '*' and r == .integer and (l == .string or l == .array)) return repeat(arena, l, r.integer);
    if (op == '*' and l == .integer and (r == .string or r == .array)) return repeat(arena, r, l.integer);
    if (op == '+' and l == .string and r == .string) return .{ .string = try std.mem.concat(arena, u8, &.{ l.string, r.string }) };
    if (op == '+' and l == .array and r == .array) return newArray(arena, try std.mem.concat(arena, Value, &.{ l.array.items, r.array.items }));
    if (l == .string or r == .string) return error.EvalError;
    if (op == 'P') return powValue(l, r);
    // Integer arithmetic when both are integers (except true division).
    if (l == .integer and r == .integer and op != '/') {
        const a = l.integer;
        const b = r.integer;
        return switch (op) {
            // Checked, not wrapping: `maxInt + 1` must fail. A silent sign
            // change would put a sensor on the wrong side of a threshold.
            '+' => if (@addWithOverflow(a, b)[1] != 0) error.EvalError else .{ .integer = a + b },
            '-' => if (@subWithOverflow(a, b)[1] != 0) error.EvalError else .{ .integer = a - b },
            '*' => if (@mulWithOverflow(a, b)[1] != 0) error.EvalError else .{ .integer = a * b },
            // b == 0 is an error; a == minInt with b == -1 would overflow @divFloor/@mod.
            'F' => if (b == 0 or (a == std.math.minInt(i64) and b == -1)) error.EvalError else .{ .integer = @divFloor(a, b) },
            '%' => if (b == 0 or (a == std.math.minInt(i64) and b == -1)) error.EvalError else .{ .integer = @mod(a, b) },
            else => error.EvalError,
        };
    }
    const a = toFloat(l) orelse return error.EvalError;
    const b = toFloat(r) orelse return error.EvalError;
    return switch (op) {
        '+' => .{ .float = a + b },
        '-' => .{ .float = a - b },
        '*' => .{ .float = a * b },
        '/' => if (b == 0) error.EvalError else .{ .float = a / b },
        'F' => if (b == 0) error.EvalError else .{ .float = floatDivmod(a, b)[0] },
        '%' => if (b == 0) error.EvalError else .{ .float = floatDivmod(a, b)[1] },
        else => error.EvalError,
    };
}

fn newArray(arena: std.mem.Allocator, items: []Value) Value {
    return .{ .array = .fromOwnedSlice(arena, items) };
}

fn repeat(arena: std.mem.Allocator, v: Value, times: i64) RenderError!Value {
    const count = std.math.cast(usize, @max(times, 0)) orelse return error.OutOfMemory;
    return if (v == .string) .{ .string = try repeatSlice(u8, arena, v.string, count) } else newArray(arena, try repeatSlice(Value, arena, v.array.items, count));
}

fn repeatSlice(comptime T: type, arena: std.mem.Allocator, unit: []const T, count: usize) RenderError![]T {
    const out = try arena.alloc(T, std.math.mul(usize, unit.len, count) catch return error.OutOfMemory);
    if (unit.len != 0) for (0..count) |i| @memcpy(out[i * unit.len ..][0..unit.len], unit);
    return out;
}

/// Python `divmod` for a nonzero divisor, whose sign the remainder takes. Float
/// `@mod` is not used: with a negative divisor its result depends on the
/// optimization mode.
fn floatDivmod(a: f64, b: f64) [2]f64 {
    var mod = @rem(a, @abs(b));
    var div = (a - mod) / b;
    if (mod == 0) {
        mod = std.math.copysign(@as(f64, 0), b);
    } else if ((b < 0) != (mod < 0)) {
        mod += b;
        div -= 1;
    }
    // `div` is integral up to rounding.
    return .{ if (div == 0) std.math.copysign(@as(f64, 0), a / b) else @round(div), mod };
}

/// Three-way numeric comparison with Python semantics. Integer-vs-integer
/// compares exactly in i64; int-vs-float compares the integer against the
/// float's truncated integer part plus its fraction, so large integers are
/// never collapsed through f64 (`2**53+1 == float(2**53)` is false in
/// Python but true if both sides are cast to f64). NaN is unordered, so it
/// compares equal to nothing and greater/less than nothing.
fn numericCmp(l: Value, r: Value) ?std.math.Order {
    if (l == .integer and r == .integer) return std.math.order(l.integer, r.integer);
    const a = toFloat(l) orelse return null;
    const b = toFloat(r) orelse return null;
    if (std.math.isNan(a) or std.math.isNan(b)) return null;
    if ((l == .integer and r == .float) or (l == .float and r == .integer)) {
        // Exact int/float path: compare the int with trunc(float) in i64,
        // breaking the tie with the float's fractional part.
        const int_val: i64 = if (l == .integer) l.integer else r.integer;
        const float_val: f64 = if (l == .float) a else b;
        const int_vs_float: std.math.Order = if (!std.math.isFinite(float_val) or float_val >= 0x1p63 or float_val < -0x1p63) blk: {
            // Every i64 lies below +2^63 and above -2^63 (infinities too).
            break :blk if (float_val > 0) .lt else .gt;
        } else blk: {
            const trunc_val: i64 = @intFromFloat(float_val);
            const ord = std.math.order(int_val, trunc_val);
            if (ord != .eq) break :blk ord;
            // int == trunc(float): the fraction decides. float - trunc
            // rounds to a float in (-1, 1); for |float| < 2^53 the cast
            // back is exact, and beyond 2^53 floats are integral anyway.
            const frac = float_val - @as(f64, @floatFromInt(trunc_val));
            break :blk std.math.Order.invert(std.math.order(frac, @as(f64, 0)));
        };
        return if (l == .integer) int_vs_float else std.math.Order.invert(int_vs_float);
    }
    return std.math.order(a, b);
}

/// Two strings order by code point, two lists by their first difference. A
/// string against a number is an error in Python; here the string is read as a
/// number. Null for what has no order. One side has passed `checkWalk`.
fn orderOf(l: Value, r: Value) ?std.math.Order {
    if (l == .string and r == .string) return std.mem.order(u8, l.string, r.string);
    if (l != .array or r != .array) return numericCmp(l, r);
    const common = @min(l.array.items.len, r.array.items.len);
    for (l.array.items[0..common], r.array.items[0..common]) |a, b| if (!valueEql(a, b)) return orderOf(a, b);
    return std.math.order(l.array.items.len, r.array.items.len);
}

fn compare(op: []const u8, l: Value, r: Value) RenderError!bool {
    try checkWalk(l);
    if (std.mem.eql(u8, op, "in")) return try contains(r, l);
    if (std.mem.eql(u8, op, "==")) return valueEql(l, r);
    if (std.mem.eql(u8, op, "!=")) return !valueEql(l, r);
    const ord = orderOf(l, r) orelse return error.EvalError;
    if (std.mem.eql(u8, op, "<")) return ord == .lt;
    if (std.mem.eql(u8, op, "<=")) return ord != .gt;
    if (std.mem.eql(u8, op, ">")) return ord == .gt;
    return ord != .lt;
}

fn contains(haystack: Value, needle: Value) RenderError!bool {
    return switch (haystack) {
        .array => |a| {
            for (a.items) |it| if (valueEql(it, needle)) return true;
            return false;
        },
        .object => |o| switch (needle) {
            .string => |s| o.contains(s),
            else => false,
        },
        .string => |s| switch (needle) {
            .string => |n| std.mem.find(u8, s, n) != null,
            else => false,
        },
        else => if (missing(haystack)) false else error.EvalError,
    };
}

/// Python `==`: numbers and booleans compare by value across types, a string
/// never equals a number, containers compare item by item. One side has passed
/// `checkWalk`.
fn valueEql(l: Value, r: Value) bool {
    return switch (l) {
        .string => |a| r == .string and std.mem.eql(u8, a, r.string),
        .number_string => |a| r == .number_string and std.mem.eql(u8, a, r.number_string),
        .null => r == .null,
        .integer, .float, .bool => r != .string and (numericCmp(l, r) orelse return false) == .eq,
        .array => |a| r == .array and a.items.len == r.array.items.len and for (a.items, r.array.items) |x, y| {
            if (!valueEql(x, y)) break false;
        } else true,
        .object => |a| r == .object and a.count() == r.object.count() and for (a.keys(), a.values()) |key, value| {
            if (!valueEql(value, r.object.get(key) orelse break false)) break false;
        } else true,
    };
}

fn truthy(v: Value) bool {
    return switch (v) {
        .bool => |b| b,
        .null => false,
        .integer => |i| i != 0,
        .float => |f| f != 0,
        .string => |s| s.len > 0,
        .array => |a| a.items.len > 0,
        .object => |o| o.count() > 0,
        .number_string => |s| s.len > 0,
    };
}

// --- Value helpers ---

/// What is not there is undefined; only looking into undefined is an error.
fn member(v: Value, name: []const u8) RenderError!Value {
    if (missing(v)) return error.EvalError;
    return if (v == .object) v.object.get(name) orelse missing_value else missing_value;
}

fn indexValue(v: Value, idx: Value) RenderError!Value {
    if (missing(v)) return error.EvalError;
    if (v == .object) return if (idx == .string) v.object.get(idx.string) orelse missing_value else missing_value;
    const i = switch (idx) {
        .integer => |i| i,
        .bool => |b| @intFromBool(b),
        else => return missing_value,
    };
    const len: i64 = @intCast(switch (v) {
        .array => |a| a.items.len,
        // Python indexes code points, not UTF-8 bytes.
        .string => |s| unicode_case.codepointCount(s),
        else => return missing_value,
    });
    const at = if (i < 0) i + len else i;
    if (at < 0 or at >= len) return missing_value;
    if (v == .array) return v.array.items[@intCast(at)];
    var rest = v.string;
    for (0..@intCast(at)) |_| rest = rest[unicode_case.firstCodepointLen(rest)..];
    return .{ .string = rest[0..unicode_case.firstCodepointLen(rest)] };
}

/// Bytes of the first `count` code points of `text`, or all of it.
fn byteOffset(text: []const u8, count: usize) usize {
    var at: usize = 0;
    for (0..count) |_| {
        if (at == text.len) break;
        at += unicode_case.firstCodepointLen(text[at..]);
    }
    return at;
}

/// Python `v[start:stop:step]` of text or a list.
fn sliceValue(arena: std.mem.Allocator, v: Value, parts: [3]?Value) RenderError!Value {
    const len: i64 = @intCast(switch (v) {
        .array => |a| a.items.len,
        .string => |text| unicode_case.codepointCount(text),
        else => return error.EvalError,
    });
    var bounds: [3]?i64 = @splat(null);
    for (parts, &bounds) |part, *bound| bound.* = switch (part orelse .null) {
        .null => null,
        .integer => |i| i,
        else => return error.EvalError,
    };
    const step = bounds[2] orelse 1;
    if (step == 0) return error.EvalError;
    const low: i64 = if (step < 0) -1 else 0;
    const high = if (step < 0) len - 1 else len;
    const start = if (bounds[0]) |b| std.math.clamp(if (b < 0) b + len else b, low, high) else if (step < 0) high else low;
    const stop = if (bounds[1]) |b| std.math.clamp(if (b < 0) b + len else b, low, high) else if (step < 0) low else high;
    if (v == .string and step == 1) {
        const rest = v.string[byteOffset(v.string, @intCast(start))..];
        return .{ .string = rest[0..byteOffset(rest, @intCast(@max(stop - start, 0)))] };
    }
    const items = try iterate(arena, v);
    var out: std.ArrayList(Value) = .empty;
    var i = start;
    while (if (step < 0) i > stop else i < stop) : (i +|= step) try out.append(arena, items[@intCast(i)]);
    const slice = newArray(arena, out.items);
    return if (v == .string) .{ .string = try joinArray(arena, slice, "") } else slice;
}

/// sensor.py `_set_result`: numbers pass, anything else goes through float().
fn toNumber(v: Value) RenderError!Value {
    return switch (v) {
        .integer, .float => v,
        .bool => |b| .{ .integer = if (b) 1 else 0 },
        else => .{ .float = toFloat(v) orelse return error.EvalError },
    };
}

/// ASCII spelling of a trimmed numeric string for `std.fmt` parsers, held in
/// `buf` when it differs from the text: Unicode decimal digits (Arabic-Indic,
/// fullwidth, ...) become ASCII and Python `_` separators are dropped. Null for
/// the hex floats and misplaced separators that `std.fmt` accepts and Python's
/// `int()`/`float()` refuse.
fn numericText(s: []const u8, buf: *[256]u8) ?[]const u8 {
    const t = unicode_case.trim(s);
    if (confighelper.isHexFloat(t) or !confighelper.validSeparators(t)) return null;
    if (t.len > buf.len) return t;
    return unicode_case.asciiDigits(t, buf) orelse t;
}

fn toFloat(v: Value) ?f64 {
    return switch (v) {
        .float => |f| f,
        .integer => |i| @floatFromInt(i),
        .number_string, .string => |s| {
            var buf: [256]u8 = undefined;
            return std.fmt.parseFloat(f64, numericText(s, &buf) orelse return null) catch null;
        },
        .bool => |b| if (b) 1.0 else 0.0,
        else => null,
    };
}

fn toInt(v: Value) ?i64 {
    return switch (v) {
        .integer => |i| i,
        .float => |f| jv.floatToInt(f),
        .number_string, .string => |s| {
            var buf: [256]u8 = undefined;
            const text = numericText(s, &buf) orelse return null;
            return std.fmt.parseInt(i64, text, 10) catch
                jv.floatToInt(std.fmt.parseFloat(f64, text) catch return null);
        },
        .bool => |b| if (b) 1 else 0,
        else => null,
    };
}

fn toString(arena: std.mem.Allocator, v: Value) RenderError![]const u8 {
    return switch (v) {
        .string => |s| s,
        .number_string => |s| s,
        .integer => |i| arena.print("{d}", .{i}) catch error.OutOfMemory,
        .float => |f| blk: {
            var text: std.Io.Writer.Allocating = .init(arena);
            python_float.write(&text.writer, f) catch return error.OutOfMemory;
            break :blk text.written();
        },
        .bool => |b| if (b) "True" else "False",
        .null => "None",
        .array, .object => blk: {
            try checkWalk(v);
            var out: std.ArrayList(u8) = .empty;
            try appendRepr(&out, arena, v);
            break :blk out.items;
        },
    };
}

/// Every walk over a value (print, compare, `tojson`, a native method) recurses,
/// and visits a part again wherever it occurs. Call this before one: a value too
/// deep or too large to walk is an error.
fn checkWalk(v: Value) RenderError!void {
    var nodes: usize = max_render_steps;
    return countNodes(v, jv.max_value_depth, &nodes);
}

fn countNodes(v: Value, depth: usize, nodes: *usize) RenderError!void {
    if (nodes.* == 0) return error.EvalError;
    nodes.* -= 1;
    const parts = children(v) orelse return;
    if (depth == 0) return error.EvalError;
    for (parts) |part| try countNodes(part, depth - 1, nodes);
}

fn children(v: Value) ?[]const Value {
    return switch (v) {
        .array => |a| a.items,
        .object => |o| o.values(),
        else => null,
    };
}

/// Whether `v` is or holds the native map. Stored in that map, it would contain itself.
fn holdsDict(ctx: *const Ctx, v: Value) bool {
    if (ctx.isDict(v)) return true;
    return for (children(v) orelse return false) |part| {
        if (holdsDict(ctx, part)) break true;
    } else false;
}

/// Python `repr`, which `str` uses for the items of a container.
fn appendRepr(out: *std.ArrayList(u8), arena: std.mem.Allocator, v: Value) RenderError!void {
    switch (v) {
        .string => |s| {
            const quote: u8 = if (std.mem.findScalar(u8, s, '\'') != null and std.mem.findScalar(u8, s, '"') == null) '"' else '\'';
            try out.append(arena, quote);
            for (s) |byte| switch (byte) {
                '\n' => try out.appendSlice(arena, "\\n"),
                '\r' => try out.appendSlice(arena, "\\r"),
                '\t' => try out.appendSlice(arena, "\\t"),
                else => if (byte == quote or byte == '\\') {
                    try out.appendSlice(arena, &.{ '\\', byte });
                } else if (std.ascii.isControl(byte)) {
                    try out.print(arena, "\\x{x:0>2}", .{byte});
                } else try out.append(arena, byte),
            };
            try out.append(arena, quote);
        },
        .array => |a| {
            try out.append(arena, '[');
            for (a.items, 0..) |item, i| {
                if (i != 0) try out.appendSlice(arena, ", ");
                try appendRepr(out, arena, item);
            }
            try out.append(arena, ']');
        },
        .object => |o| {
            try out.append(arena, '{');
            for (o.keys(), o.values(), 0..) |key, value, i| {
                if (i != 0) try out.appendSlice(arena, ", ");
                try appendRepr(out, arena, .{ .string = key });
                try out.appendSlice(arena, ": ");
                try appendRepr(out, arena, value);
            }
            try out.append(arena, '}');
        },
        else => try out.appendSlice(arena, try toString(arena, v)),
    }
}

/// Python `str.strip(chars)`: strip leading/trailing code points in chars.
/// UTF-8 is self-synchronizing, so a byte search finds only whole code points.
fn trimChars(s: []const u8, chars: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len) {
        const len_bytes = unicode_case.firstCodepointLen(s[start..]);
        if (std.mem.find(u8, chars, s[start..][0..len_bytes]) == null) break;
        start += len_bytes;
    }
    var end = s.len;
    while (end > start) {
        const len_bytes = unicode_case.lastCodepointLen(s[start..end]);
        if (std.mem.find(u8, chars, s[end - len_bytes .. end]) == null) break;
        end -= len_bytes;
    }
    return s[start..end];
}

fn joinArray(arena: std.mem.Allocator, v: Value, sep: []const u8) RenderError![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    switch (v) {
        .array => |a| for (a.items, 0..) |item, i| {
            if (i > 0) try buf.appendSlice(arena, sep);
            try buf.appendSlice(arena, try toString(arena, item));
        },
        // Jinja join over a string joins its code points ("ab"|join("-")
        // is "a-b"); over an object it joins keys (insertion order here,
        // matching the ObjectMap iteration Jinja sees for our values).
        .string, .number_string => |s| {
            var pos: usize = 0;
            while (pos < s.len) {
                if (pos > 0) try buf.appendSlice(arena, sep);
                const len_bytes = unicode_case.firstCodepointLen(s[pos..]);
                try buf.appendSlice(arena, s[pos..][0..len_bytes]);
                pos += len_bytes;
            }
        },
        .object => |o| for (o.keys(), 0..) |key, i| {
            if (i > 0) try buf.appendSlice(arena, sep);
            try buf.appendSlice(arena, key);
        },
        else => return error.EvalError,
    }
    return buf.toOwnedSlice(arena);
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

test "renderText calls native methods with positional and keyword arguments" {
    const Calls = struct {
        count: usize = 0,
        fn call(raw: *anyopaque, name: []const u8, args: []const Value, kwargs: std.json.ObjectMap, _: std.mem.Allocator) RenderError!Value {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (!std.mem.eql(u8, name, "request.send") or args.len != 1 or args[0] != .string) return error.EvalError;
            if (!std.mem.eql(u8, args[0].string, "body") or kwargs.get("method").? != .string) return error.EvalError;
            self.count += 1;
            return .{ .string = "off" };
        }
    };
    var calls: Calls = .{};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var request: std.json.ObjectMap = .empty;
    try request.put(a, "__native", .{ .string = "request" });
    var vars: std.json.ObjectMap = .empty;
    try vars.put(a, "http_request", .{ .object = request });
    var template = try Template.init(testing.allocator, "{ http_request.send('body', method='POST') }");
    defer template.deinit();
    try testing.expectEqualStrings("off", try template.renderText(a, vars, .{ .ctx = &calls, .call = Calls.call }));
    try testing.expectEqual(@as(usize, 1), calls.count);
}

test "a value too deep or too large to walk is an error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The shared list of 40 levels has 2^40 parts.
    for ([_]struct { []const u8, usize }{ .{ "{% set x = [x] %}", 200 }, .{ "{% set x = {'k': x} %}", 200 }, .{ "{% set x = [x, x] %}", 40 } }) |case| {
        for ([_][]const u8{ "{ x }", "{ x == x }", "{ x in [x] }", "{ x not in [x] }", "{ x|tojson }", "{ [x]|join }", "{ {'q': x}|urlencode }", "{% do call(x) %}", "{% do call(k=x) %}" }) |use| {
            var source: std.ArrayList(u8) = .empty;
            try source.appendSlice(a, "{% set x = 1 %}");
            for (0..case[1]) |_| try source.appendSlice(a, case[0]);
            try source.appendSlice(a, use);
            var template = try Template.init(testing.allocator, source.items);
            defer template.deinit();
            var called = false;
            const native: Native = .{ .ctx = &called, .call = struct {
                fn call(ctx: *anyopaque, _: []const u8, _: []const Value, _: std.json.ObjectMap, _: std.mem.Allocator) RenderError!Value {
                    @as(*bool, @ptrCast(ctx)).* = true;
                    return .null;
                }
            }.call };
            try testing.expectError(error.EvalError, template.renderText(a, .empty, native));
            try testing.expect(!called);
        }
    }
}

test "fuzz checkWalk accepts exactly the values that a full walk can visit" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var v: Value = .{ .integer = 1 };
            var nodes: usize = 1;
            const levels = smith.valueRangeAtMostWithHash(u8, 0, 110, 0);
            for (0..levels) |_| {
                const width = smith.valueRangeAtMostWithHash(u8, 1, 2, 1);
                const items = try a.alloc(Value, width);
                @memset(items, v);
                v = newArray(a, items);
                nodes = nodes *| width +| 1;
            }
            const fits = levels <= jv.max_value_depth and nodes <= max_render_steps;
            try testing.expectEqual(fits, if (checkWalk(v)) |_| true else |_| false);
            const map: Value = .{ .object = blk: {
                var map: std.json.ObjectMap = .empty;
                try map.put(a, "v", v);
                break :blk map;
            } };
            if (fits) {
                var scope: Scope = .{};
                const ctx: Ctx = .{ .arena = a, .scope = &scope, .out = null, .dict = map };
                try testing.expect(!holdsDict(&ctx, v));
                try testing.expect(holdsDict(&ctx, newArray(a, try a.dupe(Value, &.{ v, map }))));
            }
        }
    }.run, .{});
}

test "a native __setitem__ inside a loop is visible after it" {
    const Store = struct {
        fn call(_: *anyopaque, name: []const u8, _: []const Value, _: std.json.ObjectMap, _: std.mem.Allocator) RenderError!Value {
            return if (std.mem.eql(u8, name, "data.__setitem__")) .null else error.EvalError;
        }
    };
    var unused: u8 = 0;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var data: std.json.ObjectMap = .empty;
    try data.ensureUnusedCapacity(a, 1);
    var vars: std.json.ObjectMap = .empty;
    try vars.put(a, "data", .{ .object = data });
    const cases = [_][2][]const u8{
        .{ "{% for i in range(3) %}{% do data.__setitem__('n', data.n|default(0) + i) %}{% endfor %}{ data.n }", "3" },
        // More keys than a map holds without a hash index, and a second name for it.
        .{ "{% set old = data %}{% for i in range(20) %}{% do data.__setitem__('k' ~ i, i) %}{% endfor %}{ data.k19 }{ old.k19 is defined }{ data|length }", "19True20" },
        .{ "{% set d = data %}{% do d.__setitem__('a', 1) %}{% do d.__setitem__('b', 2) %}{ data }", "{'a': 1, 'b': 2}" },
        // Another value under the map's name, and the map behind a second one.
        .{ "{% set d = data %}{% set data = 5 %}{% do d.__setitem__('a', 1) %}{ data }{ d }", "5{'a': 1}" },
        .{ "{% set h = [data] %}{% do data.__setitem__('a', 1) %}{% do h[0].__setitem__('b', 2) %}{ h[0].b }{ data }{ h|first }", "2{'a': 1, 'b': 2}{'a': 1, 'b': 2}" },
        .{ "{ data }{ data|length }{% if data %}full{% else %}empty{% endif %}{ data.get('a', 7) }{ data.items()|length }", "{}0empty70" },
    };
    for (cases) |case| {
        var template = try Template.init(testing.allocator, case[0]);
        defer template.deinit();
        try testing.expectEqualStrings(case[1], try template.renderText(a, vars, .{ .ctx = &unused, .call = Store.call, .dict = "data" }));
    }
    for ([_][]const u8{
        "{% set data = {'x': 1} %}{% do data.__setitem__('y', 2) %}",
        "{% for data in [{'x': 1}] %}{% do data.__setitem__('y', 2) %}{% endfor %}",
        "{% set h = [data] %}{% do data.__setitem__('a', 1) %}{% do data.__setitem__('b', h) %}",
    }) |source| {
        var template = try Template.init(testing.allocator, source);
        defer template.deinit();
        try testing.expectError(error.EvalError, template.renderText(a, vars, .{ .ctx = &unused, .call = Store.call, .dict = "data" }));
    }
}

test "renderText supports do statements and object get without changing borrowed variables" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var secrets: std.json.ObjectMap = .empty;
    try secrets.put(a, "password", .{ .string = "value" });
    var vars: std.json.ObjectMap = .empty;
    try vars.put(a, "secrets", .{ .object = secrets });
    var template = try Template.init(testing.allocator, "{% do range(0) %}{ secrets.get('password') }/{ secrets.get('missing', 'fallback') }");
    defer template.deinit();
    try testing.expectEqualStrings("value/fallback", try template.renderText(a, vars, null));
    try testing.expectEqual(@as(usize, 1), secrets.count());
}

test "fuzz renderText with variables and keyword calls stays bounded" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var source: [256]u8 = undefined;
            smith.bytesWithHash(&source, 0);
            var template = Template.init(testing.allocator, &source) catch return;
            defer template.deinit();
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const result = template.renderText(arena.allocator(), .empty, null) catch return;
            try testing.expect(result.len <= max_render_bytes);
        }
    }.run, .{});
}

const double_step = "{% set s = s ~ s %}";
const double_steps = blk: {
    var buf: [24 * double_step.len]u8 = undefined;
    for (0..24) |i| @memcpy(buf[i * double_step.len ..][0..double_step.len], double_step);
    break :blk buf;
};

test "Template render bounds repeated string expansion" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var template = try Template.init(testing.allocator, "{% set s = payload %}" ++ double_steps[0 .. 20 * double_step.len]);
    defer template.deinit();
    var out: std.json.ObjectMap = .empty;
    try testing.expectError(error.OutOfMemory, template.render(arena.allocator(), "x", &out));
    try testing.expectEqual(@as(usize, 0), out.count());
}

test "Template render rejects replacement growth beyond 32-bit address space" {
    var input: [64 * 1024]u8 = @splat('x');
    var replacement: [64 * 1024]u8 = @splat('y');
    const source = try std.mem.concat(testing.allocator, u8, &.{ "{ set_result(\"x\", payload|replace(\"x\", \"", &replacement, "\")|length) }" });
    defer testing.allocator.free(source);
    var template = try Template.init(testing.allocator, source);
    defer template.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var out: std.json.ObjectMap = .empty;
    try testing.expectError(error.OutOfMemory, template.render(arena.allocator(), &input, &out));
    try testing.expectEqual(@as(usize, 0), out.count());
}

test "Template execution shares its step budget across nested loops" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nodes = try parse(a, "{% for i in range(10) %}{% for j in range(10) %}{% endfor %}{% endfor %}");
    var scope: Scope = .{};
    var ctx = Ctx{ .arena = a, .scope = &scope, .out = null, .steps_left = 32 };
    var sink = std.Io.Writer.Discarding.init(&.{});
    try testing.expectError(error.EvalError, exec(&ctx, nodes, &sink.writer));
    try testing.expectEqual(@as(usize, 0), ctx.steps_left);
}

test "Template render copies results out of temporary storage and releases failures" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(alloc: std.mem.Allocator) !void {
            var template = try Template.init(alloc, "{ set_result(payload, 12) }{ set_result(\"other\", 34) }");
            defer template.deinit();
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            var out: std.json.ObjectMap = .empty;
            var key = [_]u8{ 's', 'e', 'n', 's', 'o', 'r' };
            try template.render(arena.allocator(), &key, &out);
            @memset(&key, 'x');
            try testing.expectEqual(@as(i64, 12), out.get("sensor").?.integer);
            try testing.expectEqual(@as(i64, 34), out.get("other").?.integer);
        }
    }.run, .{});
}

test "fuzz Template render bounds expanding strings and owns successful results" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            const count = smith.valueRangeAtMostWithHash(u5, 0, 24, 0);
            // Unroll assignments so each doubling is in the outer scope.
            const steps = double_steps[0 .. 24 * double_step.len];
            const src = try std.mem.concat(testing.allocator, u8, &.{ "{% set s = payload %}", steps[0 .. @as(usize, count) * double_step.len], "{ set_result(\"length\", s|length) }" });
            defer testing.allocator.free(src);
            var template = try Template.init(testing.allocator, src);
            defer template.deinit();
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var out: std.json.ObjectMap = .empty;
            template.render(arena.allocator(), "x", &out) catch |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                return testing.expectEqual(@as(usize, 0), out.count());
            };
            try testing.expectEqual(@as(i64, 1) << count, out.get("length").?.integer);
        }
    }.run, .{});
}

test "fuzz Template replacement returns exact lengths or hits its memory bound" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var input: [512]u8 = @splat('x');
            var replacement: [512]u8 = @splat('y');
            const input_len = smith.valueRangeAtMostWithHash(u16, 0, input.len, 0);
            const replacement_len = smith.valueRangeAtMostWithHash(u16, 0, replacement.len, 1);
            const source = try std.mem.concat(testing.allocator, u8, &.{ "{ set_result(\"length\", payload|replace(\"x\", \"", replacement[0..replacement_len], "\")|length) }" });
            defer testing.allocator.free(source);
            var template = try Template.init(testing.allocator, source);
            defer template.deinit();
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var out: std.json.ObjectMap = .empty;
            template.render(arena.allocator(), input[0..input_len], &out) catch |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                return testing.expectEqual(@as(usize, 0), out.count());
            };
            try testing.expectEqual(@as(i64, input_len) * replacement_len, out.get("length").?.integer);
        }
    }.run, .{});
}

fn renderToMap(arena: std.mem.Allocator, tmpl: []const u8, payload: []const u8) !std.json.ObjectMap {
    const t = try Template.init(arena, tmpl);
    var out: std.json.ObjectMap = .empty;
    try t.render(arena, payload, &out);
    return out;
}

/// Render `tmpl` with caller variables and return the text (tests only: the
/// sensor path discards text).
fn renderTextForTest(arena: std.mem.Allocator, tmpl: []const u8, vars: []const struct { []const u8, Value }) RenderError![]const u8 {
    const nodes = try parse(arena, tmpl);
    var scope: Scope = .{};
    var ctx = Ctx{ .arena = arena, .scope = &scope, .out = null };
    for (vars) |kv| try scope.vars.put(arena, kv[0], kv[1]);
    var aw = std.Io.Writer.Allocating.init(arena);
    try exec(&ctx, nodes, &aw.writer);
    return aw.written();
}

test "sensor template: pow operator matches Jinja" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("8", try renderTextForTest(a, "{ 2 ** 3 }", &.{}));
    try testing.expectEqualStrings("18", try renderTextForTest(a, "{ 2 * 3 ** 2 }", &.{}));
    try testing.expectEqualStrings("0.25", try renderTextForTest(a, "{ 2.0 ** -2 }", &.{}));
    try testing.expectEqualStrings("4", try renderTextForTest(a, "{ -2 ** 2 }", &.{}));
    try testing.expectEqualStrings("64", try renderTextForTest(a, "{ 2 ** 3 ** 2 }", &.{})); // Jinja: left-associative
    try testing.expectEqualStrings("1", try renderTextForTest(a, "{ 0 ** 0 }", &.{}));
    try testing.expectEqualStrings("0", try renderTextForTest(a, "{ 0 ** 5 }", &.{}));
    try testing.expectEqualStrings("4611686018427387904", try renderTextForTest(a, "{ 2 ** 62 }", &.{}));
    try testing.expectError(error.EvalError, renderTextForTest(a, "{ 0 ** -1 }", &.{}));
    try testing.expectError(error.EvalError, renderTextForTest(a, "{ (-8) ** 0.5 }", &.{}));
}

test "fuzz floatDivmod keeps the remainder within the divisor and its sign" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            const a: f64 = @floatFromInt(smith.valueWithHash(i32, 0));
            const b = @as(f64, @floatFromInt(smith.valueWithHash(i32, 1))) / 1024;
            if (b == 0) return;
            const div, const mod = floatDivmod(a / 1024, b);
            try testing.expect(@abs(mod) <= @abs(b));
            try testing.expect(mod == 0 or (mod < 0) == (b < 0));
            try testing.expectEqual(div, @floor(div));
        }
    }.run, .{});
}

test "sensor template: inline conditional matches Jinja" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("1", try renderTextForTest(a, "{ 1 if true else 2 }", &.{}));
    try testing.expectEqualStrings("2", try renderTextForTest(a, "{ 1 if false else 2 }", &.{}));
    try testing.expectEqualStrings("x", try renderTextForTest(a, "{ \"x\" if 1 > 0 else \"y\" }", &.{}));
    // No else: undefined (renders empty) when the condition is false.
    try testing.expectEqualStrings("", try renderTextForTest(a, "{ 1 if false }", &.{}));
    // Laziness: only the chosen branch is evaluated.
    try testing.expectEqualStrings("1", try renderTextForTest(a, "{ 1 if true else missing.attr }", &.{}));
    try testing.expectEqualStrings("2", try renderTextForTest(a, "{ missing.attr if false else 2 }", &.{}));
    // Syntax errors in the unchosen branch still fail, nested conditionals work.
    try testing.expectError(error.ParseError, renderTextForTest(a, "{ 1 if true else (2 }", &.{}));
    try testing.expectEqualStrings("b", try renderTextForTest(a, "{ \"a\" if false else \"b\" if true else \"c\" }", &.{}));
}

test "set_result converts text like float() and rejects anything else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const template = "{% set d = payload|fromjson %}{ set_result(\"t\", d.t) }";
    try testing.expectEqual(@as(f64, 21.7), (try renderToMap(a, template, "{\"t\":\"21.7\"}")).get("t").?.float);
    try testing.expectEqual(@as(f64, 21), (try renderToMap(a, template, "{\"t\":\"21\"}")).get("t").?.float);
    for ([_][]const u8{ "{\"t\":\"n/a\"}", "{\"t\":null}", "{}" }) |payload|
        try testing.expectError(error.EvalError, renderToMap(a, template, payload));
}

test "nested parentheses cost no exponential number of steps" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const open: [20]u8 = @splat('(');
    const close: [20]u8 = @splat(')');
    try testing.expectEqualStrings("2", try renderTextForTest(a, try a.print("{{ {s}1 + 1{s} }}", .{ &open, &close }), &.{}));
}

test "equality, string operators and container output match Jinja" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try std.json.parseFromSliceLeaky(Value, a, "{\"a\":1,\"b\":[1,\"it's\",null,true,2.0,\"x\\\"y\\n\"]}", .{});
    const same = try std.json.parseFromSliceLeaky(Value, a, "{\"b\":[1,\"it's\",null,true,2.0,\"x\\\"y\\n\"],\"a\":1.0}", .{});
    for ([_][2][]const u8{
        .{ "{ \"1\" + \"2\" }", "12" },
        .{ "{ \"1.0\" == \"1\" }{ \"1\" == 1 }{ 1 == 1.0 }{ true == 1 }{ 1 in [\"1\"] }", "FalseFalseTrueTrueFalse" },
        .{ "{ \"10\" < \"9\" }{ \"a\" < \"b\" }{ \"b\" <= \"a\" }", "TrueTrueFalse" },
        .{ "{ [1, 2] == [1, 2] }{ [1, 2] == [2, 1] }{ d == same }{ d != same }", "TrueFalseTrueFalse" },
        .{ "{ none }{ none ~ \"a\" }", "NoneNonea" },
        .{ "{ d }", "{'a': 1, 'b': [1, \"it's\", None, True, 2.0, 'x\"y\\n']}" },
        .{ "{ []|first }{ 1 if false }", "" },
    }) |case| try testing.expectEqualStrings(case[1], try renderTextForTest(a, case[0], &.{ .{ "d", d }, .{ "same", same } }));
}

test "dict literals, formatting, string methods, urlencode and escapes match Jinja" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        // The Tasmota and Domoticz examples from Moonraker's configuration guide.
        .{ "{% set qs = {\"user\": \"admin\", \"password\": pw, \"cmnd\": \"Power1 on\"} %}http://t/cm?{qs|urlencode}", "http://t/cm?user=admin&password=p%26s+1%2F%C3%A9&cmnd=Power1+on" },
        .{ "{ \"Basic %s\" % request }", "Basic power_on" },
        .{ "{% if count == 1 and request.startswith(\"power_\") %}discard{% endif %}", "discard" },
        .{ "{ pw|urlencode }", "p%26s%201/%C3%A9" },
        .{ "{ \"%s:%s\" % (request, 5) }{ \"%d%% %.2f %f %s\" % (3.9, 2.675, 1, none) }", "power_on:53% 2.67 1.000000 None" },
        .{ "{ {\"a\": 1, \"b\": {\"c\": [1, 2,],},}.b.c|length }{ \"}\" }{ {}|length }", "2}0" },
        .{ "{ \" a \".strip() }{ \"a,b\".split(\",\")|length }{ \" a b\\tc\".split()|join(\"-\") }", "a2a-b-c" },
        .{ "{ request.upper() }{ request.replace(\"on\", \"off\") }{ request.endswith(\"x\") }", "POWER_ONpower_offFalse" },
        .{ "{ \"a\\nb\"|length }{ 'it\\'s' }{ '\\d' }{ '\\u00e9' }{ '\\x41' }{ \"q\\\"\" }", "3it's\\d\u{e9}Aq\"" },
        .{ "{ request.nope() if false else 1 }{ (1, 2)|length }", "12" },
    }) |case| try testing.expectEqualStrings(case[1], try renderTextForTest(a, case[0], &.{
        .{ "pw", .{ .string = "p&s 1/\u{e9}" } },
        .{ "request", .{ .string = "power_on" } },
        .{ "count", .{ .integer = 1 } },
    }));
    for ([_][]const u8{
        "{ \"%s %s\" % \"a\" }", "{ \"a\" % \"b\" }",      "{ \"%d\" % \"3\" }",     "{ \"%\" % 1 }",    "{ \"%.999f\" % 1 }", "{ \"%q\" % 1 }",
        "{ \"a\".split(\"\") }", "{ \"a\".startswith() }", "{ \"a\".upper(\"b\") }", "{ \"a\".nope() }", "{ {1: 2} }",
    }) |source| try testing.expectError(error.EvalError, renderTextForTest(a, source, &.{}));
    for ([_][]const u8{ "{ {\"a\" 1} }", "{ {\"a\": 1 \"b\": 2} }", "{ \"\\u12\" }", "{ \"\\xzz\" }", "{ \"open }", "{ [1 2] }" }) |source|
        try testing.expectError(error.ParseError, renderTextForTest(a, source, &.{}));
}

test "for loops filter items, reject non-iterables and run five hundred times in bounded memory" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("21False22 32True21 ", try renderTextForTest(a, "{% for x in [1, 2, 3] if x > 1 %}{ x }{ loop.index }{ loop.last }{ loop.length }{ loop.revindex } {% endfor %}", &.{}));
    try testing.expectEqualStrings("none", try renderTextForTest(a, "{% for x in [1] if x > 1 %}{ x }{% else %}none{% endfor %}", &.{}));
    try testing.expectEqualStrings("b", try renderTextForTest(a, "{% set d = {\"a\": 0, \"b\": 1} %}{% for k, v in d.items() if v %}{ k }{% endfor %}", &.{}));
    try testing.expectEqualStrings("e", try renderTextForTest(a, "{% for x in zz %}{% else %}e{% endfor %}", &.{}));
    try testing.expectError(error.EvalError, renderTextForTest(a, "{% for x in none %}{% endfor %}", &.{}));
    try testing.expectError(error.EvalError, renderTextForTest(a, "{% for x in 5 %}{% endfor %}", &.{}));
    var template = try Template.init(testing.allocator, "{% for i in range(500) %}{% if loop.last %}{ i }{% endif %}{% endfor %}");
    defer template.deinit();
    try testing.expectEqualStrings("499", try template.renderText(a, .empty, null));
}

test "sensor template: chained comparisons match Jinja" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("True", try renderTextForTest(a, "{ 1 < 2 < 3 }", &.{}));
    try testing.expectEqualStrings("False", try renderTextForTest(a, "{ 1 < 2 < 2 }", &.{}));
    try testing.expectEqualStrings("True", try renderTextForTest(a, "{ 3 > 2 > 1 }", &.{}));
    try testing.expectEqualStrings("True", try renderTextForTest(a, "{ 1 < 2 > 0 }", &.{}));
    // Short-circuit: a false first link must not evaluate the rest.
    try testing.expectEqualStrings("False", try renderTextForTest(a, "{ 3 < 2 < missing.attr }", &.{}));
    // A single comparison is not a chain.
    try testing.expectEqualStrings("True", try renderTextForTest(a, "{ 1 < 2 }", &.{}));
    try testing.expectEqualStrings("True", try renderTextForTest(a, "{ 1 == 1 }", &.{}));
}

test "sensor: fromjson + member + float, single-brace and statements" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tmpl =
        \\{% set resp = payload|fromjson %}
        \\{% set _ = set_result("temperature", resp.temperature|float) %}
        \\{% set _ = set_result("humidity", resp["humidity"]|float) %}
    ;
    const out = try renderToMap(a, tmpl, "{\"temperature\": 21.5, \"humidity\": 47}");
    try testing.expectEqual(@as(f64, 21.5), out.get("temperature").?.float);
    try testing.expectEqual(@as(f64, 47.0), out.get("humidity").?.float);
}

test "sensor: single-brace { set_result(...) } expression form" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try renderToMap(a, "{% set d = payload|fromjson %}{ set_result(\"p\", d.sensor.power|int) }", "{\"sensor\":{\"power\":\"1234\"}}");
    try testing.expectEqual(@as(i64, 1234), out.get("p").?.integer);
}

test "Template: parsed once, rendered many times, owns its source" {
    var src_buf = "{% set d = payload|fromjson %}{ set_result(\"t\", d.t) }".*;
    var t = try Template.init(testing.allocator, &src_buf);
    defer t.deinit();
    @memset(&src_buf, ' '); // the template keeps its own copy
    for ([_][]const u8{ "{\"t\":1}", "{\"t\":2.5}" }, [_]f64{ 1, 2.5 }) |payload, want| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var out: std.json.ObjectMap = .empty;
        try t.render(arena.allocator(), payload, &out);
        try testing.expectEqual(want, toFloat(out.get("t").?).?);
    }
    try testing.expectError(error.ParseError, Template.init(testing.allocator, "{% if x %}no end"));
}

test "renderText: variable interpolation + arithmetic + concat" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try renderTextForTest(a, "T={ a + b }C, name={ who|upper }", &.{
        .{ "a", .{ .integer = 20 } },
        .{ "b", .{ .integer = 5 } },
        .{ "who", .{ .string = "bed" } },
    });
    try testing.expectEqualStrings("T=25C, name=BED", s);
}

test "arithmetic counts booleans as integers and takes the divisor's sign" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "{ (2 > 1) + (3 > 1) }", "2" },
        .{ "{ -(2 > 1) }", "-1" },
        .{ "{ true ** 2 }", "1" },
        .{ "{ true / 2 }", "0.5" },
        .{ "{ 7 % -3 }", "-2" },
        .{ "{ -7 % 3 }", "2" },
        .{ "{ 7.5 % -2 }", "-0.5" },
        .{ "{ -7.5 % 2 }", "0.5" },
        .{ "{ 7 // -2 }", "-4" },
        .{ "{ 7.5 // -2 }", "-4.0" },
        .{ "{ -7.5 // 2 }", "-4.0" },
        .{ "{ 1 // 0.1 }", "9.0" },
        .{ "{ 0.5 // 2 }", "0.0" },
        .{ "{ 6.0 % 3 }", "0.0" },
    }) |case| try testing.expectEqualStrings(case[1], try renderTextForTest(a, case[0], &.{}));
}

test "renderText: if/elif/else" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tmpl = "{% if t > 100 %}hot{% elif t > 50 %}warm{% else %}cold{% endif %}";
    try testing.expectEqualStrings("hot", try renderTextForTest(a, tmpl, &.{.{ "t", .{ .integer = 120 } }}));
    try testing.expectEqualStrings("warm", try renderTextForTest(a, tmpl, &.{.{ "t", .{ .integer = 60 } }}));
    try testing.expectEqualStrings("cold", try renderTextForTest(a, tmpl, &.{.{ "t", .{ .integer = 10 } }}));
}

test "renderText: for loop with loop.index, else branch, range()" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try renderTextForTest(a, "{% for x in range(1, 4) %}{ loop.index }:{ x } {% endfor %}", &.{});
    try testing.expectEqualStrings("1:1 2:2 3:3 ", s);
    const empty = try renderTextForTest(a, "{% for x in items %}x{% else %}none{% endfor %}", &.{.{ "items", .{ .array = .init(a) } }});
    try testing.expectEqualStrings("none", empty);
}

test "renderText: comparison, logical, membership, is-tests" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("yes", try renderTextForTest(a, "{% if a == 1 and b != 2 %}yes{% endif %}", &.{ .{ "a", .{ .integer = 1 } }, .{ "b", .{ .integer = 3 } } }));
    try testing.expectEqualStrings("in", try renderTextForTest(a, "{% if \"x\" in s %}in{% endif %}", &.{.{ "s", .{ .string = "axb" } }}));
    try testing.expectEqualStrings("def", try renderTextForTest(a, "{% if v is defined %}def{% endif %}", &.{.{ "v", .{ .integer = 0 } }}));
    try testing.expectEqualStrings("even", try renderTextForTest(a, "{% if n is even %}even{% endif %}", &.{.{ "n", .{ .integer = 4 } }}));
    try testing.expectEqualStrings("none", try renderTextForTest(a, "{% if m is not defined %}none{% endif %}", &.{}));
}

test "and/or return the deciding operand and short-circuit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("fallback", try renderTextForTest(a, "{ missing or \"fallback\" }", &.{}));
    try testing.expectEqualStrings("3", try renderTextForTest(a, "{ 3 or x.y }", &.{}));
    try testing.expectEqualStrings("0", try renderTextForTest(a, "{ 0 and x.y }", &.{}));
    try testing.expectEqualStrings("b", try renderTextForTest(a, "{ \"a\" and \"b\" }", &.{}));
    // The usual MQTT guard: the right side is not evaluated when x is undefined.
    try testing.expectEqualStrings("no", try renderTextForTest(a, "{% if x is defined and x.a > 1 %}yes{% else %}no{% endif %}", &.{}));
    // A skipped set_result records nothing.
    const out = try renderToMap(a, "{ true or set_result(\"skipped\", 1) }{ false and set_result(\"also\", 2) }", "");
    try testing.expectEqual(@as(usize, 0), out.count());
    // Syntax errors in a skipped operand still fail.
    try testing.expectError(error.ParseError, renderTextForTest(a, "{ true or (1 }", &.{}));
}

test "unary minus with spaces, filters after negation, and not in" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("-5", try renderTextForTest(a, "{ - 5 }", &.{}));
    try testing.expectEqualStrings("5", try renderTextForTest(a, "{ -5|abs }", &.{}));
    try testing.expectEqualStrings("-2.5", try renderTextForTest(a, "{ -x }", &.{.{ "x", .{ .float = 2.5 } }}));
    try testing.expectEqualStrings("7", try renderTextForTest(a, "{ 2 - -5 }", &.{}));
    try testing.expectEqualStrings("True", try renderTextForTest(a, "{ 1 not in [2] }", &.{}));
    try testing.expectEqualStrings("False", try renderTextForTest(a, "{ 2 not in [2] }", &.{}));
    try testing.expectError(error.ParseError, renderTextForTest(a, "{ 1 not [2] }", &.{}));
}

test "float/int filters default on failed conversion; floats print like Python" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("0.0", try renderTextForTest(a, "{ \"abc\"|float }", &.{}));
    try testing.expectEqualStrings("0", try renderTextForTest(a, "{ \"abc\"|int }", &.{}));
    try testing.expectEqualStrings("x", try renderTextForTest(a, "{ \"abc\"|int(\"x\") }", &.{}));
    try testing.expectEqualStrings("1.5", try renderTextForTest(a, "{ missing|float(1.5) }", &.{}));
    try testing.expectError(error.EvalError, renderTextForTest(a, "{ missing|int }", &.{}));
    try testing.expectEqualStrings("21.0", try renderTextForTest(a, "{ 21.0 }", &.{}));
    try testing.expectEqualStrings("21.5", try renderTextForTest(a, "{ 21.5 }", &.{}));
    try testing.expectEqualStrings("-3.0", try renderTextForTest(a, "{ -3.0 }", &.{}));
    try testing.expectEqualStrings("1e+16 [1e-05]", try renderTextForTest(a, "{ x } { [y] }", &.{ .{ "x", .{ .float = 1e16 } }, .{ "y", .{ .float = 1e-5 } } }));
}

test "filters: replace, length, join, round, default, capitalize, comment" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lst: std.json.Array = .init(a);
    try lst.append(.{ .string = "a" });
    try lst.append(.{ .string = "b" });
    try testing.expectEqualStrings("a-b", try renderTextForTest(a, "{ xs|join(\"-\") }", &.{.{ "xs", .{ .array = lst } }}));
    try testing.expectEqualStrings("2", try renderTextForTest(a, "{ xs|length }", &.{.{ "xs", .{ .array = lst } }}));
    try testing.expectEqualStrings("heLLo", try renderTextForTest(a, "{ s|replace(\"l\",\"L\") }", &.{.{ "s", .{ .string = "hello" } }}));
    try testing.expectEqualStrings("3.14", try renderTextForTest(a, "{ x|round(2) }", &.{.{ "x", .{ .float = 3.14159 } }}));
    try testing.expectEqualStrings("fallback", try renderTextForTest(a, "{ missing|default(\"fallback\") }", &.{}));
    // Jinja round is Python round: half-even, not half-away; ceil/floor
    // methods scale first; a string input errors (no __round__).
    try testing.expectEqualStrings("2.0", try renderTextForTest(a, "{ 2.5|round }", &.{}));
    try testing.expectEqualStrings("4.0", try renderTextForTest(a, "{ 3.5|round }", &.{}));
    try testing.expectEqualStrings("2.67", try renderTextForTest(a, "{ 2.675|round(2) }", &.{}));
    try testing.expectEqualStrings("2.68", try renderTextForTest(a, "{ 2.675|round(2, \"ceil\") }", &.{}));
    try testing.expectEqualStrings("-2.68", try renderTextForTest(a, "{ -2.671|round(2, \"floor\") }", &.{}));
    // Jinja default(..., true) also substitutes falsy values (0, "").
    try testing.expectEqualStrings("5", try renderTextForTest(a, "{ 0|default(5, true) }", &.{}));
    try testing.expectEqualStrings("5", try renderTextForTest(a, "{ \"\"|default(5, true) }", &.{}));
    try testing.expectEqualStrings("0", try renderTextForTest(a, "{ 0|default(5, false) }", &.{}));
    try testing.expectEqualStrings("", try renderTextForTest(a, "{ missing|default }", &.{}));
    try testing.expectEqualStrings("Hello", try renderTextForTest(a, "{ s|capitalize }", &.{.{ "s", .{ .string = "hello" } }}));
    // Jinja round preserves int type; abs rejects strings.
    try testing.expectEqualStrings("2", try renderTextForTest(a, "{ 2|round }", &.{}));
    // An integer above 2^53 does not survive a trip through f64.
    try testing.expectEqualStrings("9007199254740993", try renderTextForTest(a, "{ 9007199254740993|round }", &.{}));
    try testing.expectEqualStrings("120", try renderTextForTest(a, "{ 123|round(-1) }", &.{}));
    try testing.expectError(error.EvalError, renderTextForTest(a, "{ s|abs }", &.{.{ "s", .{ .string = "-5" } }}));
    // Jinja trim(chars) strips those code points; join/list over strings
    // iterate code points; list over an object lists keys.
    try testing.expectEqualStrings("hi", try renderTextForTest(a, "{ \"xxhixx\"|trim(\"x\") }", &.{}));
    try testing.expectEqualStrings(" hi ", try renderTextForTest(a, "{ \" hi \"|trim(\"\") }", &.{}));
    try testing.expectEqualStrings("a-b", try renderTextForTest(a, "{ \"ab\"|join(\"-\") }", &.{}));
    try testing.expectEqualStrings("a-b-c", try renderTextForTest(a, "{ \"abc\"|list|join(\"-\") }", &.{}));
    try testing.expectEqualStrings("ab", try renderTextForTest(a, "a{# this is a comment #}b", &.{}));
    // Python/Jinja replace with empty pattern inserts between code points.
    try testing.expectEqualStrings("-a-b-c-", try renderTextForTest(a, "{ s|replace(\"\",\"-\") }", &.{.{ "s", .{ .string = "abc" } }}));
    try testing.expectEqualStrings("-", try renderTextForTest(a, "{ s|replace(\"\",\"-\") }", &.{.{ "s", .{ .string = "" } }}));
}

test "filters: first and last iterate mapping keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "only", .{ .integer = 1 });
    try testing.expectEqualStrings("only", try renderTextForTest(a, "{ d|first }", &.{.{ "d", .{ .object = obj } }}));
    try testing.expectEqualStrings("only", try renderTextForTest(a, "{ d|last }", &.{.{ "d", .{ .object = obj } }}));
    const empty: std.json.ObjectMap = .empty;
    try testing.expectEqualStrings("", try renderTextForTest(a, "{ d|first }", &.{.{ "d", .{ .object = empty } }}));
}

test "filters: upper, lower, title, length, first and last handle non-ASCII" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Python/Jinja semantics: code points, full Unicode case mapping.
    try testing.expectEqualStrings("CAF\u{c9}", try renderTextForTest(a, "{ s|upper }", &.{.{ "s", .{ .string = "caf\u{e9}" } }}));
    try testing.expectEqualStrings("\u{e9}lan", try renderTextForTest(a, "{ s|lower }", &.{.{ "s", .{ .string = "\u{c9}LAN" } }}));
    try testing.expectEqualStrings("STRASSE", try renderTextForTest(a, "{ s|upper }", &.{.{ "s", .{ .string = "stra\u{df}e" } }}));
    try testing.expectEqualStrings("Hello-World \u{c9}lan", try renderTextForTest(a, "{ s|title }", &.{.{ "s", .{ .string = "hello-world \u{e9}lan" } }}));
    try testing.expectEqualStrings("\u{c9}lan", try renderTextForTest(a, "{ s|capitalize }", &.{.{ "s", .{ .string = "\u{e9}LAN" } }}));
    try testing.expectEqualStrings("4", try renderTextForTest(a, "{ s|length }", &.{.{ "s", .{ .string = "caf\u{e9}" } }}));
    try testing.expectEqualStrings("\u{e9}", try renderTextForTest(a, "{ s|first }", &.{.{ "s", .{ .string = "\u{e9}lan" } }}));
    try testing.expectEqualStrings("\u{e9}", try renderTextForTest(a, "{ s|last }", &.{.{ "s", .{ .string = "caf\u{e9}" } }}));
    try testing.expectEqualStrings("\u{1f600}", try renderTextForTest(a, "{ s|last }", &.{.{ "s", .{ .string = "a\u{1f600}" } }}));
    // Python `str.strip()` / `float()` treat U+00A0 as whitespace. An
    // ASCII-only trim would keep it, and the numeric conversion would then fail.
    try testing.expectEqualStrings("x", try renderTextForTest(a, "{ s|trim }", &.{.{ "s", .{ .string = "\u{a0}x\u{a0}" } }}));
    try testing.expectEqualStrings("5.0", try renderTextForTest(a, "{ s|float }", &.{.{ "s", .{ .string = "\u{a0}5\u{a0}" } }}));
    try testing.expectEqualStrings("5", try renderTextForTest(a, "{ s|int }", &.{.{ "s", .{ .string = "\u{2003}5\u{3000}" } }}));
    // Python int()/float() accept Unicode decimal digits. ASCII-only
    // parsing would return the 0 default, e.g. for an Arabic-Indic payload.
    try testing.expectEqualStrings("123", try renderTextForTest(a, "{ s|int }", &.{.{ "s", .{ .string = "\u{661}\u{662}\u{663}" } }}));
    try testing.expectEqualStrings("1.5", try renderTextForTest(a, "{ s|float }", &.{.{ "s", .{ .string = "\u{ff11}.5" } }}));
    // `std.fmt` accepts some of these; Python refuses them and Jinja falls back.
    for ([_][]const u8{ "0x10", "1__0", "_1", "1_" }) |bad| {
        try testing.expectEqualStrings("0 0.0", try renderTextForTest(a, "{ s|int } { s|float }", &.{.{ "s", .{ .string = bad } }}));
    }
    try testing.expectEqualStrings("1000 1000.5", try renderTextForTest(a, "{ i|int } { f|float }", &.{ .{ "i", .{ .string = "1_000" } }, .{ "f", .{ .string = "1_000.5" } } }));
}

test "numericText keeps a rewritten number in the caller's buffer" {
    var buf: [256]u8 = undefined;
    const text = numericText(" 1_\u{662}\u{663} ", &buf).?;
    try testing.expectEqualStrings("123", text);
    try testing.expectEqual(@intFromPtr(&buf), @intFromPtr(text.ptr));
    try testing.expectEqual(null, numericText("0x1p4", &buf));
    const long: [buf.len + 1]u8 = @splat('1');
    try testing.expectEqualStrings(&long, numericText(&long, &buf).?);
}

test "fuzz numericText returns a trimmed ASCII spelling no longer than its input" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            const pieces = [_][]const u8{ "0", "7", "_", ".", "-", "e", "x", " ", "\u{661}", "\u{ff11}", "\xff", "a" };
            var picks: [300]u8 = undefined;
            smith.bytesWithHash(&picks, 0);
            var input: std.ArrayList(u8) = .empty;
            defer input.deinit(testing.allocator);
            for (picks[0..smith.valueRangeAtMostWithHash(u16, 0, picks.len, 1)]) |pick| {
                try input.appendSlice(testing.allocator, pieces[pick % pieces.len]);
            }
            var buf: [256]u8 = undefined;
            if (numericText(input.items, &buf)) |text| try testing.expect(text.len <= input.items.len);
            _ = toFloat(.{ .string = input.items });
            _ = toInt(.{ .string = input.items });
        }
    }.run, .{});
}

test "template whitespace: newlines and Unicode spaces separate tokens like Jinja" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const x = [_]struct { []const u8, Value }{
        .{ "x", .{ .integer = 41 } },
        .{ "s", .{ .string = "caf\u{e9}" } },
    };
    // Jinja/Python `\s` in expressions covers newlines, tabs and Unicode
    // spaces. If the parser skipped only ASCII spaces, multiline templates and
    // NBSP-padded expressions would not parse. (Statement and output edges are
    // trimmed of `\r\n` elsewhere; the parser skips the gaps between tokens.)
    try testing.expectEqualStrings("42", try renderTextForTest(a, "{ x +\n1 }", &x));
    try testing.expectEqualStrings("41", try renderTextForTest(a, "{\nx\n}", &x));
    try testing.expectEqualStrings("41", try renderTextForTest(a, "{x\u{a0}+\u{2003}0}", &x));
    try testing.expectEqualStrings("caf\u{e9}", try renderTextForTest(a, "{ s\u{3000}|\u{85}trim }", &x));
    try testing.expectEqualStrings("\u{a0}ok", try renderTextForTest(a, "{% if x %}\u{a0}ok{% endif %}", &x));
}

test "template identifiers accept Unicode names like Jinja" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Jinja2 NAME tokens follow Python `str.isidentifier`: `caf\u{e9}`,
    // `\u{3bc}`, `_x`, and `e` + combining acute all resolve; a leading
    // combining mark or a digit does not start a name.
    try testing.expectEqualStrings("42", try renderTextForTest(a, "{ caf\u{e9} }", &.{.{ "caf\u{e9}", .{ .integer = 42 } }}));
    try testing.expectEqualStrings("9", try renderTextForTest(a, "{ \u{3bc} }", &.{.{ "\u{3bc}", .{ .integer = 9 } }}));
    try testing.expectEqualStrings("11", try renderTextForTest(a, "{ e\u{301} }", &.{.{ "e\u{301}", .{ .integer = 11 } }}));
    try testing.expectEqualStrings("18", try renderTextForTest(a, "{ x\u{660} }", &.{.{ "x\u{660}", .{ .integer = 18 } }}));
    try testing.expectEqualStrings("1", try renderTextForTest(a, "{ d.caf\u{e9} }", &.{.{ "d", .{ .object = blk: {
        var m = std.json.ObjectMap.empty;
        try m.put(a, "caf\u{e9}", .{ .integer = 1 });
        break :blk m;
    } } }}));
    try testing.expectError(error.ParseError, renderTextForTest(a, "{ \u{301}e }", &.{}));
    try testing.expectError(error.ParseError, renderTextForTest(a, "{ 9x }", &.{}));
}

test "string indexing counts code points, not UTF-8 bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Python: "café"[3] == "é", "café"[-1] == "é", "a😀b"[1] is the 4-byte emoji.
    try testing.expectEqualStrings("\u{e9}", try renderTextForTest(a, "{ s[3] }", &.{.{ "s", .{ .string = "caf\u{e9}" } }}));
    try testing.expectEqualStrings("\u{e9}", try renderTextForTest(a, "{ s[-1] }", &.{.{ "s", .{ .string = "caf\u{e9}" } }}));
    try testing.expectEqualStrings("\u{1f600}", try renderTextForTest(a, "{ s[1] }", &.{.{ "s", .{ .string = "a\u{1f600}b" } }}));
    try testing.expectEqualStrings("c", try renderTextForTest(a, "{ s[0] }", &.{.{ "s", .{ .string = "caf\u{e9}" } }}));
    try testing.expectEqualStrings("TrueTrue", try renderTextForTest(a, "{ s[4] is undefined }{ s[-5] is undefined }", &.{.{ "s", .{ .string = "caf\u{e9}" } }}));
}

test "malformed templates error, never crash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.ParseError, Template.init(a, "{% if x %}no end"));
    try testing.expectError(error.ParseError, Template.init(a, "{ unclosed"));
    try testing.expectError(error.ParseError, renderToMap(a, "{% for %}{% endfor %}", "{}"));
    try testing.expectError(error.ParseError, Template.init(a, "{%%}"));
    try testing.expectError(error.ParseError, Template.init(a, "{%   %}"));
    for ([_][]const u8{ "{% endif %}", "{% if x %}{% endfor %}{% endif %}", "{% if x %}{% else %}{% elif y %}{% endif %}", "{% for i in x %}{% endif %}{% endfor %}" }) |unbalanced|
        try testing.expectError(error.ParseError, Template.init(a, unbalanced));
    // Targets that would lose the value they name.
    for ([_][]const u8{ "{% set a, b = x %}", "{% set x.y = 1 %}", "{% set = 1 %}", "{% set 1a = 1 %}", "{% for (k, v) in x %}{% endfor %}", "{% for k, in x %}{% endfor %}" }) |target|
        try testing.expectError(error.ParseError, Template.init(a, target));
    try testing.expectError(error.EvalError, renderTextForTest(a, "{ none|list }", &.{}));
    // An operation on undefined, such as member access, is an error.
    try testing.expectError(error.EvalError, renderToMap(a, "{ undefined_var.attr }", "{}"));
    // A bare undefined name renders empty, as in Jinja.
    try testing.expectEqualStrings("", try renderTextForTest(a, "{ undefined_var }", &.{}));
}

test "i64.min edge cases don't overflow (abs, range, // -1, % -1)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const min = std.math.minInt(i64);
    // abs(i64.min) becomes a float instead of overflowing. Compare the exact
    // value: a wrapped i64 abs would print the negative min, which a check for
    // non-empty text accepts. The float must print exactly 2^63.
    const s = try renderTextForTest(a, "{ x|abs }", &.{.{ "x", .{ .integer = min } }});
    try testing.expectEqualStrings("9.223372036854776e+18", s);
    // The bound check rejects a range that starts at i64.min, without a crash.
    try testing.expectError(error.EvalError, renderToMap(a, "{ set_result(\"r\", range(-9223372036854775807 - 1, 1)|length) }", "{}"));
    // Integer overflow must error, not wrap to the opposite sign.
    try testing.expectError(error.EvalError, renderToMap(a, "{ set_result(\"r\", 9223372036854775807 + 1) }", "{}"));
    try testing.expectError(error.EvalError, renderToMap(a, "{ set_result(\"r\", 9223372036854775807 * 2) }", "{}"));
    try testing.expectEqual(@as(i64, 7), (try renderToMap(a, "{ set_result(\"r\", 3 + 4) }", "{}")).get("r").?.integer);
    // minInt // -1 and minInt % -1 error rather than overflow.
    try testing.expectError(error.EvalError, renderTextForTest(a, "{ x // -1 }", &.{.{ "x", .{ .integer = min } }}));
    try testing.expectError(error.EvalError, renderTextForTest(a, "{ x % -1 }", &.{.{ "x", .{ .integer = min } }}));
    // Negating i64.min would overflow, so it is an EvalError.
    try testing.expectError(error.EvalError, renderTextForTest(a, "{ -x }", &.{.{ "x", .{ .integer = min } }}));
}

test "deeply nested expressions and blocks error instead of overflowing the stack" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Nest = struct {
        fn build(alloc: std.mem.Allocator, open: []const u8, inner: []const u8, close: []const u8, n: usize) ![]const u8 {
            var buf: std.ArrayList(u8) = .empty;
            for (0..n) |_| try buf.appendSlice(alloc, open);
            try buf.appendSlice(alloc, inner);
            for (0..n) |_| try buf.appendSlice(alloc, close);
            return buf.items;
        }
    };
    const depth = 100_000;
    try testing.expectError(error.ParseError, renderToMap(a, try std.mem.concat(a, u8, &.{ "{ ", try Nest.build(a, "(", "1", ")", depth), " }" }), "{}"));
    try testing.expectError(error.ParseError, renderTextForTest(a, try std.mem.concat(a, u8, &.{ "{ ", try Nest.build(a, "not ", "1", "", depth), " }" }), &.{}));
    try testing.expectError(error.ParseError, renderTextForTest(a, try std.mem.concat(a, u8, &.{ "{ ", try Nest.build(a, "- ", "1", "", depth), " }" }), &.{}));
    try testing.expectError(error.ParseError, Template.init(a, try Nest.build(a, "{% if 1 %}", "x", "{% endif %}", depth)));
    try testing.expectError(error.ParseError, Template.init(a, try Nest.build(a, "{% for x in [1] %}", "x", "{% endfor %}", depth)));
    // Nesting within the bound still works.
    try testing.expectEqualStrings("x", try renderTextForTest(a, try Nest.build(a, "{% if 1 %}", "x", "{% endif %}", Ctx.max_depth - 1), &.{}));
}

test "fuzz render: arbitrary templates + payloads never crash" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var tbuf: [192]u8 = undefined;
            var pbuf: [128]u8 = undefined;
            const tn = smith.valueRangeAtMostWithHash(u32, 0, 192, 0);
            const pn = smith.valueRangeAtMostWithHash(u32, 0, 128, 1);
            smith.bytesWithHash(tbuf[0..tn], 2);
            smith.bytesWithHash(pbuf[0..pn], 3);
            var t = Template.init(testing.allocator, tbuf[0..tn]) catch return;
            defer t.deinit();
            var out: std.json.ObjectMap = .empty;
            t.render(a, pbuf[0..pn], &out) catch {};
            _ = renderTextForTest(a, tbuf[0..tn], &.{}) catch {};
        }
    }.run, .{});
}

test "fuzz expressions: operator soup never crashes" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const atoms = [_][]const u8{ "1", "-", " - ", "not ", " and ", " or ", " in ", " not in ", "x", ".y", "(", ")", "[", "]", ",", "|int", "|float", "\"s\"", "2.5", " is defined", "~", "//", "%", "{", "}", ":", "'%s%.1f\\n'", ".split()", "|urlencode", " if ", " else " };
            var src: std.ArrayList(u8) = .empty;
            try src.appendSlice(a, "{ ");
            const n = smith.valueRangeAtMostWithHash(u8, 0, 24, 0);
            for (0..n) |i| try src.appendSlice(a, atoms[smith.valueRangeAtMostWithHash(u8, 0, atoms.len - 1, @intCast(i + 1))]);
            try src.appendSlice(a, " }");
            _ = renderTextForTest(a, src.items, &.{.{ "x", .{ .integer = 3 } }}) catch {};
            const loop = try a.print("{{% for x in {s} %}}{{ x }}{{% else %}}-{{% endfor %}}", .{src.items[2 .. src.items.len - 2]});
            _ = renderTextForTest(a, loop, &.{.{ "x", .{ .integer = 3 } }}) catch {};
        }
    }.run, .{});
}

test "compare: int/float exact at 2^53, NaN per Python" {
    const big: i64 = (1 << 53) + 1;
    const big_f: f64 = @as(f64, @floatFromInt(@as(i64, 1 << 53)));
    try testing.expect(try compare("!=", .{ .integer = big }, .{ .float = big_f }));
    try testing.expect(!(try compare("==", .{ .integer = big }, .{ .float = big_f })));
    try testing.expect(try compare(">", .{ .integer = big }, .{ .float = big_f }));
    try testing.expect(try compare("<", .{ .float = big_f }, .{ .integer = big }));
    try testing.expect(try compare("==", .{ .integer = 1 }, .{ .float = 1.0 }));
    try testing.expect(try compare(">", .{ .integer = 2 }, .{ .float = 1.5 }));
    try testing.expect(try compare("<", .{ .integer = -2 }, .{ .float = -1.5 }));
    try testing.expect(try compare(">", .{ .float = 1.5 }, .{ .integer = 1 }));
    try testing.expect(!(try compare("==", .{ .float = std.math.nan(f64) }, .{ .float = std.math.nan(f64) })));
    try testing.expect(try compare("!=", .{ .float = std.math.nan(f64) }, .{ .integer = 1 }));
    try testing.expectError(error.EvalError, compare("<", .{ .float = std.math.nan(f64) }, .{ .integer = 1 }));
    var lst: std.json.Array = .init(std.testing.allocator);
    defer lst.deinit();
    try lst.append(.{ .integer = 1 });
    try testing.expect(try contains(.{ .array = lst }, .{ .float = 1.0 }));
    try testing.expect(!(try contains(.{ .array = lst }, .{ .float = 1.5 })));
}

test "regression: nested loops preserve outer bindings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("01011202", try renderTextForTest(arena.allocator(), "{% for x in range(2) %}{ x }{ loop.index }{% for x in range(1) %}{ x }{% endfor %}{ loop.index }{% endfor %}", &.{}));
}

test "regression: missing and null differ, objects iterate in insertion order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("True False True", try renderTextForTest(a, "{ none is defined } { missing is none } { none|default(42) is none }", &.{}));
    try testing.expectEqualStrings("a1b2", try renderTextForTest(a, "{% set d = payload|fromjson %}{% for k,v in d.items() %}{ k }{ v }{% endfor %}", &.{.{ "payload", .{ .string = "{\"a\":1,\"b\":2}" } }}));
}
test "fuzz nested bindings, null tests and object iteration" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const count = smith.valueRangeAtMostWithHash(u8, 0, 6, 0);
            const result = try renderTextForTest(a, "{% for x in range(n) %}{% for x in d %}{ x }{% endfor %}{ loop.index }{% endfor %}{ m is undefined }", &.{ .{ "n", .{ .integer = count } }, .{ "d", try std.json.parseFromSliceLeaky(Value, a, "{\"k\":null}", .{}) } });
            try testing.expectEqualSlices(u8, "True", result[count * 2 ..]);
            for (0..count) |i| try testing.expectEqualSlices(u8, &.{ 'k', @as(u8, @intCast(i)) + '1' }, result[i * 2 ..][0..2]);
        }
    }.run, .{});
}

/// Renders each case with the variables the expected text was made with.
fn expectLikeJinja(cases: []const [2][]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try std.json.parseFromSliceLeaky(Value, a, "{\"s\":\"caf\u{e9}\",\"xs\":[10,20],\"d\":{\"a\":1},\"n\":null,\"num\":5}", .{});
    var vars: [5]struct { []const u8, Value } = undefined;
    for (&vars, json.object.keys(), json.object.values()) |*v, key, value| v.* = .{ key, value };
    for (cases) |case| {
        errdefer std.debug.print("template: {s}\n", .{case[0]});
        if (std.mem.eql(u8, case[1], "ERROR"))
            try testing.expectError(error.EvalError, renderTextForTest(a, case[0], &vars))
        else
            try testing.expectEqualStrings(case[1], try renderTextForTest(a, case[0], &vars));
    }
}

test "looking up what is not there gives undefined, as in Jinja" {
    for ([_][]const u8{ "xs[5]", "xs[-3]", "xs[\"0\"]", "xs[1.0]", "xs[n]", "xs[zz]", "xs.a", "s[9]", "s[\"1\"]", "s.a", "d[1]", "d[n]", "d[[1]]", "d.a.b", "n.a", "n[\"a\"]", "n[0]", "num.a", "num[0]" }) |lookup| {
        var buf: [64]u8 = undefined;
        try expectLikeJinja(&.{.{ try std.mem.print(&buf, "{{ {s}|default(7) }}", .{lookup}), "7" }});
    }
    try expectLikeJinja(&.{
        .{ "{ xs[true] }{ xs[-1] }{ xs[5] }", "2020" },
        .{ "{ zz|length }{ zz|items|list }{ 1 in zz }{ 1 not in zz }", "0[]FalseTrue" },
        .{ "{ zz.a|default(7) }", "ERROR" },
        .{ "{ zz[0]|default(7) }", "ERROR" },
        .{ "{ d.a.b.c|default(7) }", "ERROR" },
        .{ "{ d.zz.b|default(7) }", "ERROR" },
        .{ "{ 1 in n }", "ERROR" },
    });
}

test "text and lists join and repeat but do not count as numbers" {
    try expectLikeJinja(&.{
        .{ "{ \"5\" * 3 }{ 2 * \"ab\" }{ \"ab\" * -1 }{ \"ab\" * true }", "555ababab" },
        .{ "{ [1] * 2 }{ 2 * [1] }{ [1] + [2] }{ \"\" * 9000000000000000000 }", "[1, 1][1, 1][1, 2]" },
        .{ "{ +5 }{ +5|abs }{ - -5 }{ -0.0 }{ +true }", "555-0.01" },
    });
    for ([_][]const u8{ "\"5\" + 1", "\"5\" - 1", "\"5\" / 1", "\"5\" // 1", "5 % \"3\"", "\"5\" ** 2", "-\"5\"", "+\"5\"", "-n", "n + 1", "[1] + \"a\"", "[1] - [2]", "\"ab\" * 1.0", "d + d", "-zz", "zz + 1" }) |source| {
        var buf: [64]u8 = undefined;
        try expectLikeJinja(&.{.{ try std.mem.print(&buf, "{{ {s} }}", .{source}), "ERROR" }});
    }
    var template = try Template.init(testing.allocator, "{ \"abc\" * 100000 }{ [1] * 9000000000000000000 }");
    defer template.deinit();
    try testing.expectError(error.OutOfMemory, template.renderText(testing.allocator, .empty, null));
}

test "a deeply nested payload is refused instead of overflowing the serializer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var results: std.json.ObjectMap = .empty;
    var template = try Template.init(testing.allocator, "{ set_result(\"length\", payload|fromjson|tojson|length) }");
    defer template.deinit();
    inline for (.{ jv.max_value_depth, jv.max_value_depth + 1, 300 }) |depth| {
        const payload = @as([depth]u8, @splat('[')) ++ @as([depth]u8, @splat(']'));
        const result = template.render(arena.allocator(), &payload, &results);
        if (depth > jv.max_value_depth) {
            try testing.expectError(error.EvalError, result);
        } else {
            try result;
            try testing.expectEqual(2 * depth, results.get("length").?.integer);
        }
    }
}

test "filters take keyword arguments" {
    try expectLikeJinja(&.{
        .{ "{ 2.675|round(precision=2) }{ 2.675|round(precision=2, method=\"ceil\") }{ 2.675|round(2, method=\"floor\") }{ 2.675|round(method=\"ceil\") }", "2.672.682.673.0" },
        .{ "{ 0|default(\"x\", boolean=true) }{ zz|default(default_value=\"y\") }{ zz|d(boolean=true) }", "xy" },
        .{ "{ \"abc\"|int(default=4) }{ \"abc\"|float(default=4) }{ xs|join(d=\"-\") }{ \"xax\"|trim(chars=\"x\") }", "4410-20a" },
        .{ "{ \"ff\"|int(base=16) } { \"0x1F\"|int(0, 16) } { \"-0b11\"|int(0, 2) } { \"12\"|int(base=8) } { \"zz\"|int(4, 16) }", "255 31 -3 10 4" },
        .{ "{ \"a-a\"|replace(old=\"a\", new=\"b\") }{ \"a-a\"|replace(\"a\", \"b\", 1) }{ \"a-a\".replace(\"a\", \"b\", 1) }{ \"ab\"|replace(\"\", \"-\", count=2) }", "b-bb-ab-a-a-b" },
        .{ "{ \"a\"|upper() }{ xs|tojson(indent=2)|length > 0 }", "ATrue" },
        .{ "{ 2.675|round(\n  2,\n) }{ \"a-b\"|replace(old=\"-\", new=\"\", ) }", "2.67ab" },
        .{ "{ 2.675|round(nope=1) }", "ERROR" },
        .{ "{ 2.675|round(2, precision=1) }", "ERROR" },
        .{ "{ \"a\"|upper(1) }", "ERROR" },
        .{ "{ xs|length(1) }", "ERROR" },
        .{ "{ xs|nope }", "ERROR" },
    });
}

test "slices of text and lists match Python" {
    try expectLikeJinja(&.{
        .{ "{ xs[1:] }", "[20]" },
        .{ "{ s[:-1] }", "caf" },
        .{ "{ s[-2:] }", "f\u{e9}" },
        .{ "{ s[1:3] }", "af" },
        .{ "{ s[::-1] }", "\u{e9}fac" },
        .{ "{ s[::2] }", "cf" },
        .{ "{ xs[::-1] }", "[20, 10]" },
        .{ "{ xs[5:] }", "[]" },
        .{ "{ xs[:none] }", "[10, 20]" },
        .{ "{ s[3:1] }", "" },
        .{ "{ s[-9:2] }", "ca" },
        .{ "{ s[9:0:-2] }", "\u{e9}a" },
        .{ "{ [1,2,3,4,5][4:0:-2] }", "[5, 3]" },
        .{ "{ d[1:] }", "ERROR" },
        .{ "{ num[1:] }", "ERROR" },
        .{ "{ xs[::0] }", "ERROR" },
        .{ "{ xs[\"a\":] }", "ERROR" },
    });
}

test "tests take arguments and bind like filters" {
    try expectLikeJinja(&.{
        .{ "{ num is divisibleby 5 }", "True" },
        .{ "{ num is divisibleby(2) }", "False" },
        .{ "{ num is gt 3 and num is lt(9) }", "True" },
        .{ "{ 2 * num is gt 3 }", "2" },
        .{ "{ num + 1 is number }", "6" },
        .{ "{ num is eq 5.0 }", "True" },
        .{ "{ num is ne 5 }", "False" },
        .{ "{ num is in [4,5] }", "True" },
        .{ "{ num is not in xs }", "True" },
        .{ "{ true is true }", "True" },
        .{ "{ 1 is true }", "False" },
        .{ "{ n is false }", "False" },
        .{ "{ num is sameas 5 }", "True" },
        .{ "{ num is sameas 5.0 }", "False" },
        .{ "{ \"AB\" is upper }", "True" },
        .{ "{ \"Ab\" is upper }", "False" },
        .{ "{ \"ab1\" is lower }", "True" },
        .{ "{ \"1\" is lower }", "False" },
        .{ "{ 0.5 is even }", "False" },
        .{ "{ num is odd }", "True" },
        .{ "{ num is equalto 5 if true else 1 }", "True" },
        .{ "{ num is greaterthan 5 }", "False" },
        .{ "{ num is lessthan 6 }", "True" },
        .{ "{ num is le 5 }", "True" },
        .{ "{ num is ge 6 }", "False" },
        .{ "{ \"a\" is even }", "ERROR" },
        .{ "{ num is divisibleby }", "ERROR" },
        .{ "{ num is defined(1) }", "ERROR" },
        .{ "{ num is nope }", "ERROR" },
        .{ "{ num is divisibleby 0 }", "ERROR" },
    });
}

test "list filters match Jinja" {
    try expectLikeJinja(&.{
        .{ "{ [3,1,2]|sort }", "[1, 2, 3]" },
        .{ "{ [\"b\",\"A\",\"c\"]|sort }", "['A', 'b', 'c']" },
        .{ "{ [\"b\",\"A\"]|sort(case_sensitive=true) }", "['A', 'b']" },
        .{ "{ [3,1,2]|sort(reverse=true) }", "[3, 2, 1]" },
        .{ "{ [[2,1],[1,9],[1,2]]|sort }", "[[1, 2], [1, 9], [2, 1]]" },
        .{ "{ [{\"v\":2},{\"v\":1}]|sort(attribute=\"v\") }", "[{'v': 1}, {'v': 2}]" },
        .{ "{ [3,1,2]|max }", "3" },
        .{ "{ [3,1,2]|min }", "1" },
        .{ "{ [\"b\",\"A\"]|max }", "b" },
        .{ "{ []|max }", "" },
        .{ "{ [{\"v\":2},{\"v\":3}]|max(attribute=\"v\") }", "{'v': 3}" },
        .{ "{ xs|sum }", "30" },
        .{ "{ [1.5,2]|sum }", "3.5" },
        .{ "{ [{\"v\":2},{\"v\":3}]|sum(attribute=\"v\") }", "5" },
        .{ "{ xs|sum(start=1) }", "31" },
        .{ "{ [\"a\",\"A\",1,1.0]|unique|list }", "['a', 1]" },
        .{ "{ \"abc\"|reverse }", "cba" },
        .{ "{ xs|reverse|list }", "[20, 10]" },
        .{ "{ {\"b\":1,\"A\":2}|dictsort|map(\"first\")|list }", "['A', 'b']" },
        .{ "{ {\"b\":1,\"A\":2}|dictsort(by=\"value\")|list|first|first }", "b" },
        .{ "{ {\"b\":1,\"A\":2}|dictsort(true)|first|last }", "2" },
        .{ "{ xs|map(\"string\")|join(\"-\") }", "10-20" },
        .{ "{ [{\"v\":2},{}]|map(attribute=\"v\",default=0)|list }", "[2, 0]" },
        .{ "{ [{\"v\":[7,8]}]|map(attribute=\"v.1\")|list }", "[8]" },
        .{ "{ [\"1\",\"x\"]|map(\"int\",default=9)|list }", "[1, 9]" },
        .{ "{ xs|select(\"gt\",10)|list }", "[20]" },
        .{ "{ xs|select(\">\",10)|list }", "[20]" },
        .{ "{ [0,1,none]|select|list }", "[1]" },
        .{ "{ [0,1,none]|reject|list }", "[0, None]" },
        .{ "{ xs|reject(\"divisibleby\",20)|list }", "[10]" },
        .{ "{ [{\"v\":2},{\"v\":3}]|selectattr(\"v\",\"odd\")|list|length }", "1" },
        .{ "{ [{\"v\":2},{\"v\":0}]|selectattr(\"v\")|list|length }", "1" },
        .{ "{ [{\"v\":2},{\"v\":0}]|rejectattr(\"v\",\"in\",[2])|list|length }", "1" },
        .{ "{ [{\"v\":\"x\"}]|join(\"-\",attribute=\"v\") }", "x" },
        .{ "{ [1,\"a\"]|sort }", "ERROR" },
        .{ "{ [\"a\"]|sum }", "ERROR" },
        .{ "{ num|sort }", "ERROR" },
        .{ "{ xs|map }", "ERROR" },
        .{ "{ xs|select(\"nope\") }", "ERROR" },
        .{ "{ xs|map(attribute=\"a\",nope=1) }", "ERROR" },
    });
}

test "text is formatted as in Python" {
    try expectLikeJinja(&.{
        .{ "{ \"%.1f\"|format(2.25) }", "2.2" },
        .{ "{ \"%5.2f.\"|format(2.5) }", " 2.50." },
        .{ "{ \"%-5s.\"|format(\"a\") }", "a    ." },
        .{ "{ \"%05d\"|format(-7) }", "-0007" },
        .{ "{ \"%+d\"|format(7) }", "+7" },
        .{ "{ \"%x %X\"|format(255,-255) }", "ff -FF" },
        .{ "{ \"%5s%-3d.\"|format(\"ab\",7) }", "   ab7  ." },
        .{ "{ \"%.2s\"|format(\"abc\") }", "ab" },
        .{ "{ \"%d%%\"|format(7) }", "7%" },
        .{ "{ \"%s\"|format }", "ERROR" },
        .{ "{ \"%05.1f\"|format(-2.55) }", "-02.5" },
        .{ "{ \"{:.2f}\".format(2.675) }", "2.67" },
        .{ "{ \"{} {}\".format(1,\"b\") }", "1 b" },
        .{ "{ \"{1}{0}\".format(1,2) }", "21" },
        .{ "{ \"{a}\".format(a=3) }", "3" },
        .{ "{ \"{{}}{:>4}|{:<4}|{:^5}|\".format(\"a\",1,\"b\") }", "{}   a|1   |  b  |" },
        .{ "{ \"{:05d} {:+.1f} {:x}\".format(-42,1.25,255) }", "-0042 +1.2 ff" },
        .{ "{ \"{:*^7}\".format(\"hi\") }", "**hi***" },
        .{ "{ \"{:.2}\".format(\"abc\") }", "ab" },
        .{ "{ \"{:6}|{:6}\".format(\"a\",1) }", "a     |     1" },
        .{ "{ \"{}\".format() }", "ERROR" },
        .{ "{ \"{\".format(1) }", "ERROR" },
        .{ "{ \"{:.1f}\".format(\"a\") }", "ERROR" },
        .{ "{ \"{:q}\".format(1) }", "ERROR" },
        .{ "{ \"{0\".format(1) }", "ERROR" },
    });
}

test "string methods match Python" {
    try expectLikeJinja(&.{
        .{ "{ \"a,b,c\".split(\",\",1) }", "['a', 'b,c']" },
        .{ "{ \" a b c \".split(none,1) }", "['a', 'b c ']" },
        .{ "{ \"xaxx\".lstrip(\"x\") }", "axx" },
        .{ "{ \"xaxx\".rstrip(\"x\") }", "xa" },
        .{ "{ \" a \".lstrip() ~ \".\" }", "a ." },
        .{ "{ \" a \".rstrip() ~ \".\" }", " a." },
        .{ "{ \"xx\".rstrip(\"x\") ~ \".\" }", "." },
        .{ "{ s.find(\"\\u00e9\") }", "3" },
        .{ "{ s.find(\"z\") }", "-1" },
        .{ "{ s.index(\"f\") }", "2" },
        .{ "{ s.index(\"z\") }", "ERROR" },
        .{ "{ \"banana\".count(\"an\") }", "2" },
        .{ "{ \"ab\".count(\"\") }", "3" },
        .{ "{ \"12\".isdigit() }", "True" },
        .{ "{ \"1a\".isdigit() }", "False" },
        .{ "{ \"\".isdigit() }", "False" },
        .{ "{ \"-7\".zfill(4) }", "-007" },
        .{ "{ \"abc\".zfill(2) }", "abc" },
        .{ "{ \"-\".join([\"a\",\"b\"]) }", "a-b" },
        .{ "{ \"-\".join([1]) }", "ERROR" },
        .{ "{ \"it's a-b\".title() }", "It'S A-B" },
        .{ "{ \"aB c\".capitalize() }", "Ab c" },
    });
}

test "title, truncate, escape and tojson match Jinja" {
    try expectLikeJinja(&.{
        .{ "{ \"it's a-b (c d\"|title }", "It's A-B (C D" },
        .{ "{ \"a,b\"|title }", "A,b" },
        .{ "{ \"hello big world\"|truncate(9,leeway=0) }", "hello..." },
        .{ "{ \"hello big world\"|truncate(9,true,leeway=0) }", "hello ..." },
        .{ "{ \"hello big world\"|truncate(12,false,\"!\",0) }", "hello big!" },
        .{ "{ \"hello\"|truncate(3) }", "hello" },
        .{ "{ \"hello\"|truncate(2,leeway=0) }", "ERROR" },
        .{ "{ \"<a href='x'>&\\\"\"|escape }", "&lt;a href=&#39;x&#39;&gt;&amp;&#34;" },
        .{ "{ \"<\"|e }", "&lt;" },
        .{ "{ {\"b\":[1,2.0,none,true],\"a\":\"\\u00e9<'\"}|tojson }", "{\"a\": \"\\u00e9\\u003c\\u0027\", \"b\": [1, 2.0, null, true]}" },
        .{ "{ 1e-07|tojson }", "1e-07" },
        .{ "{ true|abs }", "1" },
        .{ "{ true|round }", "1" },
        .{ "{ -1.5|abs }", "1.5" },
    });
}

test "ranges, tuples and adjacent text" {
    try expectLikeJinja(&.{
        .{ "{ range(1,10,3)|list }", "[1, 4, 7]" },
        .{ "{ range(3,0,-1)|list }", "[3, 2, 1]" },
        .{ "{ range(0,-5)|list }", "[]" },
        .{ "{ range(0,5,0) }", "ERROR" },
        .{ "{ ()|length }", "0" },
        .{ "{ dict(a=1).a }", "1" },
        .{ "{ \"a\" \"b\" 'c' }", "abc" },
        .{ "{ [\"a\" \"b\"]|length }", "1" },
    });
}

test "fuzz sliceValue: text and lists slice alike" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const text: Value = .{ .string = "a\u{e9}bc\u{1f600}"[0..byteOffset("a\u{e9}bc\u{1f600}", smith.valueRangeAtMostWithHash(u8, 0, 5, 0))] };
            var parts: [3]?Value = @splat(null);
            for (&parts, 1..) |*part, hash| {
                const n = smith.valueRangeAtMostWithHash(i8, -8, 8, @intCast(hash));
                if (n != 8) part.* = .{ .integer = if (n == -8) std.math.minInt(i64) else n };
            }
            const list: Value = .{ .array = .fromOwnedSlice(a, try a.dupe(Value, try iterate(a, text))) };
            const from_text = sliceValue(a, text, parts) catch |err| {
                try testing.expectError(err, sliceValue(a, list, parts));
                return;
            };
            const from_list = try sliceValue(a, list, parts);
            try testing.expectEqualStrings(try joinArray(a, from_list, ""), from_text.string);
        }
    }.run, .{});
}

test "fuzz text formats: a result, EvalError or OutOfMemory, at least as wide as asked" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            const parts = [_][]const u8{ "%", "{", "}", ":", "0", "5", "12", ".", "-", "+", "<", ">", "^", "*", "d", "s", "f", "x", "a", "\u{e9}", " " };
            var buf: [64]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            for (0..smith.valueRangeAtMostWithHash(u8, 0, 12, 0)) |_|
                try w.writeAll(parts[smith.valueRangeAtMostWithHash(u8, 0, parts.len - 1, 1)]);
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            for ([_]Value{ .{ .integer = -42 }, .{ .float = 2.5 }, .{ .string = "h\u{e9}" } }) |v| {
                for ([_]RenderError!Value{ formatString(a, w.buffered(), v), formatFields(a, w.buffered(), &.{v}, .empty) }) |result| {
                    const text = result catch |err| {
                        try testing.expect(err != error.ParseError);
                        continue;
                    };
                    try testing.expect(std.unicode.utf8ValidateSlice(text.string));
                }
                const width = smith.valueRangeAtMostWithHash(u8, 0, 40, 2);
                var out: std.ArrayList(u8) = .empty;
                try appendFormatted(&out, a, v, .{ .width = width });
                try testing.expectEqual(@max(width, unicode_case.codepointCount(try toString(a, v))), unicode_case.codepointCount(out.items));
            }
        }
    }.run, .{});
}

test "fuzz writeJson: the text parses back to the same value" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [24]u8 = undefined;
            const text = buf[0..smith.slice(&buf)];
            if (!std.unicode.utf8ValidateSlice(text)) for (text) |*byte| {
                byte.* &= 0x7f;
            };
            const number = smith.valueWithHash(i32, 1);
            var object: std.json.ObjectMap = .empty;
            try object.put(a, text, .{ .float = @as(f64, @floatFromInt(number)) / 8 });
            try object.put(a, "<k>", newArray(a, try a.dupe(Value, &.{ .{ .string = text }, .{ .integer = number }, .null })));
            const v: Value = .{ .object = object };
            const json = try applyFilter(a, .tojson, v, @splat(null));
            for (json.string) |byte| try testing.expect(std.ascii.isAscii(byte) and byte != '<');
            try testing.expect(valueEql(v, try parseJson(a, json.string)));
        }
    }.run, .{});
}

test "sorting keeps the order of equal items, also in reverse" {
    try expectLikeJinja(&.{
        .{ "{ [\"a\",\"B\",\"A\",\"b\"]|sort|join }", "aABb" },
        .{ "{ [\"a\",\"B\",\"A\",\"b\"]|sort(reverse=true)|join }", "BbaA" },
    });
}

test "number literals take exponents and separators" {
    try expectLikeJinja(&.{
        .{ "{ 1e3 } { 1.5e-3 } { 1E+3 } { 1_000 } { 1_000.5 } { 1.a|default(7) }", "1000.0 0.0015 1000.0 1000 1000.5 7" },
        .{ "{ 5 is integer }{ 5.0 is float }{ true is number }{ zz is iterable }{ s is sequence }", "TrueTrueTrueTrueTrue" },
    });
    for ([_][]const u8{ "{ 1__0 }", "{ 1_ }", "{ 1. }", "{ 1e }", "{ 12abc }", "{ .5 }" }) |source|
        try testing.expectError(error.ParseError, Template.init(testing.allocator, source));
}

test "whitespace control and raw blocks match Jinja" {
    try expectLikeJinja(&.{
        .{ "a \n{%- if 1 -%} \n b \n{%- endif -%}\n c", "abc" },
        .{ "a \n{%+ if 1 +%} \n b \n{% endif %}\n c", "a \n \n b \n\n c" },
        .{ "a {- 5 -} b", "a5b" },
        .{ "a {-5} b", "a5 b" },
        .{ "a {- -5 -} b", "a-5b" },
        .{ "a {5-} b", "a 5b" },
        .{ "a {+5} b", "a 5 b" },
        .{ "a {-5-3-} b", "a2b" },
        .{ "a {--5} b", "a-5 b" },
        .{ "a {#- c -#} b{#-#} c", "ab c" },
        .{ "a\u{a0}{#+ c +#} b", "a\u{a0} b" },
        .{ "{ \"a -} b\" }{ {\"a\":1}-}  b", "a -} b{'a': 1}b" },
        .{ "{% set x = \"%}\" -%} { x }", "%}" },
        .{ "{% if(num > 1) %}y{% endif %}", "y" },
        .{ "{% raw %}{\"a\":1}{% endraw %}", "{\"a\":1}" },
        .{ "x {%- raw -%} {\"a\":1} {%- endraw -%} y", "x{\"a\":1}y" },
        .{ "{%raw%}{% if %}{%'{%endraw%}", "{% if %}{%'" },
    });
    for ([_][]const u8{ "a {5+} b", "a {+ 5 +} b", "{%-%}", "{% raw %}x", "{% raw %}{% endraw", "{% endraw %}", "{#" }) |source|
        try testing.expectError(error.ParseError, Template.init(testing.allocator, source));
}

test "a syntax error anywhere fails when the template is loaded" {
    for ([_][]const u8{
        "{ 1 + }",                      "{ (1 }",                           "{ xs[] }",      "{% set x = 1 + %}",             "{% if 1 + %}{% endif %}",      "{% if 0 %}{% elif ( %}{% endif %}",
        "{% for x in ( %}{% endfor %}", "{% for x in xs if %}{% endfor %}", "{% do %}",      "{% do 1 1 %}",                  "{% if 0 %}{ 1 1 }{% endif %}", "{ 1, 2 }",
        "{ 2|round(,) }",               "{ 2|round(1,,) }",                 "{ 2|round(1 }", "{ 2|round(=1) }",               "{ xs[0:1:2:3] }",              "{ xs[1 2] }",
        "{ xs[1:2 }",
        // Tags Jinja does not know, or this subset does not.
                          "{% xs %}",                         "{% break %}",   "{% with y = 1 %}{% endwith %}",
    }) |source| {
        errdefer std.debug.print("template: {s}\n", .{source});
        try testing.expectError(error.ParseError, Template.init(testing.allocator, source));
    }
}

test "fuzz tags: every byte outside a tag is kept or is stripped whitespace" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            // No tag contains the letter "b".
            const parts = [_][]const u8{ " ", "\n", "b", "{ 5 }", "{- 5 -}", "{-5}", "{# x -#}", "{%- if 1 -%}", "{% endif %}", "{% raw %}", "{%- endraw -%}", "{", "-", "%}" };
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var source: std.ArrayList(u8) = .empty;
            const n = smith.valueRangeAtMostWithHash(u8, 0, 16, 0);
            for (0..n) |i| try source.appendSlice(a, parts[smith.valueRangeAtMostWithHash(u8, 0, parts.len - 1, @intCast(i + 1))]);
            const tokens = tokenize(a, source.items) catch return;
            var at: usize = 0;
            for (tokens) |token| {
                const text = switch (token) {
                    inline else => |t| t,
                };
                at = std.mem.findPos(u8, source.items, at, text) orelse return error.TestUnexpectedResult;
                at += text.len;
            }
            try testing.expect(std.mem.findScalar(u8, source.items[at..], 'b') == null);
        }
    }.run, .{});
}
