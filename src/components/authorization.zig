//! access.* (authorization) API component — Moonraker-compatible.
//!
//! Reference: `vendor/moonraker/moonraker/components/authorization.py`.
//!
//! Endpoints registered (mirrors authorization.py, with the same auth_required
//! flags):
//!
//!   POST            /access/login          → access.login           (auth_required=false)
//!   POST            /access/logout         → access.logout
//!   POST            /access/refresh_jwt    → access.refresh_jwt      (auth_required=false)
//!   GET/POST/DELETE /access/user           → access.user            (RequestType.all())
//!   GET             /access/users/list     → access.users.list
//!   POST            /access/user/password  → access.user.password
//!   GET/POST        /access/api_key        → access.get_api_key, access.post_api_key
//!   GET             /access/oneshot_token  → access.oneshot_token
//!   GET             /access/info           → access.info             (auth_required=false)
//!
//! === CRYPTO / FORMAT PARITY (byte-exact with Moonraker) ===
//!
//! Password hashing (authorization.py `_login_jwt_user`, `_handle_password_reset`):
//!   hashed = pbkdf2_hmac('sha256', password, salt, 100000).hex()
//!   salt   = secrets.token_bytes(32), stored as hex.
//!   HASH_ITER = 100000.  We use std.crypto.pwhash.pbkdf2 with HmacSha256 and
//!   verified byte-exact equality against Python hashlib (see tests).
//!
//! JWT (authorization.py `_generate_jwt` / `decode_jwt`): EdDSA (Ed25519).
//!   header  = {"kid": <jwk_id>, "alg": "EdDSA", "typ": "JWT"}   (insertion order)
//!   payload = {"iss": <issuer>, "aud": "Moonraker", "iat": <t>,
//!              "exp": <t+exp>, "username": <user>, "token_type": <type>}
//!   Both are serialized as COMPACT json (msgspec / json.dumps separators
//!   (",", ":")) then base64url-encoded WITHOUT padding. The signed message is
//!   `base64url(header) "." base64url(payload)`; the Ed25519 signature over that
//!   message is base64url-appended. The Ed25519 secret is stored as a 64-char
//!   hex of the 32-byte seed (libnacl Signer.hex_seed()); we reconstruct the
//!   keypair with KeyPair.generateDeterministic(seed) — standard, interchangeable
//!   with libnacl.
//!
//! API key (authorization.py): uuid4().hex (32 lowercase hex chars), stored in
//!   the user table under the reserved API_USER row's password column.
//!
//! Oneshot token (authorization.py `get_oneshot_token`):
//!   base64.b32encode(os.urandom(20)).decode() → 32-char uppercase RFC4648
//!   base32, single-use, IP-bound, 5-second TTL.
//!
//! Persistence: users are stored in the DataStore namespace "authorized_users"
//!   (Moonraker uses a SQL table; phobos uses the namespaced KV store). Each row
//!   is keyed by username and carries the UserInfo fields.
//! Startup aborts on unreadable or malformed auth data. Credential changes
//! become visible only after persistence succeeds. Usernames are nonempty
//! single DataStore record keys and cannot contain dots.

const std = @import("std");
const sort_strings = @import("../util/sort_strings.zig");
const webreq = @import("../json/params.zig");
const jv = @import("../json/value.zig");
const registry = @import("../server/registry.zig");
const ds = @import("../store/datastore.zig");
const clock = @import("../util/clock.zig");
const unicode_case = @import("../util/unicode_case.zig");

const Registry = registry.Registry;
const DataStore = ds.DataStore;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const Ed25519 = std.crypto.sign.Ed25519;
const b64url = std.base64.url_safe_no_pad;
const IpAddress = std.Io.net.IpAddress;

/// Parse an IP string (no port) into an `IpAddress`. Mirrors Python's
/// `ipaddress.ip_address`. Returns error on invalid input.
fn parseIp(text: []const u8) !IpAddress {
    return IpAddress.parse(text, 0);
}

// --- Constants (mirror authorization.py) ---

pub const user_namespace: [:0]const u8 = "authorized_users";
pub const hash_iter: u32 = 100000;
pub const api_user = "_API_KEY_USER_";
pub const trusted_user = "_TRUSTED_USER_";
pub const jwt_audience = "Moonraker";
pub const jwt_exp_seconds: i64 = 3600; // JWT_EXP_TIME = 1 hour
pub const oneshot_timeout_s: i64 = 5; // ONESHOT_TIMEOUT
/// Bound on live oneshot tokens retained after lazy pruning; a client minting
/// faster than the 5s expiry would otherwise grow `oneshot` without limit.
pub const max_oneshot_tokens: usize = 128;
/// Bound on retained user accounts. Creation is privileged and IP-paced,
/// but neither is a lifetime cap: a steady trickle (or a hand-edited store
/// row set loaded at startup) would grow `users` and its persisted mirror
/// without limit. At cap, new creation is refused (existing accounts,
/// including the API user, are unaffected).
pub const max_users: usize = 256;
/// Bounded replay ledger for `handlePostApiKey` Idempotency-Key values:
/// a lost-response retry returns the key minted by the first attempt
/// instead of rotating again (which would orphan the key the client
/// never received). FIFO; keys past the window re-rotate on replay.
const max_api_key_replays: usize = 128;
/// Bounded replay ledger for `handleUserPost` Idempotency-Key values:
/// a lost-response retry of account creation returns tokens for the
/// account the first attempt created (password re-verified) instead of
/// `UserExists`, which would strand the client with no credential.
/// FIFO; keys past the window fall back to `UserExists`.
const max_user_create_replays: usize = 128;
pub const default_login_timeout_days: i64 = 90; // login_timeout default

pub fn isReservedUser(name: []const u8) bool {
    return std.mem.eql(u8, name, api_user) or std.mem.eql(u8, name, trusted_user);
}

/// DataStore keys use dots for paths, so each username must be one record key.
/// Also rejects what cannot round-trip as identity: NUL/control characters
/// (truncated at C boundaries in the store/JWT layers), '/' and '\\' (path
/// separators), invalid UTF-8 (JSON/DataStore text is UTF-8; a raw 0xFF byte
/// would be stored but never match a JSON-decoded login), and non-ASCII
/// controls/format characters (C1 controls incl. NEL U+0085, bidi overrides
/// and isolates, zero-width joiner/space, BOM, word joiner): a byte check
/// (`< 0x20`) misses every multi-byte control, and such characters in an
/// identity string change how the name renders without changing its bytes,
/// so two visually identical/different-looking names can collide or spoof.
/// Load-time form (existing Moonraker-created rows): only the structural
/// checks whose violation means the stored key can never round-trip.
/// Format/control characters already present in a stored name are loaded
/// as-is — rejecting them here would brick that account at startup; the
/// strict form below governs newly created/updated names instead.
fn validateStoredUsername(name: []const u8) error{InvalidParams}!void {
    if (name.len == 0 or std.mem.findScalar(u8, name, '.') != null) return error.InvalidParams;
    if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidParams;
    if (std.mem.findAny(u8, name, "/\\\x00") != null) return error.InvalidParams;
    for (name) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidParams;
}

fn validateUsername(name: []const u8) error{InvalidParams}!void {
    try validateStoredUsername(name);
    var it = std.unicode.Utf8View.initUnchecked(name).iterator();
    while (it.nextCodepoint()) |c| {
        if (c >= 0x7f and c <= 0x9f) return error.InvalidParams;
        if (switch (c) {
            0x00AD, // soft hyphen (format)
            0x0600...0x0605,
            0x061C,
            0x06DD,
            0x070F,
            0x0890...0x0891,
            0x08E2,
            0x180E,
            0x200B...0x200F,
            0x202A...0x202E,
            0x2060...0x206F,
            0xFEFF,
            0xFFF9...0xFFFB,
            0x110BD,
            0x110CD,
            0x13430...0x13438,
            0x1BCA0...0x1BCA3,
            0x1D173...0x1D182,
            0xE0001,
            0xE0020...0xE007F,
            => true,
            else => false,
        }) return error.InvalidParams;
    }
}

// --- Crypto helpers ---

/// PBKDF2-HMAC-SHA256 hex digest of `password` with `salt` (raw bytes) over
/// `hash_iter` rounds, as 64 lowercase hex chars. Matches authorization.py.
pub fn hashPassword(password: []const u8, salt: []const u8) [64]u8 {
    var dk: [32]u8 = undefined;
    std.crypto.pwhash.pbkdf2(&dk, password, salt, hash_iter, HmacSha256) catch unreachable;
    return std.fmt.bytesToHex(dk, .lower);
}

/// Constant-time comparison of two equal-or-different-length byte slices.
pub fn constEql(comptime len: usize, a: []const u8, b: []const u8) bool {
    if (a.len != len or b.len != len) return false;
    return std.crypto.timing_safe.eql([len]u8, a[0..len].*, b[0..len].*);
}

/// RFC4648 base32 (upper-case, no padding for 20-byte inputs that align to a
/// 40-bit boundary). Matches Python `base64.b32encode(os.urandom(20))`.
/// 20 bytes → 32 chars exactly (no '=' padding needed).
fn base32Encode(out: []u8, data: []const u8) []const u8 {
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
    var bit_buf: u64 = 0;
    var bits: u6 = 0;
    var oi: usize = 0;
    for (data) |byte| {
        bit_buf = (bit_buf << 8) | byte;
        bits += 8;
        while (bits >= 5) {
            bits -= 5;
            const idx: u5 = @intCast((bit_buf >> bits) & 0x1f);
            out[oi] = alphabet[idx];
            oi += 1;
        }
    }
    if (bits > 0) {
        const idx: u5 = @intCast((bit_buf << (5 - bits)) & 0x1f);
        out[oi] = alphabet[idx];
        oi += 1;
    }
    return out[0..oi];
}

// --- JWT ---

pub const JwtError = error{
    Malformed,
    InvalidHeader,
    InvalidKeyId,
    BadSignature,
    InvalidClaims,
    TokenTypeMismatch,
    InvalidIssuer,
    InvalidAudience,
    Expired,
    UnknownUser,
    OutOfMemory,
};

pub const TokenType = enum {
    access,
    refresh,

    pub fn str(self: TokenType) []const u8 {
        return @tagName(self);
    }

    /// Inverse of `str`; null for any other `token_type` claim value.
    pub fn parse(s: []const u8) ?TokenType {
        return std.meta.stringToEnum(TokenType, s);
    }
};

/// Serialize a JSON object built from ordered (key, value) string/int pairs in a
/// compact form (no whitespace), matching msgspec / json.dumps(separators=(",",
/// ":")). This is byte-exact so JWT signatures interoperate with Moonraker.
const JwtField = union(enum) {
    str: []const u8,
    int: i64,
};

fn writeCompactObject(
    alloc: std.mem.Allocator,
    fields: []const struct { key: []const u8, val: JwtField },
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    var w: std.json.Stringify = .{ .writer = &aw.writer };
    try w.beginObject();
    for (fields) |f| {
        try w.objectField(f.key);
        switch (f.val) {
            .str => |s| try w.write(s),
            .int => |i| try w.write(i),
        }
    }
    try w.endObject();
    return aw.toOwnedSlice();
}

/// Generate a signed JWT for `username` using `jwk_id` and the Ed25519 keypair
/// derived from `seed`. `now` is the current unix time (seconds). The resulting
/// token string is allocated in `alloc`.
pub fn generateJwt(
    alloc: std.mem.Allocator,
    issuer: []const u8,
    username: []const u8,
    jwk_id: []const u8,
    seed: [32]u8,
    token_type: TokenType,
    now: i64,
    exp_seconds: i64,
) ![]const u8 {
    const header_json = try writeCompactObject(alloc, &.{
        .{ .key = "kid", .val = .{ .str = jwk_id } },
        .{ .key = "alg", .val = .{ .str = "EdDSA" } },
        .{ .key = "typ", .val = .{ .str = "JWT" } },
    });
    const payload_json = try writeCompactObject(alloc, &.{
        .{ .key = "iss", .val = .{ .str = issuer } },
        .{ .key = "aud", .val = .{ .str = jwt_audience } },
        .{ .key = "iat", .val = .{ .int = now } },
        .{ .key = "exp", .val = .{ .int = now + exp_seconds } },
        .{ .key = "username", .val = .{ .str = username } },
        .{ .key = "token_type", .val = .{ .str = token_type.str() } },
    });

    const enc_header = try b64urlEncodeAlloc(alloc, header_json);
    const enc_payload = try b64urlEncodeAlloc(alloc, payload_json);

    // Signed message = enc_header "." enc_payload
    const msg = try alloc.print("{s}.{s}", .{ enc_header, enc_payload });

    const kp = try Ed25519.KeyPair.generateDeterministic(seed);
    const sig = try kp.sign(msg, null);
    const enc_sig = try b64urlEncodeAlloc(alloc, &sig.toBytes());

    return alloc.print("{s}.{s}", .{ msg, enc_sig });
}

fn b64urlEncodeAlloc(alloc: std.mem.Allocator, data: []const u8) ![]const u8 {
    const out = try alloc.alloc(u8, b64url.Encoder.calcSize(data.len));
    return b64url.Encoder.encode(out, data);
}

fn b64urlDecodeAlloc(alloc: std.mem.Allocator, data: []const u8) ![]u8 {
    const n = b64url.Decoder.calcSizeForSlice(data) catch return error.Malformed;
    const out = try alloc.alloc(u8, n);
    b64url.Decoder.decode(out, data) catch return error.Malformed;
    return out;
}

/// The verified claims extracted from a JWT.
pub const JwtClaims = struct {
    username: []const u8,
    jwk_id: []const u8,
    token_type: []const u8,
    iss: []const u8,
    aud: []const u8,
    exp: i64,
    iat: i64,
};

/// Parse and verify a JWT against `public_key`. Validates header (typ/alg), the
/// Ed25519 signature, and the claims (token_type, iss, aud, exp if check_exp).
/// `now` is the current unix time. The caller supplies the public key resolved
/// from the token's `kid`; signature verification is therefore tied to the
/// stored key. All strings borrow from `alloc`-decoded buffers.
pub fn decodeJwt(
    alloc: std.mem.Allocator,
    token: []const u8,
    public_key: Ed25519.PublicKey,
    expected_type: TokenType,
    issuer: []const u8,
    now: i64,
    check_exp: bool,
) JwtError!JwtClaims {
    // Split into header.payload.signature.
    const last_dot = std.mem.findScalarLast(u8, token, '.') orelse return error.Malformed;
    const message = token[0..last_dot];
    const enc_sig = token[last_dot + 1 ..];
    const first_dot = std.mem.findScalar(u8, message, '.') orelse return error.Malformed;
    const enc_header = message[0..first_dot];
    const enc_payload = message[first_dot + 1 ..];
    if (enc_header.len == 0 or enc_payload.len == 0 or enc_sig.len == 0) return error.Malformed;

    // Decode + verify the signature first (over the raw message bytes).
    const sig_bytes = b64urlDecodeAlloc(alloc, enc_sig) catch return error.Malformed;
    if (sig_bytes.len != Ed25519.Signature.encoded_length) return error.BadSignature;
    var sig_arr: [Ed25519.Signature.encoded_length]u8 = undefined;
    @memcpy(&sig_arr, sig_bytes);
    const sig = Ed25519.Signature.fromBytes(sig_arr);
    sig.verify(message, public_key) catch return error.BadSignature;

    // Decode + validate the header.
    const header_json = b64urlDecodeAlloc(alloc, enc_header) catch return error.Malformed;
    const header = std.json.parseFromSlice(std.json.Value, alloc, header_json, .{}) catch
        return error.InvalidHeader;
    const htyp = jsonStr(header.value, "typ") orelse return error.InvalidHeader;
    const halg = jsonStr(header.value, "alg") orelse return error.InvalidHeader;
    if (!std.mem.eql(u8, htyp, "JWT") or !std.mem.eql(u8, halg, "EdDSA")) return error.InvalidHeader;
    const kid = jsonStr(header.value, "kid") orelse return error.InvalidKeyId;

    // Decode + validate claims.
    const payload_json = b64urlDecodeAlloc(alloc, enc_payload) catch return error.Malformed;
    const payload = std.json.parseFromSlice(std.json.Value, alloc, payload_json, .{}) catch
        return error.InvalidClaims;
    const ttype = jsonStr(payload.value, "token_type") orelse return error.InvalidClaims;
    if (TokenType.parse(ttype) != expected_type) return error.TokenTypeMismatch;
    const iss = jsonStr(payload.value, "iss") orelse return error.InvalidClaims;
    if (!std.mem.eql(u8, iss, issuer)) return error.InvalidIssuer;
    const aud = jsonStr(payload.value, "aud") orelse return error.InvalidClaims;
    if (!std.mem.eql(u8, aud, jwt_audience)) return error.InvalidAudience;
    const exp = jsonInt(payload.value, "exp") orelse return error.InvalidClaims;
    if (check_exp and exp < now) return error.Expired;
    const username = jsonStr(payload.value, "username") orelse return error.InvalidClaims;
    const iat = jsonInt(payload.value, "iat") orelse 0;

    return .{
        .username = username,
        .jwk_id = kid,
        .token_type = ttype,
        .iss = iss,
        .aud = aud,
        .exp = exp,
        .iat = iat,
    };
}

fn jsonStr(v: std.json.Value, key: []const u8) ?[]const u8 {
    return switch (v) {
        .object => |o| switch (o.get(key) orelse return null) {
            .string => |s| s,
            else => null,
        },
        else => null,
    };
}

fn jsonInt(v: std.json.Value, key: []const u8) ?i64 {
    return switch (v) {
        .object => |o| switch (o.get(key) orelse return null) {
            .integer => |i| i,
            .float => |f| jv.floatToInt(f),
            else => null,
        },
        else => null,
    };
}

// --- User model ---

pub const User = struct {
    username: []const u8,
    /// For local users: 64-char pbkdf2 hex. For the API user: the api key.
    password: []const u8 = "",
    salt: []const u8 = "", // hex of 32-byte salt
    source: []const u8 = "moonraker",
    created_on: f64 = 0,
    /// 64-char hex of the 32-byte Ed25519 seed, or empty when logged out.
    jwt_secret: []const u8 = "",
    jwk_id: []const u8 = "",

    /// Duplicate the *value* fields with `alloc`, leaving `username` borrowing
    /// the caller-supplied owned key (the hashmap key owns the username string).
    fn dupeValues(self: *const User, alloc: std.mem.Allocator, owned_key: []const u8) !User {
        var owned: User = .{ .username = owned_key, .source = "", .created_on = self.created_on };
        errdefer owned.freeValues(alloc);
        inline for (.{ "password", "salt", "source", "jwt_secret", "jwk_id" }) |field| {
            @field(owned, field) = try alloc.dupe(u8, @field(self, field));
        }
        return owned;
    }

    /// Free only the value fields. The username (== hashmap key) is owned and
    /// freed by the map, never here.
    ///
    /// Secret-bearing fields (the pbkdf2/api-key digest in `password`, its
    /// `salt`, and the Ed25519 `jwt_secret` seed) are wiped before release so
    /// the material does not linger in freed heap — this also makes account
    /// deletion a true erasure of the secret, not just a logical unlink.
    fn freeValues(self: *User, alloc: std.mem.Allocator) void {
        std.crypto.secureZero(u8, @constCast(self.password));
        std.crypto.secureZero(u8, @constCast(self.salt));
        std.crypto.secureZero(u8, @constCast(self.jwt_secret));
        alloc.free(self.password);
        alloc.free(self.salt);
        alloc.free(self.source);
        alloc.free(self.jwt_secret);
        alloc.free(self.jwk_id);
    }

    /// DB representation (object). Mirrors the UserInfo columns persisted by
    /// authorization.py (username/password/created_on/salt/source/jwt_secret/jwk_id).
    fn toDbValue(self: *const User, alloc: std.mem.Allocator) !std.json.Value {
        var obj: std.json.ObjectMap = .empty;
        try obj.put(alloc, "username", .{ .string = self.username });
        try obj.put(alloc, "password", .{ .string = self.password });
        try obj.put(alloc, "created_on", .{ .float = self.created_on });
        try obj.put(alloc, "salt", .{ .string = self.salt });
        try obj.put(alloc, "source", .{ .string = self.source });
        if (self.jwt_secret.len > 0) {
            try obj.put(alloc, "jwt_secret", .{ .string = self.jwt_secret });
        } else {
            try obj.put(alloc, "jwt_secret", .null);
        }
        if (self.jwk_id.len > 0) {
            try obj.put(alloc, "jwk_id", .{ .string = self.jwk_id });
        } else {
            try obj.put(alloc, "jwk_id", .null);
        }
        return .{ .object = obj };
    }

    /// Build a User from a DB row. `owned_key` is the hashmap-owned username
    /// string (borrowed as `username`); value fields are duped with `alloc`.
    fn fromDbValue(alloc: std.mem.Allocator, owned_key: []const u8, obj: std.json.ObjectMap) !User {
        const password = obj.get("password") orelse return error.BackendError;
        if (password != .string) return error.BackendError;
        inline for (.{ "username", "password", "salt", "source", "jwt_secret", "jwk_id" }) |field| {
            if (obj.get(field)) |value| {
                if (value != .string and !(value == .null and (std.mem.eql(u8, field, "salt") or std.mem.eql(u8, field, "jwt_secret") or std.mem.eql(u8, field, "jwk_id")))) return error.BackendError;
            }
        }
        if (obj.get("username")) |name| if (!std.mem.eql(u8, name.string, owned_key)) return error.BackendError;
        if (obj.get("created_on")) |created| switch (created) {
            .integer => {},
            .float => |n| if (!std.math.isFinite(n)) return error.BackendError,
            else => return error.BackendError,
        };
        const sfield = struct {
            fn f(o: std.json.ObjectMap, k: []const u8) []const u8 {
                const v = o.get(k) orelse return "";
                return switch (v) {
                    .string => |s| s,
                    else => "",
                };
            }
        }.f;
        const ffield = struct {
            fn f(o: std.json.ObjectMap, k: []const u8) f64 {
                const v = o.get(k) orelse return 0;
                return switch (v) {
                    .float => |x| x,
                    .integer => |i| @floatFromInt(i),
                    else => 0,
                };
            }
        }.f;
        const tmpl = User{
            .username = owned_key,
            .password = sfield(obj, "password"),
            .salt = sfield(obj, "salt"),
            .source = blk: {
                const s = sfield(obj, "source");
                break :blk if (s.len == 0) "moonraker" else s;
            },
            .created_on = ffield(obj, "created_on"),
            .jwt_secret = sfield(obj, "jwt_secret"),
            .jwk_id = sfield(obj, "jwk_id"),
        };
        return tmpl.dupeValues(alloc, owned_key);
    }
};

// --- Trusted clients config ---

pub const TrustedConfig = struct {
    /// Exact IPs (v4/v6) that are trusted. Defaults to loopback v4,
    /// matching Moonraker's `trusted_clients` default and the value
    /// `buildConfigDefaults` reports in `server.config`; a configured
    /// `[authorization] trusted_clients` replaces this table wholesale.
    ips: []const IpAddress = &.{.{ .ip4 = .loopback(1) }},
    /// CIDR ranges: (network address, prefix bits).
    ranges: []const Cidr = &.{},

    pub const Cidr = struct {
        addr: IpAddress,
        prefix: u8,
    };

    pub fn isTrusted(self: *const TrustedConfig, ip: IpAddress) bool {
        for (self.ips) |t| {
            if (addrEql(t, ip)) return true;
        }
        for (self.ranges) |r| {
            if (cidrContains(r, ip)) return true;
        }
        return false;
    }
};

/// Raw address bytes (4 for v4, 16 for v6) copied into a fixed buffer plus the
/// active length. Returned by value (no dangling pointers).
const AddrBytes = struct {
    buf: [16]u8 = undefined,
    len: u8,

    fn bytes(self: *const AddrBytes) []const u8 {
        return self.buf[0..self.len];
    }
    fn v4(self: *const AddrBytes) bool {
        return self.len == 4;
    }
};

fn addrBytes(ip: IpAddress) AddrBytes {
    var ab = AddrBytes{ .len = 0 };
    switch (ip) {
        .ip4 => |a| {
            @memcpy(ab.buf[0..4], &a.bytes);
            ab.len = 4;
        },
        .ip6 => |a| {
            // A v4-mapped IPv6 address (::ffff:127.0.0.1) is the same host
            // as its IPv4 form. Canonicalize it so trusted-client matching
            // cannot be bypassed (or spuriously denied) by spelling the
            // same peer in the other family: the default loopback trust
            // must match a dual-stack socket peer either way, and a
            // v4-mapped spelling of an untrusted address must not slip
            // past an IPv4 CIDR deny. Non-mapped IPv6 keeps 16 bytes.
            if (std.Io.net.Ip4Address.fromIp6(a)) |v4| {
                @memcpy(ab.buf[0..4], &v4.bytes);
                ab.len = 4;
            } else {
                @memcpy(ab.buf[0..16], &a.bytes);
                ab.len = 16;
            }
        },
    }
    return ab;
}

fn addrEql(a: IpAddress, b: IpAddress) bool {
    const ba = addrBytes(a);
    const bb = addrBytes(b);
    if (ba.len != bb.len) return false;
    return std.mem.eql(u8, ba.bytes(), bb.bytes());
}

fn cidrContains(cidr: TrustedConfig.Cidr, ip: IpAddress) bool {
    const net = addrBytes(cidr.addr);
    const addr = addrBytes(ip);
    if (net.len != addr.len) return false;
    const total_bits: u16 = @as(u16, net.len) * 8;
    if (cidr.prefix > total_bits) return false;
    const nb = net.bytes();
    const ib = addr.bytes();
    var bits = cidr.prefix;
    var i: usize = 0;
    while (bits >= 8) : (bits -= 8) {
        if (nb[i] != ib[i]) return false;
        i += 1;
    }
    if (bits > 0) {
        const shift: u3 = @intCast(8 - bits);
        const mask: u8 = (~@as(u8, 0)) << shift;
        if ((nb[i] & mask) != (ib[i] & mask)) return false;
    }
    return true;
}

/// Parse a trusted_clients entry. Returns a single IP, a CIDR range, or error
/// or a hostname resolved by the transport before entering Core.
pub const TrustedEntry = union(enum) {
    ip: IpAddress,
    cidr: TrustedConfig.Cidr,
    domain: void,
};

/// A CIDR with a prefix longer than the address or with host bits set
/// (`192.168.1.5/24`) is `error.InvalidEntry`, as Python `ip_network` rejects it.
pub fn parseTrustedEntry(val: []const u8) !TrustedEntry {
    if (std.mem.findScalar(u8, val, '/')) |slash| {
        const addr_s = val[0..slash];
        const prefix = std.fmt.parseInt(u8, val[slash + 1 ..], 10) catch return error.InvalidEntry;
        const addr = parseIp(addr_s) catch return error.InvalidEntry;
        const ab = addrBytes(addr);
        if (prefix > @as(u16, ab.len) * 8) return error.InvalidEntry;
        for (ab.bytes(), 0..) |b, i| {
            const kept = @min(8, prefix -| i * 8);
            const host_mask: u8 = if (kept == 8) 0 else @as(u8, 0xff) >> @intCast(kept);
            if (b & host_mask != 0) return error.InvalidEntry;
        }
        return .{ .cidr = .{ .addr = addr, .prefix = prefix } };
    }
    if (parseIp(val)) |addr| {
        return .{ .ip = addr };
    } else |_| {}
    std.Io.net.HostName.validate(val) catch return error.InvalidEntry;
    if (std.mem.findNone(u8, val, "0123456789.") == null) return error.InvalidEntry;
    return .{ .domain = {} };
}

// Only allocated when hostname trust is configured. Never wait on the
// system resolver under the auth mutex or Core. The bounded subprocess
// runner supplies cancellation and reaping for NSS providers.
const Domains = struct {
    names: std.ArrayList([]const u8) = .empty,
    lookup: *const fn (std.Io, IpAddress, []u8) anyerror![]const u8 = reverseName,
    cache: [32]Entry = @splat(.{}),
    next: usize = 0,
    active: usize = 0,
    const Entry = struct {
        ip: IpAddress = undefined,
        expires: i64 = 0,
        allowed: bool = false,
    };
    fn destroy(self: *Domains, a: std.mem.Allocator) void {
        for (self.names.items) |name| a.free(name);
        self.names.deinit(a);
        a.destroy(self);
    }
    fn cached(self: *const Domains, ip: IpAddress, now: i64) ?bool {
        for (&self.cache) |*e| if (e.expires > now and addrEql(ip, e.ip)) return e.allowed;
        return null;
    }
};

fn reverseName(io: std.Io, ip: IpAddress, buf: []u8) ![]const u8 {
    var text: [80]u8 = undefined;
    const addr = try std.mem.print(&text, "{f}", .{ip});
    const host = if (ip == .ip4) addr[0 .. addr.len - 2] else addr[1 .. addr.len - 3];
    const a = std.heap.smp_allocator;
    const res = try @import("../util/process.zig").run(a, io, .{ .argv = &.{ "getent", "hosts", host }, .stdout_limit = .limited(4096), .stderr_limit = .limited(512), .timeout = .{ .deadline = .fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(5) }) } });
    defer a.free(res.stdout);
    defer a.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) return error.UnknownHost;
    var tokens = std.mem.tokenizeAny(u8, res.stdout, " \t\r\n");
    const resolved = try parseIp(tokens.next() orelse return error.UnknownHost);
    if (!addrEql(ip, resolved)) return error.UnknownHost;
    return std.mem.print(buf, "{s}", .{tokens.next() orelse return error.UnknownHost});
}

// --- Oneshot tokens ---

const OneshotToken = struct {
    token: [32]u8,
    ip: IpAddress,
    username: []const u8, // owned
    expires_at: i64,
};

// --- Context ---

pub const AuthCtx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    store: DataStore,
    /// Issuer string ("http://<hostname>:<port>"). Owned externally.
    issuer: []const u8,
    /// In-memory user table, keyed by username (owned strings).
    users: std.StringHashMapUnmanaged(User) = .{},
    /// The current API key (also stored as the API user's password).
    api_key: [32]u8 = undefined,
    enable_api_key: bool = true,
    force_logins: bool = false,
    /// `[authorization] default_source`: source assumed when a login
    /// omits `source`, and reported by /access/info. `default_source_owned`
    /// is true once setDefaultSource has duped a config value (so deinit
    /// frees it; the default literal is not).
    default_source: []const u8 = "moonraker",
    default_source_owned: bool = false,
    login_timeout_days: i64 = default_login_timeout_days,
    trusted: TrustedConfig = .{},
    /// True when `trusted.ips` / `trusted.ranges` were allocated by
    /// `setTrustedClients` and must be freed in `deinit`.
    trusted_owned: bool = false,
    domains: ?*Domains = null,
    oneshot: std.ArrayList(OneshotToken) = .empty,
    /// Recent `api_key` rotations keyed by client Idempotency-Key (gpa-owned
    /// key + minted key). Bounded FIFO; see `max_api_key_replays`.
    api_key_replays: std.ArrayList(struct { key: []const u8, minted: [32]u8 }) = .empty,
    /// Recent account creations keyed by client Idempotency-Key (gpa-owned
    /// key + username). Bounded FIFO; see `max_user_create_replays`.
    user_create_replays: std.ArrayList(struct { key: []const u8, username: []const u8 }) = .empty,
    /// Guards `users`, `api_key` and `oneshot` after startup: connection tasks
    /// authenticate outside Core while access.* handlers mutate under Core.
    /// Leaf lock: never acquire Core or another lock while holding it.
    mutex: std.Io.Mutex = .init,
    /// Failed-login timestamps per username (and per remote IP when present),
    /// in memory only. Bounds online password guessing against /access/login
    /// without a persistent lockout an attacker could use to deny service
    /// (entries expire with the window).
    login_failures: std.StringHashMapUnmanaged(std.ArrayList(i64)) = .{},
    /// Total failed-login entries retained across usernames/IPs (bounded).
    login_failure_count: usize = 0,
    /// Called after persisted logout/deletion, with `mutex` released.
    on_user_logout: ?*const fn (*anyopaque, []const u8) void = null,
    on_user_logout_ctx: ?*anyopaque = null,

    pub fn init(alloc: std.mem.Allocator, io: std.Io, store: DataStore, issuer: []const u8) !AuthCtx {
        var ctx = AuthCtx{
            .gpa = alloc,
            .io = io,
            .store = store,
            .issuer = issuer,
        };
        // Generate a fresh api key by default (uuid4().hex equivalent: 32 hex).
        var raw: [16]u8 = undefined;
        try io.randomSecure(&raw);
        ctx.api_key = std.fmt.bytesToHex(raw, .lower);
        errdefer ctx.deinit();
        try ctx.loadFromStore();
        try ctx.ensureApiUser();
        return ctx;
    }

    pub fn deinit(self: *AuthCtx) void {
        var it = self.users.iterator();
        while (it.next()) |e| {
            e.value_ptr.freeValues(self.gpa);
            self.gpa.free(e.key_ptr.*);
        }
        self.users.deinit(self.gpa);
        for (self.oneshot.items) |*t| {
            std.crypto.secureZero(u8, &t.token);
            self.gpa.free(t.username);
        }
        self.oneshot.deinit(self.gpa);
        for (self.api_key_replays.items) |*r| {
            std.crypto.secureZero(u8, &r.minted);
            self.gpa.free(r.key);
        }
        self.api_key_replays.deinit(self.gpa);
        for (self.user_create_replays.items) |*r| {
            self.gpa.free(r.key);
            self.gpa.free(r.username);
        }
        self.user_create_replays.deinit(self.gpa);
        var fail_it = self.login_failures.iterator();
        while (fail_it.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            var list = entry.value_ptr.*;
            list.deinit(self.gpa);
        }
        self.login_failures.deinit(self.gpa);
        if (self.domains) |d| d.destroy(self.gpa);
        if (self.trusted_owned) {
            self.gpa.free(self.trusted.ips);
            self.gpa.free(self.trusted.ranges);
        }
        if (self.default_source_owned) self.gpa.free(self.default_source);
        std.crypto.secureZero(u8, &self.api_key);
    }

    /// Set `default_source` from `[authorization] default_source`. The value
    /// is duped + owned; an empty present value is rejected rather than
    /// silently replacing the working default, like every other
    /// present-but-invalid security value in this section.
    pub fn setDefaultSource(self: *AuthCtx, source: []const u8) !void {
        if (source.len == 0) return error.InvalidValue;
        const dup = try self.gpa.dupe(u8, source);
        if (self.default_source_owned) self.gpa.free(self.default_source);
        self.default_source = dup;
        self.default_source_owned = true;
    }

    /// Prime the cache from an off-Core transport task. At most four
    /// simultaneous lookups, including negative responses. Configuration
    /// is immutable between startup and teardown.
    pub fn resolvePeer(self: *AuthCtx, raw: ?[]const u8) void {
        const d = self.domains orelse return;
        const ip = parseIp(raw orelse return) catch return;
        if (self.trusted.isTrusted(ip)) return;
        self.mutex.lockUncancelable(self.io);
        if (d.active >= 4 or d.cached(ip, std.Io.Clock.awake.now(self.io).toSeconds()) != null) {
            self.mutex.unlock(self.io);
            return;
        }
        d.active += 1;
        self.mutex.unlock(self.io);
        var buf: [256]u8 = undefined;
        const fqdn = d.lookup(self.io, ip, &buf) catch "";
        var match = false;
        for (d.names.items) |name| if (std.ascii.eqlIgnoreCase(name, std.mem.trimEnd(u8, fqdn, "."))) {
            match = true;
            break;
        };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        d.active -= 1;
        const now = std.Io.Clock.awake.now(self.io).toSeconds();
        if (d.cached(ip, now) != null) return;
        d.cache[d.next] = .{ .ip = ip, .allowed = match, .expires = now + @as(i64, if (match) 84000 else 30) };
        d.next = (d.next + 1) % d.cache.len;
    }

    /// Caller holds the auth mutex. Cache misses always fail closed.
    fn trustedPeer(self: *AuthCtx, ip: IpAddress) bool {
        if (self.trusted.isTrusted(ip)) return true;
        const d = self.domains orelse return false;
        return d.cached(ip, std.Io.Clock.awake.now(self.io).toSeconds()) orelse false;
    }

    /// Startup only. Replace the complete table after validating entries.
    pub fn setTrustedClients(self: *AuthCtx, raw: []const u8) !void {
        var domains: ?*Domains = null;
        errdefer if (domains) |d| d.destroy(self.gpa);
        var ips: std.ArrayList(IpAddress) = .empty;
        errdefer ips.deinit(self.gpa);
        var ranges: std.ArrayList(TrustedConfig.Cidr) = .empty;
        errdefer ranges.deinit(self.gpa);
        var saw_entry = false;
        var saw_accepted = false;
        var it = std.mem.tokenizeAny(u8, raw, " \t\r\n,");
        while (it.next()) |entry| {
            saw_entry = true;
            const parsed = parseTrustedEntry(entry) catch {
                std.log.warn("[authorization]: invalid trusted_clients entry '{s}' skipped", .{entry});
                continue;
            };
            switch (parsed) {
                .ip => |ip| {
                    saw_accepted = true;
                    try ips.append(self.gpa, ip);
                },
                .cidr => |cidr| {
                    saw_accepted = true;
                    try ranges.append(self.gpa, cidr);
                },
                .domain => {
                    if (domains == null) {
                        domains = try self.gpa.create(Domains);
                        domains.?.* = .{};
                    }
                    const d = domains.?;
                    if (d.names.items.len >= 64) return error.InvalidEntry;
                    try d.names.ensureUnusedCapacity(self.gpa, 1);
                    d.names.appendAssumeCapacity(try self.gpa.dupe(u8, std.mem.trimEnd(u8, entry, ".")));
                    saw_accepted = true;
                },
            }
        }
        if (saw_entry and !saw_accepted) {
            std.log.warn("[authorization]: trusted_clients has no usable entry; keeping previous table", .{});
            return error.InvalidEntry;
        }
        const ip_slice = try ips.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(ip_slice);
        const range_slice = try ranges.toOwnedSlice(self.gpa);
        if (self.domains) |d| d.destroy(self.gpa);
        if (self.trusted_owned) {
            self.gpa.free(self.trusted.ips);
            self.gpa.free(self.trusted.ranges);
        }
        self.trusted = .{ .ips = ip_slice, .ranges = range_slice };
        self.domains = domains;
        self.trusted_owned = true;
    }

    fn loadFromStore(self: *AuthCtx) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const ns_data = self.store.getNamespace(a, user_namespace) catch |err| switch (err) {
            error.NamespaceNotFound => return,
            else => return err,
        };
        if (ns_data != .object) return error.BackendError;
        var warned_over_cap = false;
        var it = ns_data.object.iterator();
        while (it.next()) |e| {
            const username = e.key_ptr.*;
            validateStoredUsername(username) catch return error.BackendError;
            if (e.value_ptr.* != .object) return error.BackendError;
            // Past the cap, skip regular rows (freeing their dupes below) but
            // keep scanning so the persisted API key is still adopted
            // wherever its row lands in hash order.
            const at_cap = self.users.count() >= max_users and !std.mem.eql(u8, username, api_user);
            const key_owned = try self.gpa.dupe(u8, username);
            errdefer self.gpa.free(key_owned);
            var u = try User.fromDbValue(self.gpa, key_owned, e.value_ptr.object);
            errdefer u.freeValues(self.gpa);
            if (at_cap) {
                if (!warned_over_cap) {
                    std.log.warn("[authorization]: stored users exceed max_users ({d}); extra accounts not loaded", .{max_users});
                    warned_over_cap = true;
                }
                u.freeValues(self.gpa);
                self.gpa.free(key_owned);
                continue;
            }
            // Adopt the persisted api key if the API user already exists.
            if (std.mem.eql(u8, username, api_user)) {
                if (u.password.len != self.api_key.len) return error.BackendError;
                @memcpy(&self.api_key, u.password);
            }
            try self.users.put(self.gpa, key_owned, u);
        }
    }

    fn ensureApiUser(self: *AuthCtx) !void {
        if (self.users.getPtr(api_user) != null) return;
        const u = User{
            .username = api_user,
            .password = &self.api_key,
            .created_on = nowSeconds(self.io),
        };
        try self.putUser(u);
    }

    /// Allocate and persist the complete replacement before changing live credentials.
    fn putUser(self: *AuthCtx, template: User) !void {
        try validateUsername(template.username);
        const key = try self.gpa.dupe(u8, template.username);
        errdefer self.gpa.free(key);
        var owned = try template.dupeValues(self.gpa, key);
        errdefer owned.freeValues(self.gpa);
        if (!self.users.contains(key)) try self.users.ensureUnusedCapacity(self.gpa, 1);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        try self.store.insertItem(a, user_namespace, key, try owned.toDbValue(a));
        const gop = self.users.getOrPutAssumeCapacity(key);
        if (gop.found_existing) {
            gop.value_ptr.freeValues(self.gpa);
            self.gpa.free(gop.key_ptr.*);
        }
        gop.key_ptr.* = key;
        gop.value_ptr.* = owned;
    }

    fn deleteUserFromStore(self: *AuthCtx, username: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        _ = try self.store.deleteItem(a, user_namespace, username);
    }

    /// Resolve the public key for a kid by searching users for a matching jwk_id.
    fn publicKeyForKid(self: *AuthCtx, kid: []const u8) ?Ed25519.PublicKey {
        var it = self.users.iterator();
        while (it.next()) |e| {
            const u = e.value_ptr;
            if (u.jwk_id.len == 0 or u.jwt_secret.len != 64) continue;
            if (!std.mem.eql(u8, u.jwk_id, kid)) continue;
            var seed: [32]u8 = undefined;
            _ = std.fmt.hexToBytes(&seed, u.jwt_secret) catch continue;
            const kp = Ed25519.KeyPair.generateDeterministic(seed) catch continue;
            return kp.public_key;
        }
        return null;
    }

    /// Prune expired oneshot tokens at `now`.
    fn pruneOneshot(self: *AuthCtx, now: i64) void {
        var i: usize = 0;
        while (i < self.oneshot.items.len) {
            if (self.oneshot.items[i].expires_at < now) {
                self.gpa.free(self.oneshot.items[i].username);
                _ = self.oneshot.swapRemove(i);
            } else {
                i += 1;
            }
        }
    }

    /// Create and store a oneshot token bound to `ip` and `username`. Caller
    /// holds `mutex`.
    fn createOneshot(self: *AuthCtx, ip: IpAddress, username: []const u8, now: i64) ![32]u8 {
        self.pruneOneshot(now);
        if (self.oneshot.items.len >= max_oneshot_tokens) return error.ServiceUnavailable;
        var raw: [20]u8 = undefined;
        try self.io.randomSecure(&raw);
        var entry = OneshotToken{
            .token = undefined,
            .ip = ip,
            .username = try self.gpa.dupe(u8, username),
            .expires_at = now + oneshot_timeout_s,
        };
        errdefer self.gpa.free(entry.username);
        _ = base32Encode(&entry.token, &raw);
        try self.oneshot.append(self.gpa, entry);
        return entry.token;
    }

    /// Consume a oneshot token (single-use). Returns the bound username duped
    /// into `alloc` when the token exists, is unexpired and the IP matches.
    /// Caller holds `mutex`.
    fn consumeOneshot(self: *AuthCtx, alloc: std.mem.Allocator, token: []const u8, ip: IpAddress, now: i64) ?[]const u8 {
        self.pruneOneshot(now);
        var i: usize = 0;
        while (i < self.oneshot.items.len) : (i += 1) {
            const t = &self.oneshot.items[i];
            if (constEql(32, token, &t.token)) {
                const matches = addrEql(t.ip, ip);
                const uname = t.username; // gpa-owned by the oneshot entry
                _ = self.oneshot.swapRemove(i);
                defer self.gpa.free(uname);
                if (!matches) return null;
                return alloc.dupe(u8, uname) catch null;
            }
        }
        return null;
    }
};

fn nowSeconds(io: std.Io) f64 {
    return clock.wallSeconds(io);
}

fn nowSecondsInt(io: std.Io) i64 {
    return clock.wallSecondsInt(io);
}

// --- Login / user creation core ---

/// Failed-login throttle: once this many failures land inside the window,
/// further attempts for that username/IP are refused until the oldest ages
/// out. Generous enough for a human mistyping a password, far below an
/// online-guessing rate.
pub const max_login_failures: usize = 10;
pub const login_failure_window_s: i64 = 300;
/// Hard bound on retained failed-login entries (usernames * window), so the
/// map cannot grow without bound under credential stuffing.
pub const max_login_failure_entries: usize = 4096;

/// Failure key for `tag`+`src` ("u:<user>" / "i:<ip>", so a username cannot
/// collide with an IP). Null when the bounded buffer cannot hold it (such a
/// key just is not throttled). Caller holds `mutex`; `buf` must outlive use.
fn failureKey(tag: u8, src: []const u8, buf: []u8) ?[]const u8 {
    return std.mem.print(buf, "{c}:{s}", .{ tag, src }) catch null;
}

/// Prune failure timestamps older than the window; true when either bucket
/// has reached the cap. Caller holds `mutex`.
fn loginThrottled(c: *AuthCtx, username: []const u8, remote_ip: ?[]const u8, now: i64) bool {
    const cutoff = now -| login_failure_window_s;
    var throttled = false;
    for ([_]u8{ 'u', 'i' }) |tag| {
        const src: []const u8 = if (tag == 'u') username else (remote_ip orelse continue);
        var buf: [300]u8 = undefined;
        const key = failureKey(tag, src, &buf) orelse continue;
        const entry = c.login_failures.getPtr(key) orelse continue;
        var kept: usize = 0;
        for (entry.items) |ts| {
            if (ts > cutoff) {
                entry.items[kept] = ts;
                kept += 1;
            } else if (c.login_failure_count > 0) {
                c.login_failure_count -= 1;
            }
        }
        entry.shrinkRetainingCapacity(kept);
        if (kept == 0) {
            // Window expired: drop the bucket so its key + ArrayList
            // capacity are freed instead of retained until capacity eviction.
            dropFailureBucket(c, key);
        }
        if (kept >= max_login_failures) throttled = true;
    }
    return throttled;
}

/// True when the per-IP failure bucket alone has reached the cap (the
/// username bucket is meaningless for creation attempts, whose names are
/// attacker-chosen). Caller holds `mutex`.
fn ipThrottled(c: *AuthCtx, ip: []const u8, now: i64) bool {
    var buf: [300]u8 = undefined;
    const key = failureKey('i', ip, &buf) orelse return false;
    const entry = c.login_failures.getPtr(key) orelse return false;
    const cutoff = now -| login_failure_window_s;
    var kept: usize = 0;
    for (entry.items) |ts| {
        if (ts > cutoff) kept += 1;
    }
    return kept >= max_login_failures;
}

/// Drop one bucket entirely and settle the entry count. `key` must be the
/// map-owned key (from an iterator) or a probe equal to it; the owned key is
/// freed via the returned entry. Caller holds `mutex`.
fn dropFailureBucket(c: *AuthCtx, key: []const u8) void {
    const kv = c.login_failures.fetchRemove(key) orelse return;
    c.login_failure_count -|= kv.value.items.len;
    c.gpa.free(kv.key);
    var list = kv.value;
    list.deinit(c.gpa);
}

/// Record one failed login in both buckets. At capacity, shed the bucket
/// holding the oldest timestamp so the table stays bounded. Caller holds
/// `mutex`. Best-effort: OOM simply skips recording.
fn recordLoginFailure(c: *AuthCtx, username: []const u8, remote_ip: ?[]const u8, now: i64) void {
    // One operator-visible line per failed authentication, in Moonraker's
    // access-log spirit: attempted username and source IP, never a secret.
    // The WS JSON-RPC path has no access line at all, and the HTTP access
    // line carries no attempted username, so without this a brute-force run
    // is invisible in the journal except as generic 401s. Control bytes in
    // either field are escaped by the sink (`main.logFn`), so a crafted
    // username cannot forge a log line. Caller holds `mutex` (the log sink
    // takes only the stderr lock, never Core/auth state, so no deadlock).
    if (remote_ip) |ip| {
        std.log.warn("login failed for user '{s}' from {s}", .{ username, ip });
    } else {
        std.log.warn("login failed for user '{s}'", .{username});
    }
    _ = loginThrottled(c, username, remote_ip, now);
    for ([_]u8{ 'u', 'i' }) |tag| {
        const src: []const u8 = if (tag == 'u') username else (remote_ip orelse continue);
        var buf: [300]u8 = undefined;
        const probe = failureKey(tag, src, &buf) orelse continue;
        if (c.login_failure_count >= max_login_failure_entries and
            c.login_failures.getPtr(probe) == null)
        {
            var victim: ?[]const u8 = null;
            var victim_ts: i64 = std.math.maxInt(i64);
            var it = c.login_failures.iterator();
            while (it.next()) |entry| {
                var oldest: i64 = std.math.maxInt(i64);
                for (entry.value_ptr.items) |ts| oldest = @min(oldest, ts);
                // Break oldest-timestamp ties by key so eviction does not
                // depend on hash iteration order (seeded replay).
                if (oldest < victim_ts or
                    (oldest == victim_ts and victim != null and std.mem.order(u8, entry.key_ptr.*, victim.?) == .lt))
                {
                    victim_ts = oldest;
                    victim = entry.key_ptr.*;
                }
            }
            if (victim) |v| dropFailureBucket(c, v);
        }
        const key_owned = c.gpa.dupe(u8, probe) catch continue;
        errdefer c.gpa.free(key_owned);
        const gop = c.login_failures.getOrPut(c.gpa, key_owned) catch {
            c.gpa.free(key_owned);
            continue;
        };
        if (gop.found_existing) {
            c.gpa.free(key_owned);
        } else {
            gop.value_ptr.* = .empty;
        }
        // OOM is best-effort by design (see doc comment): log and stop
        // instead of silently losing the throttle record.
        gop.value_ptr.append(c.gpa, now) catch |err| {
            std.log.warn("login failure recording failed ({c}): {s}", .{ tag, @errorName(err) });
            return;
        };
        c.login_failure_count += 1;
    }
}

/// Clear a username's/IP's failure buckets after a successful login.
/// Caller holds `mutex`.
fn clearLoginFailures(c: *AuthCtx, username: []const u8, remote_ip: ?[]const u8) void {
    for ([_]u8{ 'u', 'i' }) |tag| {
        const src: []const u8 = if (tag == 'u') username else (remote_ip orelse continue);
        var buf: [300]u8 = undefined;
        const key = failureKey(tag, src, &buf) orelse continue;
        dropFailureBucket(c, key);
    }
}

/// Record one successful account creation under its Idempotency-Key.
/// Best-effort like the api_key ledger: on allocation failure the
/// creation still stands and a later replay falls back to UserExists.
/// Caller holds `mutex`.
fn recordUserCreateReplay(c: *AuthCtx, key: []const u8, username: []const u8) void {
    const owned_key = c.gpa.dupe(u8, key) catch return;
    errdefer c.gpa.free(owned_key);
    const owned_user = c.gpa.dupe(u8, username) catch return;
    errdefer c.gpa.free(owned_user);
    c.user_create_replays.append(c.gpa, .{ .key = owned_key, .username = owned_user }) catch return;
    if (c.user_create_replays.items.len > max_user_create_replays) {
        const excess = c.user_create_replays.items.len - max_user_create_replays;
        for (c.user_create_replays.items[0..excess]) |*old| {
            c.gpa.free(old.key);
            c.gpa.free(old.username);
        }
        std.mem.copyForwards(@TypeOf(c.user_create_replays.items[0]), c.user_create_replays.items[0..max_user_create_replays], c.user_create_replays.items[excess..]);
        c.user_create_replays.shrinkRetainingCapacity(max_user_create_replays);
    }
}
/// Shared login/create logic. Returns a JSON object
/// {username, token, source, refresh_token, action}.
fn loginOrCreate(
    c: *AuthCtx,
    params: std.json.Value,
    alloc: std.mem.Allocator,
    new_user: bool,
) anyerror!std.json.Value {
    const username = webreq.required([]const u8, params, "username") catch return error.InvalidParams;
    try validateUsername(username);
    const password = webreq.required([]const u8, params, "password") catch return error.InvalidParams;
    const source_in = (try webreq.optional([]const u8, params, "source")) orelse c.default_source;
    // Moonraker compares source.lower() (full Unicode, no truncation):
    // a 32-byte ASCII cut rejected U+212A KELVIN SIGN ("MOONRA\u212aER")
    // and could truncate an overlong token into "moonraker".
    const source = unicode_case.lower(alloc, source_in) catch return error.OutOfMemory;
    defer alloc.free(source);
    if (!std.mem.eql(u8, source, "moonraker")) return error.InvalidSource;
    if (isReservedUser(username)) return error.ReservedUser;
    // Transport injects the peer address as `_remote_ip` (remote_ip field).
    const remote_ip: ?[]const u8 = blk: {
        if (params != .object) break :blk null;
        const v = params.object.get("_remote_ip") orelse break :blk null;
        break :blk if (v == .string) v.string else null;
    };

    if (new_user) {
        // Account creation mints a full credential (and a PBKDF2 hash);
        // throttle it per IP (username bucket would be fresh per name)
        // so a caller who can reach creation at all — today only a
        // privileged principal — cannot mint accounts unboundedly, and
        // the per-IP bucket is shared with failed logins.
        if (remote_ip) |ip| {
            if (ipThrottled(c, ip, nowSecondsInt(c.io))) return error.TooManyAttempts;
        }
        // Lost-response retry of the same logical creation (transport-
        // injected `_idempotency_key`): the account already exists, so
        // re-verify the presented password against it and hand back
        // tokens instead of `UserExists` (which would strand a client
        // that never received the first response). The ledger binds the
        // key to the username the first attempt created; a key reused
        // for another name, or a wrong password, keeps `UserExists`.
        const idem = (webreq.optional([]const u8, params, @import("../jsonrpc.zig").idempotency_key_key) catch null) orelse "";
        if (c.users.getPtr(username)) |existing| {
            if (idem.len != 0) {
                var mine = false;
                for (c.user_create_replays.items) |r| {
                    if (std.mem.eql(u8, r.key, idem) and std.mem.eql(u8, r.username, username)) mine = true;
                }
                const now = nowSecondsInt(c.io);
                if (mine and !loginThrottled(c, username, remote_ip, now) and
                    std.mem.eql(u8, existing.source, source))
                {
                    var salt: [32]u8 = undefined;
                    const salt_bytes = std.fmt.hexToBytes(&salt, existing.salt) catch {
                        recordLoginFailure(c, username, remote_ip, now);
                        return error.UserExists;
                    };
                    const probe = hashPassword(password, salt_bytes);
                    if (constEql(64, &probe, existing.password)) {
                        clearLoginFailures(c, username, remote_ip);
                        return issueTokens(c, alloc, existing.*, true);
                    }
                    recordLoginFailure(c, username, remote_ip, now);
                }
            }
            return error.UserExists;
        }
        if (idem.len != 0) {
            for (c.user_create_replays.items) |r| {
                if (std.mem.eql(u8, r.key, idem) and !std.mem.eql(u8, r.username, username)) return error.UserExists;
            }
        }
        if (c.users.count() >= max_users) return error.ServiceUnavailable;
        var salt: [32]u8 = undefined;
        try c.io.randomSecure(&salt);
        const salt_hex = std.fmt.bytesToHex(salt, .lower);
        const hashed = hashPassword(password, &salt);
        const u = User{
            .username = username,
            .password = &hashed,
            .salt = &salt_hex,
            .source = "moonraker",
            .created_on = nowSeconds(c.io),
        };
        const created = try issueTokens(c, alloc, u, true);
        if (idem.len != 0) recordUserCreateReplay(c, idem, username);
        return created;
    } else {
        const now = nowSecondsInt(c.io);
        if (loginThrottled(c, username, remote_ip, now)) return error.TooManyAttempts;
        const u = c.users.getPtr(username);
        if (u == null) {
            // Unknown user: run one PBKDF2 against a fixed salt so the
            // response time matches the wrong-password path, then refuse
            // with the same error. Both enumeration signals (distinct
            // error, fast reject) are removed.
            var zero_salt: [32]u8 = undefined;
            @memset(&zero_salt, 0);
            const probe = hashPassword(password, &zero_salt);
            var zeros: [64]u8 = undefined;
            @memset(&zeros, '0');
            _ = constEql(64, &probe, &zeros);
            recordLoginFailure(c, username, remote_ip, now);
            return error.InvalidPassword;
        }
        if (!std.mem.eql(u8, u.?.source, source)) return error.Unauthorized;
        // Verify password.
        var salt: [32]u8 = undefined;
        const salt_bytes = std.fmt.hexToBytes(&salt, u.?.salt) catch {
            recordLoginFailure(c, username, remote_ip, now);
            return error.InvalidPassword;
        };
        const hashed = hashPassword(password, salt_bytes);
        if (!constEql(64, &hashed, u.?.password)) {
            recordLoginFailure(c, username, remote_ip, now);
            return error.InvalidPassword;
        }
        clearLoginFailures(c, username, remote_ip);
        return issueTokens(c, alloc, u.?.*, false);
    }
}

/// Ensure the user has an Ed25519 keypair (jwt_secret/jwk_id), generating one
/// on login if absent, then mint access + refresh tokens.
fn issueTokens(
    c: *AuthCtx,
    alloc: std.mem.Allocator,
    template: User,
    new_user: bool,
) anyerror!std.json.Value {
    var u = template;
    var seed: [32]u8 = undefined;
    var secret_hex: [64]u8 = undefined;
    var jwk_id_buf: [64]u8 = undefined;
    var persist = new_user;

    if (u.jwt_secret.len == 64) {
        _ = std.fmt.hexToBytes(&seed, u.jwt_secret) catch return error.Unauthorized;
        if (u.jwk_id.len == 0) {
            var rnd: [32]u8 = undefined;
            try c.io.randomSecure(&rnd);
            const new_kid = b64url.Encoder.encode(&jwk_id_buf, &rnd);
            u.jwk_id = new_kid;
            persist = true;
        }
    } else {
        try c.io.randomSecure(&seed);
        secret_hex = std.fmt.bytesToHex(seed, .lower);
        var rnd: [32]u8 = undefined;
        try c.io.randomSecure(&rnd);
        const new_kid = b64url.Encoder.encode(&jwk_id_buf, &rnd);
        u.jwt_secret = &secret_hex;
        u.jwk_id = new_kid;
        persist = true;
    }

    const now = nowSecondsInt(c.io);
    const token = try generateJwt(alloc, c.issuer, u.username, u.jwk_id, seed, .access, now, jwt_exp_seconds);
    const refresh = try generateJwt(alloc, c.issuer, u.username, u.jwk_id, seed, .refresh, now, c.login_timeout_days * 24 * 3600);

    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "username", .{ .string = try alloc.dupe(u8, u.username) });
    try obj.put(alloc, "token", .{ .string = token });
    try obj.put(alloc, "source", .{ .string = try alloc.dupe(u8, u.source) });
    try obj.put(alloc, "refresh_token", .{ .string = refresh });
    try obj.put(alloc, "action", .{ .string = if (new_user) "user_created" else "user_logged_in" });
    if (persist) try c.putUser(u);
    return .{ .object = obj };
}

// --- Handlers — opaque-ctx entry points (registry signature) ---

fn ctxOf(ptr: *anyopaque) *AuthCtx {
    return @ptrCast(@alignCast(ptr));
}

/// POST /access/login
pub fn handleLogin(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c = ctxOf(ctx);
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    return loginOrCreate(c, params, alloc, false);
}

/// POST /access/logout
pub fn handleLogout(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c = ctxOf(ctx);
    c.mutex.lockUncancelable(c.io);
    errdefer c.mutex.unlock(c.io);
    // Only the authenticated user can log out (Moonraker has no username param).
    const username = currentUser(params) orelse return error.NotFound;
    if (isReservedUser(username)) return error.Forbidden;
    const u = c.users.getPtr(username) orelse return error.NotFound;
    // Clear the keypair → invalidates outstanding JWTs.
    var tmpl = u.*;
    tmpl.jwt_secret = "";
    tmpl.jwk_id = "";
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "username", .{ .string = try alloc.dupe(u8, username) });
    try obj.put(alloc, "action", .{ .string = "user_logged_out" });
    try c.putUser(tmpl);
    c.mutex.unlock(c.io);
    if (c.on_user_logout) |notify| notify(c.on_user_logout_ctx.?, obj.get("username").?.string);
    return .{ .object = obj };
}

/// POST /access/refresh_jwt
pub fn handleRefreshJwt(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c = ctxOf(ctx);
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    const refresh_token = webreq.required([]const u8, params, "refresh_token") catch return error.InvalidParams;

    // Resolve kid → public key, verify the refresh token.
    const kid = jwtKid(alloc, refresh_token) orelse return error.Unauthorized;
    const pk = c.publicKeyForKid(kid) orelse return error.Unauthorized;
    const claims = decodeJwt(alloc, refresh_token, pk, .refresh, c.issuer, nowSecondsInt(c.io), true) catch
        return error.Unauthorized;

    const u = c.users.getPtr(claims.username) orelse return error.Unauthorized;
    if (u.jwt_secret.len != 64 or u.jwk_id.len == 0) return error.Unauthorized;

    var seed: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&seed, u.jwt_secret) catch return error.Unauthorized;
    const now = nowSecondsInt(c.io);
    const token = try generateJwt(alloc, c.issuer, claims.username, u.jwk_id, seed, .access, now, jwt_exp_seconds);

    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "username", .{ .string = try alloc.dupe(u8, claims.username) });
    try obj.put(alloc, "token", .{ .string = token });
    try obj.put(alloc, "source", .{ .string = try alloc.dupe(u8, u.source) });
    try obj.put(alloc, "action", .{ .string = "user_jwt_refresh" });
    return .{ .object = obj };
}

/// GET /access/info
pub fn handleInfo(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c = ctxOf(ctx);
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "default_source", .{ .string = try alloc.dupe(u8, c.default_source) });
    var sources: std.json.Array = .init(alloc);
    try sources.append(.{ .string = "moonraker" });
    try obj.put(alloc, "available_sources", .{ .array = sources });
    const login_req = c.force_logins and c.users.count() > 1;
    try obj.put(alloc, "login_required", .{ .bool = login_req });
    // trusted: bool, matching Moonraker's _handle_info_request.
    //   True if user is TRUSTED_USER sentinel
    //   bool result of _check_authorized_ip if an IP is present
    //   false otherwise (no user, no IP)
    const trusted: bool = blk: {
        if (currentUser(params)) |user| {
            if (std.mem.eql(u8, user, trusted_user)) break :blk true;
        }
        if (currentIp(params)) |ip| {
            break :blk c.trustedPeer(ip);
        }
        break :blk false;
    };
    try obj.put(alloc, "trusted", .{ .bool = trusted });
    return .{ .object = obj };
}

/// GET/POST/DELETE /access/user
pub fn handleUserGet(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c = ctxOf(ctx);
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    const username = currentUser(params);
    var obj: std.json.ObjectMap = .empty;
    if (username) |name| {
        const u = c.users.getPtr(name);
        if (u) |info| {
            try obj.put(alloc, "username", .{ .string = try alloc.dupe(u8, info.username) });
            try obj.put(alloc, "source", .{ .string = try alloc.dupe(u8, info.source) });
            try obj.put(alloc, "created_on", .{ .float = info.created_on });
            return .{ .object = obj };
        }
        // _TRUSTED_USER_ sentinel: not in the users table but authenticated
        // via trusted IP. Return the sentinel with minimal info matching
        // Moonraker's behavior for trusted unauthenticated connections.
        if (std.mem.eql(u8, name, trusted_user)) {
            try obj.put(alloc, "username", .{ .string = trusted_user });
            try obj.put(alloc, "source", .{ .string = "moonraker" });
            try obj.put(alloc, "created_on", .{ .float = nowSeconds(c.io) });
            return .{ .object = obj };
        }
    }
    try obj.put(alloc, "username", .null);
    try obj.put(alloc, "source", .null);
    try obj.put(alloc, "created_on", .null);
    return .{ .object = obj };
}

pub fn handleUserPost(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c = ctxOf(ctx);
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    // Creating an account is privileged: only the reserved principals may
    // mint new users. A logged-in regular user must not create accounts
    // (horizontal escalation to other identities). An absent identity is
    // an internal caller (see handleUserDelete); network callers always
    // carry the identity the transport authenticated.
    if (currentUser(params)) |cur| {
        if (!isPrivilegedUser(cur)) return error.Forbidden;
    }
    return loginOrCreate(c, params, alloc, true);
}

pub fn handleUserDelete(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c = ctxOf(ctx);
    c.mutex.lockUncancelable(c.io);
    errdefer c.mutex.unlock(c.io);
    const username = webreq.required([]const u8, params, "username") catch return error.InvalidParams;
    // Only the reserved principals may delete another account; a regular
    // user must not delete anyone (not even themselves — Moonraker has no
    // self-delete route). An absent identity is an internal caller: the
    // transports guarantee authentication before dispatch, so network
    // callers always carry one.
    if (currentUser(params)) |cur| {
        if (!isPrivilegedUser(cur)) return error.Forbidden;
        if (std.mem.eql(u8, cur, username)) return error.Forbidden;
    }
    if (isReservedUser(username)) return error.Forbidden;
    const entry = c.users.getEntry(username) orelse return error.NotFound;
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "username", .{ .string = try alloc.dupe(u8, username) });
    try obj.put(alloc, "action", .{ .string = "user_deleted" });
    try c.deleteUserFromStore(username);
    const key = entry.key_ptr.*;
    entry.value_ptr.freeValues(c.gpa);
    _ = c.users.remove(username);
    c.gpa.free(key);
    c.mutex.unlock(c.io);
    if (c.on_user_logout) |notify| notify(c.on_user_logout_ctx.?, obj.get("username").?.string);
    return .{ .object = obj };
}

/// GET /access/users/list
pub fn handleUsersList(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c = ctxOf(ctx);
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    // Enumerating accounts is privileged, like create/delete/api_key:
    // a regular user must not learn other users' usernames. An absent
    // identity is an internal caller (see handleUserPost).
    if (currentUser(params)) |cur| {
        if (!isPrivilegedUser(cur)) return error.Forbidden;
    }
    var arr: std.json.Array = .init(alloc);
    // Sorted usernames: StringHashMap iteration is hash order, so an
    // unsorted walk makes response bytes depend on insertion history (DST).
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);
    {
        var kit = c.users.keyIterator();
        while (kit.next()) |k| try names.append(alloc, k.*);
    }
    sort_strings.sort(names.items);
    for (names.items) |name| {
        const u = c.users.getPtr(name).?;
        if (std.mem.eql(u8, u.username, api_user)) continue;
        var uobj: std.json.ObjectMap = .empty;
        try uobj.put(alloc, "username", .{ .string = try alloc.dupe(u8, u.username) });
        try uobj.put(alloc, "source", .{ .string = try alloc.dupe(u8, u.source) });
        try uobj.put(alloc, "created_on", .{ .float = u.created_on });
        try arr.append(.{ .object = uobj });
    }
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "users", .{ .array = arr });
    return .{ .object = obj };
}

/// POST /access/user/password
pub fn handlePasswordReset(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c = ctxOf(ctx);
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    const password = webreq.required([]const u8, params, "password") catch return error.InvalidParams;
    const new_password = webreq.required([]const u8, params, "new_password") catch return error.InvalidParams;
    const username = currentUser(params) orelse return error.NotFound;
    if (isReservedUser(username)) return error.Forbidden;
    const u = c.users.getPtr(username) orelse return error.NotFound;

    var salt: [32]u8 = undefined;
    const salt_bytes = std.fmt.hexToBytes(&salt, u.salt) catch return error.InvalidParams;
    const cur_hash = hashPassword(password, salt_bytes);
    if (!constEql(64, &cur_hash, u.password)) return error.Forbidden;

    const new_hash = hashPassword(new_password, salt_bytes);
    var tmpl = u.*;
    tmpl.password = &new_hash;
    var obj: std.json.ObjectMap = .empty;
    try obj.put(alloc, "username", .{ .string = try alloc.dupe(u8, username) });
    try obj.put(alloc, "action", .{ .string = "user_password_reset" });
    try c.putUser(tmpl);
    return .{ .object = obj };
}

/// GET /access/api_key  → returns the current api key string.
pub fn handleGetApiKey(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c = ctxOf(ctx);
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    // The API key is the shared credential for the reserved principal;
    // only that principal (or the trusted-IP identity) may read it. A
    // regular user's JWT must not disclose or rotate it.
    if (currentUser(params)) |cur| {
        if (!isPrivilegedUser(cur)) return error.Forbidden;
    }
    return .{ .string = try alloc.dupe(u8, &c.api_key) };
}

/// POST /access/api_key → regenerate and return the new api key.
pub fn handlePostApiKey(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c = ctxOf(ctx);
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    if (currentUser(params)) |cur| {
        if (!isPrivilegedUser(cur)) return error.Forbidden;
    }
    // Lost-response retry of the same logical rotation (transport-injected
    // `_idempotency_key`): return the key minted by the first attempt
    // instead of rotating again, which would invalidate the returned key.
    // A later rotation under a different key supersedes the ledger entry.
    const idem = webreq.optional([]const u8, params, @import("../jsonrpc.zig").idempotency_key_key) catch null;
    if (idem) |k| if (c.api_key_replays.items.len > 0) {
        const last = c.api_key_replays.items[c.api_key_replays.items.len - 1];
        if (std.mem.eql(u8, last.key, k) and std.mem.eql(u8, &last.minted, &c.api_key)) {
            return .{ .string = try alloc.dupe(u8, &last.minted) };
        }
    };
    var raw: [16]u8 = undefined;
    try c.io.randomSecure(&raw);
    const new_key = std.fmt.bytesToHex(raw, .lower);
    const response = try alloc.dupe(u8, &new_key);
    errdefer alloc.free(response);
    // Update the API user's password.
    const u = c.users.getPtr(api_user) orelse return error.NotFound;
    var tmpl = u.*;
    tmpl.password = &new_key;
    try c.putUser(tmpl);
    c.api_key = new_key;
    if (idem) |k| {
        const owned = c.gpa.dupe(u8, k) catch return .{ .string = response };
        c.api_key_replays.append(c.gpa, .{ .key = owned, .minted = new_key }) catch {
            c.gpa.free(owned);
            return .{ .string = response };
        };
        if (c.api_key_replays.items.len > max_api_key_replays) {
            const excess = c.api_key_replays.items.len - max_api_key_replays;
            for (c.api_key_replays.items[0..excess]) |*old| {
                std.crypto.secureZero(u8, &old.minted);
                c.gpa.free(old.key);
            }
            std.mem.copyForwards(@TypeOf(c.api_key_replays.items[0]), c.api_key_replays.items[0..max_api_key_replays], c.api_key_replays.items[excess..]);
            c.api_key_replays.shrinkRetainingCapacity(max_api_key_replays);
        }
    }
    return .{ .string = response };
}

/// GET /access/oneshot_token → mint a single-use token bound to the caller IP.
/// The token authenticates its bearer as the minter's principal, so — like
/// the API key — only the reserved principals may mint one. A regular user
/// must not be able to mint a token bound to their own name and present it
/// where the reserved identity is required. Unlike the sibling admin
/// handlers, an absent identity is also rejected: a network caller always
/// carries one (the transports inject it after authentication), so only an
/// internal caller without user context reaches that branch, and it must
/// not silently gain the API-user identity.
pub fn handleOneshot(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    const c = ctxOf(ctx);
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    const ip = currentIp(params) orelse parseIp("127.0.0.1") catch unreachable;
    const username = currentUser(params) orelse return error.Forbidden;
    if (!isPrivilegedUser(username)) return error.Forbidden;
    const tok = try c.createOneshot(ip, username, nowSecondsInt(c.io));
    return .{ .string = try alloc.dupe(u8, &tok) };
}

// ---------------------------------------------------------------------------
// Request-context injection helpers
//
// The HTTP/WS transport injects the resolved current user and remote IP into
// the params object under reserved keys before invoking the handler. These
// helpers extract them. Absent → null (e.g. unauthenticated GET /access/user).
// ---------------------------------------------------------------------------

pub const current_user_key = "_current_user";
pub const current_ip_key = "_remote_ip";

pub fn currentUser(params: std.json.Value) ?[]const u8 {
    return switch (params) {
        .object => |o| switch (o.get(current_user_key) orelse return null) {
            .string => |s| if (s.len == 0) null else s,
            else => null,
        },
        else => null,
    };
}

/// The reserved principals (`_API_KEY_USER_`, `_TRUSTED_USER_`) are the only
/// identities allowed to administer accounts and the global API key. A
/// logged-in regular user may only touch their own record (and, via
/// `handlePasswordReset`, their own password).
pub fn isPrivilegedUser(name: []const u8) bool {
    return std.mem.eql(u8, name, api_user) or std.mem.eql(u8, name, trusted_user);
}

fn currentIp(params: std.json.Value) ?IpAddress {
    const s = switch (params) {
        .object => |o| switch (o.get(current_ip_key) orelse return null) {
            .string => |str| str,
            else => return null,
        },
        else => return null,
    };
    return parseIp(s) catch null;
}

/// Extract the kid from a token's header without verifying the signature.
fn jwtKid(alloc: std.mem.Allocator, token: []const u8) ?[]const u8 {
    const first_dot = std.mem.findScalar(u8, token, '.') orelse return null;
    const enc_header = token[0..first_dot];
    const header_json = b64urlDecodeAlloc(alloc, enc_header) catch return null;
    const header = std.json.parseFromSlice(std.json.Value, alloc, header_json, .{}) catch return null;
    return jsonStr(header.value, "kid");
}

// --- authenticateRequest — backs the transport auth hook ---

pub const AuthOutcome = union(enum) {
    /// Authenticated as this username (static, or in the request allocator).
    user: []const u8,
    /// No credentials but the endpoint does not require auth.
    anonymous: void,
    /// Authentication required and not satisfied.
    unauthorized: void,
};

pub const RequestCreds = struct {
    /// "Authorization: Bearer <jwt>" / "X-Access-Token" / "?access_token=".
    jwt: ?[]const u8 = null,
    /// "?token=" oneshot token.
    oneshot: ?[]const u8 = null,
    /// "X-Api-Key" header.
    api_key: ?[]const u8 = null,
    /// Client IP used for trusted-client checks. When `use_xheaders` rewrites
    /// the peer, this is the forwarded client, not the socket.
    remote_ip: ?[]const u8 = null,
    /// Socket peer when it differs from `remote_ip` (the request was proxied).
    /// Moonraker rejects the request unless this address is a trusted client.
    proxy_ip: ?[]const u8 = null,
};

/// Result of applying Tornado's `xheaders` rewrite. `proxy` is the socket peer
/// when the client address came from `X-Forwarded-For` or `X-Real-Ip`.
pub const ClientAddr = struct {
    client: []const u8,
    proxy: ?[]const u8 = null,
};

fn lastForwardedHop(xff: []const u8) []const u8 {
    var last: []const u8 = "";
    var it = std.mem.splitScalar(u8, xff, ',');
    while (it.next()) |part| {
        const hop = std.mem.trim(u8, part, " \t");
        if (hop.len > 0) last = hop;
    }
    return last;
}

/// `use_xheaders` false keeps the socket peer. True matches Tornado: the last
/// `X-Forwarded-For` hop wins, then `X-Real-Ip` overwrites it. The socket peer
/// is reported as the proxy whenever a forwarded header was present, even
/// when the claimed client equals the socket peer. `authenticateRequest`
/// only enforces the trusted-proxy check when `proxy_ip` is set, so
/// suppressing it on an exact string match would let any client that can
/// make its claimed forwarded address byte-equal its socket peer skip
/// that check entirely (e.g. IPv6 forms that parse to the same address
/// but compare unequal as strings, or a proxy that echoes the peer).
/// Reporting the proxy whenever forwarded headers are present forces the
/// check against the real socket peer in every proxied-shape request.
pub fn resolveClientAddr(socket_peer: []const u8, x_real_ip: ?[]const u8, x_forwarded_for: ?[]const u8, use_xheaders: bool) ClientAddr {
    if (!use_xheaders) return .{ .client = socket_peer };
    var client = socket_peer;
    var forwarded_present = false;
    if (x_forwarded_for) |xff| {
        const hop = lastForwardedHop(xff);
        if (hop.len > 0) {
            client = hop;
            forwarded_present = true;
        }
    }
    if (x_real_ip) |rip| {
        const trimmed = std.mem.trim(u8, rip, " \t");
        if (trimmed.len > 0) {
            client = trimmed;
            forwarded_present = true;
        }
    }
    if (!forwarded_present) return .{ .client = socket_peer };
    return .{ .client = client, .proxy = socket_peer };
}

/// User named by a valid access JWT, or null. The name lives in `alloc`.
/// Caller holds `c.mutex`.
fn jwtUser(c: *AuthCtx, alloc: std.mem.Allocator, token: []const u8, now: i64, check_exp: bool) ?[]const u8 {
    const kid = jwtKid(alloc, token) orelse return null;
    const pk = c.publicKeyForKid(kid) orelse return null;
    const claims = decodeJwt(alloc, token, pk, .access, c.issuer, now, check_exp) catch return null;
    if (c.users.getPtr(claims.username) == null) return null;
    return claims.username;
}

/// Moonraker `validate_jwt`: the user named by a valid access JWT, duped into
/// `alloc`, or null.
pub fn validateJwt(c: *AuthCtx, alloc: std.mem.Allocator, token: []const u8) ?[]const u8 {
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    return jwtUser(c, alloc, token, nowSecondsInt(c.io), true);
}

/// Moonraker `validate_api_key`: true when API keys are enabled and `key`
/// matches.
pub fn validateApiKey(c: *AuthCtx, key: []const u8) bool {
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    return c.enable_api_key and constEql(32, key, &c.api_key);
}

/// WS identify credential probe with login-throttle accounting: a failed
/// JWT/API-key guess at identify counts as a failed login from `remote_ip`
/// (username bucket unknown, so IP bucket only), and a throttled IP is
/// refused before the constant-time compare. Without this, a WS client
/// could brute-force the 32-hex api key at line rate on a fresh socket per
/// guess, bypassing the /access/login throttle entirely. `remote_ip`
/// null (in-memory/tests) falls back to the unthrottled check.
pub fn validateIdentifyCredential(c: *AuthCtx, alloc: std.mem.Allocator, remote_ip: ?[]const u8, jwt_token: ?[]const u8, api_key: ?[]const u8) ?[]const u8 {
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    const now = nowSecondsInt(c.io);
    if (remote_ip) |ip| {
        if (ipThrottled(c, ip, now)) return null;
    }
    if (jwt_token) |tok| {
        if (jwtUser(c, alloc, tok, now, true)) |u| return u;
        if (remote_ip) |ip| recordLoginFailure(c, "", ip, now);
        return null;
    }
    if (api_key) |key| {
        if (c.enable_api_key and constEql(32, key, &c.api_key)) return api_user;
        if (remote_ip) |ip| recordLoginFailure(c, "", ip, now);
        return null;
    }
    return null;
}

/// Authentication chain, mirroring authorization.py `authenticate_request`:
/// JWT → oneshot → API key → trusted IP → fail. `transport == INTERNAL`
/// bypasses. `auth_required` gates the final fall-through. A returned user
/// name is static or lives in `alloc`.
pub fn authenticateRequest(
    c: *AuthCtx,
    alloc: std.mem.Allocator,
    transport: registry.TransportType,
    creds: RequestCreds,
    auth_required: bool,
) AuthOutcome {
    if (transport == .INTERNAL) return .{ .anonymous = {} };
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);

    const now = nowSecondsInt(c.io);

    // 1) JWT. A malformed or invalid JWT is an explicit failure in Moonraker.
    if (creds.jwt) |raw| {
        const token = stripBearer(raw);
        if (token.len > 0) {
            const user = jwtUser(c, alloc, token, now, true) orelse return .{ .unauthorized = {} };
            return .{ .user = user };
        }
    }

    // 2) Oneshot token
    if (creds.oneshot) |tok| {
        if (creds.remote_ip) |ip_s| {
            if (parseIp(ip_s)) |ip| {
                if (c.consumeOneshot(alloc, tok, ip, now)) |uname| {
                    return .{ .user = uname };
                }
            } else |_| {}
        }
    }

    // 3) API key header. A non-empty wrong key is 401 and does not fall
    // through to trusted-IP auth (Moonraker validate_api_key). A blank key,
    // or a key sent while API-key auth is disabled, is ignored.
    if (creds.api_key) |raw| {
        const key = std.mem.trim(u8, raw, " \t");
        if (key.len > 0 and c.enable_api_key) {
            if (constEql(32, key, &c.api_key)) return .{ .user = api_user };
            return .{ .unauthorized = {} };
        }
    }

    // force_logins: trusted-user auth disabled once a real user exists.
    if (c.force_logins and c.users.count() > 1) {
        if (!auth_required) return .{ .anonymous = {} };
        return .{ .unauthorized = {} };
    }

    // 4) Trusted IP. A rewritten client is accepted only when the socket peer
    // (the proxy) is itself a trusted client. Moonraker: `_check_trusted_proxy`.
    // A request without a client address is never trusted.
    if (creds.remote_ip) |ip_s| {
        if (parseIp(ip_s)) |ip| {
            if (c.trustedPeer(ip)) {
                if (creds.proxy_ip) |pip| {
                    if (parseIp(pip)) |proxy| {
                        if (!c.trustedPeer(proxy)) return .{ .unauthorized = {} };
                    } else |_| return .{ .unauthorized = {} };
                }
                return .{ .user = trusted_user };
            }
        } else |_| {}
    }

    if (!auth_required) return .{ .anonymous = {} };
    return .{ .unauthorized = {} };
}

fn stripBearer(raw: []const u8) []const u8 {
    const prefix = "Bearer ";
    if (std.mem.startsWith(u8, raw, prefix)) return raw[prefix.len..];
    return raw;
}

// --- Registration ---

pub fn registerAuthorization(reg: *Registry, ctx: *AuthCtx) !void {
    const c: *anyopaque = @ptrCast(ctx);

    try reg.registerEndpoint(
        .{ .path = "/access/login", .methods = &.{.POST}, .auth_required = false },
        c,
        handleLogin,
    );
    try reg.registerEndpoint(
        .{ .path = "/access/logout", .methods = &.{.POST} },
        c,
        handleLogout,
    );
    try reg.registerEndpoint(
        .{ .path = "/access/refresh_jwt", .methods = &.{.POST}, .auth_required = false },
        c,
        handleRefreshJwt,
    );

    // /access/user — Moonraker verb-prefixes the trio: access.get_user /
    // post_user / delete_user (Fluidd calls these over WS). multi_verb on each.
    try reg.registerEndpoint(
        .{ .path = "/access/user", .methods = &.{.GET}, .multi_verb = true },
        c,
        handleUserGet,
    );
    try reg.registerEndpoint(
        .{ .path = "/access/user", .methods = &.{.POST}, .multi_verb = true },
        c,
        handleUserPost,
    );
    try reg.registerEndpoint(
        .{ .path = "/access/user", .methods = &.{.DELETE}, .multi_verb = true },
        c,
        handleUserDelete,
    );

    try reg.registerEndpoint(
        .{ .path = "/access/users/list", .methods = &.{.GET} },
        c,
        handleUsersList,
    );
    try reg.registerEndpoint(
        .{ .path = "/access/user/password", .methods = &.{.POST} },
        c,
        handlePasswordReset,
    );

    // /access/api_key — GET+POST → multi-verb → access.get_api_key / access.post_api_key.
    try reg.registerEndpoint(
        .{ .path = "/access/api_key", .methods = &.{ .GET, .POST } },
        c,
        handleApiKeyDispatch,
    );

    try reg.registerEndpoint(
        .{ .path = "/access/oneshot_token", .methods = &.{.GET} },
        c,
        handleOneshot,
    );
    try reg.registerEndpoint(
        .{ .path = "/access/info", .methods = &.{.GET}, .auth_required = false },
        c,
        handleInfo,
    );
}

/// Multi-verb dispatcher for /access/api_key (GET vs POST share a handler slot
/// in the registry; we distinguish by the injected request type). When the
/// transport injects no method hint we default to GET semantics (read).
pub fn handleApiKeyDispatch(ctx: *anyopaque, params: std.json.Value, alloc: std.mem.Allocator) anyerror!std.json.Value {
    // The transport injects "_method" = "POST" for regeneration. Absent → GET.
    const is_post = switch (params) {
        .object => |o| switch (o.get("_method") orelse std.json.Value{ .null = {} }) {
            .string => |s| unicode_case.eqlFoldToken(s, "post"),
            else => false,
        },
        else => false,
    };
    if (is_post) return handlePostApiKey(ctx, params, alloc);
    return handleGetApiKey(ctx, params, alloc);
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

// --- In-memory store (no real backend) ---

const MemStore = @import("../testutil/mem_store.zig").MemStore;

fn mkCtx(alloc: std.mem.Allocator, mem: *MemStore) !AuthCtx {
    return AuthCtx.init(alloc, testing.io, mem.dataStore(), "http://test:7125");
}

const mkParams = jv.parseParams;

test "MemStore vtUpdateItem mirrors insert and requires an existing key" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    const store = mem.dataStore();
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    try testing.expectError(error.NamespaceNotFound, store.updateItem(aa, "sec", "missing", .{ .integer = 1 }));
    try store.insertItem(aa, "sec", "k", .{ .integer = 1 });
    try testing.expectError(error.KeyNotFound, store.updateItem(aa, "sec", "missing", .{ .integer = 1 }));
    const writes_before = mem.writes;
    try store.updateItem(aa, "sec", "k", .{ .integer = 2 });
    try testing.expectEqual(writes_before + 1, mem.writes);
    try testing.expectEqual(@as(i64, 2), (try store.getItem(aa, "sec", "k")).?.integer);
    mem.write_error = error.BackendError;
    try testing.expectError(error.BackendError, store.updateItem(aa, "sec", "k", .{ .integer = 3 }));
    try testing.expectEqual(@as(i64, 2), (try store.getItem(aa, "sec", "k")).?.integer);
}

test "setDefaultSource: dupes, replaces, rejects empty, frees on deinit" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var ctx = try mkCtx(testing.allocator, &mem);
    defer ctx.deinit();
    try testing.expectEqualStrings("moonraker", ctx.default_source);
    try testing.expect(!ctx.default_source_owned);
    try testing.expectError(error.InvalidValue, ctx.setDefaultSource(""));
    try ctx.setDefaultSource("custom");
    try testing.expect(ctx.default_source_owned);
    try testing.expectEqualStrings("custom", ctx.default_source);
    try ctx.setDefaultSource("other");
    try testing.expectEqualStrings("other", ctx.default_source);
}

test "auth startup propagates store failures without replacing persisted credentials" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    for ([_]ds.Error{ error.BackendError, error.OutOfMemory }) |failure| {
        mem.read_error = failure;
        if (mkCtx(testing.allocator, &mem)) |created| {
            var unexpected = created;
            unexpected.deinit();
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(failure, err);
        try testing.expectEqual(@as(usize, 0), mem.writes);
    }
    mem.read_error = error.NamespaceNotFound;
    var fresh = try mkCtx(testing.allocator, &mem);
    fresh.deinit();
    try testing.expectEqual(@as(usize, 1), mem.writes);
    mem.read_error = null;
    mem.write_error = error.BackendError;
    var existing = try mkCtx(testing.allocator, &mem);
    defer existing.deinit();
    try testing.expect(validateApiKey(&existing, mem.getStored(user_namespace, api_user).?.object.get("password").?.string));
}

test "auth startup refuses corrupt namespaces and user records" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const invalid = [_][]const u8{
        "null",
        "[]",
        "{\"alice\":null}",
        "{\"alice\":{\"password\":false}}",
        "{\"alice\":{\"password\":\"hash\",\"source\":[]}}",
        "{\"_API_KEY_USER_\":{\"password\":\"short\"}}",
    };
    for (invalid) |text| {
        var mem = MemStore.init(testing.allocator);
        defer mem.deinit();
        mem.namespace_override = try mkParams(a, text);
        if (mkCtx(testing.allocator, &mem)) |created| {
            var unexpected = created;
            unexpected.deinit();
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.BackendError, err);
        try testing.expectEqual(@as(usize, 0), mem.writes);
    }
}

test "auth mutations preserve credentials when persistence fails" {
    const Operation = enum { api_key, password, logout, delete, create, login };
    for (std.enums.values(Operation)) |operation| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var mem = MemStore.init(testing.allocator);
        defer mem.deinit();
        var ctx = try mkCtx(testing.allocator, &mem);
        defer ctx.deinit();
        const created = try handleUserPost(&ctx, try mkParams(a, "{\"username\":\"alice\",\"password\":\"secret\"}"), a);
        const token = created.object.get("token").?.string;
        const identity = try mkParams(a, "{\"_current_user\":\"alice\"}");
        if (operation == .login) _ = try handleLogout(&ctx, identity, a);
        const old_key = ctx.api_key;
        const before = try std.json.Stringify.valueAlloc(a, try ctx.users.getPtr("alice").?.toDbValue(a), .{});
        const persisted = try std.json.Stringify.valueAlloc(a, mem.getStored(user_namespace, "alice").?, .{});
        mem.write_error = error.BackendError;
        mem.delete_error = error.BackendError;
        const result = switch (operation) {
            .api_key => handlePostApiKey(&ctx, .null, a),
            .password => handlePasswordReset(&ctx, try mkParams(a, "{\"_current_user\":\"alice\",\"password\":\"secret\",\"new_password\":\"changed\"}"), a),
            .logout => handleLogout(&ctx, identity, a),
            .delete => handleUserDelete(&ctx, try mkParams(a, "{\"username\":\"alice\"}"), a),
            .create => handleUserPost(&ctx, try mkParams(a, "{\"username\":\"bob\",\"password\":\"secret\"}"), a),
            .login => handleLogin(&ctx, try mkParams(a, "{\"username\":\"alice\",\"password\":\"secret\"}"), a),
        };
        try testing.expectError(error.BackendError, result);
        try testing.expectEqualSlices(u8, &old_key, &ctx.api_key);
        try testing.expect(validateApiKey(&ctx, &old_key));
        try testing.expectEqualStrings(before, try std.json.Stringify.valueAlloc(a, try ctx.users.getPtr("alice").?.toDbValue(a), .{}));
        try testing.expectEqualStrings(persisted, try std.json.Stringify.valueAlloc(a, mem.getStored(user_namespace, "alice").?, .{}));
        try testing.expect(!ctx.users.contains("bob"));
        try testing.expect(!mem.storedContains(user_namespace, "bob"));
        if (operation != .login) try testing.expectEqualStrings("alice", validateJwt(&ctx, a, token).?);
    }
}

test "auth startup and API-key rotation clean up every allocation failure" {
    const Check = struct {
        fn run(alloc: std.mem.Allocator) !void {
            var mem = MemStore.init(testing.allocator);
            defer mem.deinit();
            var ctx = try mkCtx(alloc, &mem);
            defer ctx.deinit();
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const old_key = ctx.api_key;
            const result = handlePostApiKey(&ctx, .null, arena.allocator()) catch |err| {
                try testing.expectEqualSlices(u8, &old_key, &ctx.api_key);
                try testing.expect(validateApiKey(&ctx, &old_key));
                try testing.expectEqualStrings(&old_key, mem.getStored(user_namespace, api_user).?.object.get("password").?.string);
                return err;
            };
            try testing.expectEqualStrings(&ctx.api_key, result.string);
            try testing.expectEqualStrings(&ctx.api_key, mem.getStored(user_namespace, api_user).?.object.get("password").?.string);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{});
}

test "auth startup preserves loaded users and keys across allocation failures" {
    const Check = struct {
        fn run(alloc: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(testing.allocator);
            defer mem.deinit();
            try mem.dataStore().insertItem(a, user_namespace, api_user, try mkParams(a, "{\"password\":\"0123456789abcdef0123456789abcdef\"}"));
            try mem.dataStore().insertItem(a, user_namespace, "alice", try mkParams(a, "{\"password\":\"hash\",\"source\":\"moonraker\"}"));
            var ctx = try mkCtx(alloc, &mem);
            defer ctx.deinit();
            ctx.force_logins = true;
            try testing.expectEqual(@as(usize, 2), ctx.users.count());
            try testing.expectEqualStrings("0123456789abcdef0123456789abcdef", &ctx.api_key);
            try testing.expect(authenticateRequest(&ctx, a, .HTTP, .{ .remote_ip = "127.0.0.1" }, true) == .unauthorized);
            try testing.expectEqual(@as(usize, 2), mem.writes);
        }
    };
    // Keep arena growth independent of the backing heap's in-place remaps.
    var no_resize = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
    try testing.checkAllAllocationFailures(no_resize.allocator(), Check.run, .{});
}

test "auth creation remains absent after every allocation failure before persistence" {
    const Check = struct {
        fn run(alloc: std.mem.Allocator) !void {
            var mem = MemStore.init(testing.allocator);
            defer mem.deinit();
            var ctx = try mkCtx(alloc, &mem);
            defer ctx.deinit();
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const params = try mkParams(a, "{\"username\":\"alice\",\"password\":\"secret\"}");
            _ = handleUserPost(&ctx, params, a) catch |err| {
                try testing.expect(!ctx.users.contains("alice"));
                try testing.expect(!mem.storedContains(user_namespace, "alice"));
                try testing.expectEqual(@as(usize, 1), mem.writes);
                return err;
            };
            try testing.expect(ctx.users.contains("alice"));
            try testing.expect(mem.storedContains(user_namespace, "alice"));
            try testing.expectEqual(@as(usize, 2), mem.writes);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{});
}

test "auth logout and deletion notify only after persistence and without the auth lock" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var ctx = try mkCtx(testing.allocator, &mem);
    defer ctx.deinit();
    const Probe = struct {
        auth: *AuthCtx,
        calls: usize = 0,
        unlocked: bool = false,
        correct_name: bool = false,
        fn notify(raw: *anyopaque, username: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            self.correct_name = std.mem.eql(u8, username, "alice");
            self.unlocked = self.auth.mutex.tryLock();
            if (self.unlocked) self.auth.mutex.unlock(self.auth.io);
        }
    };
    var probe: Probe = .{ .auth = &ctx };
    ctx.on_user_logout = Probe.notify;
    ctx.on_user_logout_ctx = &probe;
    _ = try handleUserPost(&ctx, try mkParams(a, "{\"username\":\"alice\",\"password\":\"secret\"}"), a);
    mem.write_error = error.BackendError;
    const identity = try mkParams(a, "{\"_current_user\":\"alice\"}");
    try testing.expectError(error.BackendError, handleLogout(&ctx, identity, a));
    try testing.expectEqual(@as(usize, 0), probe.calls);
    mem.write_error = null;
    _ = try handleLogout(&ctx, identity, a);
    try testing.expectEqual(@as(usize, 1), probe.calls);
    try testing.expect(probe.unlocked and probe.correct_name);
    mem.delete_error = error.BackendError;
    const deletion = try mkParams(a, "{\"username\":\"alice\"}");
    try testing.expectError(error.BackendError, handleUserDelete(&ctx, deletion, a));
    try testing.expectEqual(@as(usize, 1), probe.calls);
    mem.delete_error = null;
    _ = try handleUserDelete(&ctx, deletion, a);
    try testing.expectEqual(@as(usize, 2), probe.calls);
    try testing.expect(probe.unlocked and probe.correct_name);
}

test "fuzz auth creation rejects unrepresentable usernames before persistence" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var bytes: [16]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(testing.allocator);
            defer mem.deinit();
            var ctx = try mkCtx(testing.allocator, &mem);
            defer ctx.deinit();
            const suffix = std.fmt.bytesToHex(&bytes, .lower);
            const name = if (bytes[0] & 1 == 0) "" else try a.print("user.{s}", .{suffix});
            var params: std.json.ObjectMap = .empty;
            try params.put(a, "username", .{ .string = name });
            try params.put(a, "password", .{ .string = "secret" });
            try testing.expectError(error.InvalidParams, handleUserPost(&ctx, .{ .object = params }, a));
            try testing.expectEqual(@as(usize, 1), ctx.users.count());
            try testing.expectEqual(@as(usize, 1), mem.writes);
        }
    }.run, .{});
}

test "validateUsername rejects separators, controls and invalid UTF-8, accepts non-ASCII" {
    try validateUsername("caf\u{e9}");
    try validateUsername("\u{1f600}user");
    try testing.expectError(error.InvalidParams, validateUsername("a/b"));
    try testing.expectError(error.InvalidParams, validateUsername("a\\b"));
    try testing.expectError(error.InvalidParams, validateUsername("a\x00b"));
    try testing.expectError(error.InvalidParams, validateUsername("a\tb"));
    try testing.expectError(error.InvalidParams, validateUsername("a\xffb"));
    // Multi-byte controls/formats a byte-wise `< 0x20` check used to miss.
    try testing.expectError(error.InvalidParams, validateUsername("a\u{85}b")); // C1 NEL
    try testing.expectError(error.InvalidParams, validateUsername("a\u{9f}b")); // C1 control
    try testing.expectError(error.InvalidParams, validateUsername("a\u{202e}b")); // bidi override
    try testing.expectError(error.InvalidParams, validateUsername("a\u{2066}b")); // bidi isolate
    try testing.expectError(error.InvalidParams, validateUsername("a\u{200d}b")); // ZWJ
    try testing.expectError(error.InvalidParams, validateUsername("a\u{feff}b")); // BOM / ZWNBSP
    try validateUsername("caf\u{e9}\u{301}"); // combining mark stays allowed
    // Stored (Moonraker-created) names keep loading; strictness applies to
    // new names via validateUsername above.
    try validateStoredUsername("a\u{200d}b");
    try testing.expectError(error.InvalidParams, validateStoredUsername("a\xffb"));
}

test "fuzz auth startup rejects malformed user field types without rewriting the store" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var bytes: [16]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(testing.allocator);
            defer mem.deinit();
            const value = try mkParams(a, "{\"alice\":{\"password\":\"hash\",\"source\":false}} ");
            value.object.getPtr("alice").?.object.getPtr("source").?.* = if (bytes[0] & 1 == 0) .{ .bool = bytes[1] & 1 == 0 } else .{ .integer = std.mem.readInt(i64, bytes[0..8], .little) };
            mem.namespace_override = value;
            try testing.expectError(error.BackendError, mkCtx(testing.allocator, &mem));
            try testing.expectEqual(@as(usize, 0), mem.writes);
        }
    }.run, .{});
}

// --- Crypto unit tests ---

test "hashPassword: matches Python hashlib pbkdf2_hmac vector" {
    const salt: [32]u8 = @splat(0);
    const h = hashPassword("secret", &salt);
    try testing.expectEqualStrings(
        "f424449b70198c6d5478fff835b93ee602323ffd7a2d225b51e2b4ba08c0602c",
        &h,
    );
}

test "hashPassword: string-salt vector parity" {
    const h = hashPassword("password", "salt");
    try testing.expectEqualStrings(
        "0394a2ede332c9a13eb82e9b24631604c31df978b4e2f0fbd2c549944f9d79a5",
        &h,
    );
}

test "constEql: equal and unequal" {
    try testing.expect(constEql(3, "abc", "abc"));
    try testing.expect(!constEql(3, "abc", "abd"));
    try testing.expect(!constEql(3, "abc", "ab"));
}

test "authorization fails promptly when secure entropy is unavailable" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var vtable = testing.io.vtable.*;
    vtable.randomSecure = struct {
        fn unavailable(_: ?*anyopaque, _: []u8) std.Io.RandomSecureError!void {
            return error.EntropyUnavailable;
        }
    }.unavailable;
    const io: std.Io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    try testing.expectError(error.EntropyUnavailable, AuthCtx.init(testing.allocator, io, mem.dataStore(), "http://test"));
    var ctx = try mkCtx(testing.allocator, &mem);
    defer ctx.deinit();
    ctx.io = io;
    const key = ctx.api_key;
    try testing.expectError(error.EntropyUnavailable, handlePostApiKey(@ptrCast(&ctx), .null, testing.allocator));
    try testing.expectEqualSlices(u8, &key, &ctx.api_key);
}

test "fuzz constant-time comparison validates lengths" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var bytes: [64]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            try testing.expectEqual(std.mem.eql(u8, bytes[0..32], bytes[32..64]), constEql(32, bytes[0..32], bytes[32..64]));
            try testing.expect(!constEql(64, bytes[0..63], &bytes));
        }
    }.run, .{});
}

test "base32Encode: 20 bytes → 32 chars, matches RFC4648" {
    var out: [32]u8 = undefined;
    // base64.b32encode(b'\x00'*20) == "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    const zeros: [20]u8 = @splat(0);
    const e = base32Encode(&out, &zeros);
    try testing.expectEqual(@as(usize, 32), e.len);
    try testing.expectEqualStrings("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", e);
}

test "base32Encode: known vector b'foobar...'" {
    // Python: base64.b32encode(bytes(range(20))) length 32.
    var out: [32]u8 = undefined;
    var data: [20]u8 = undefined;
    for (0..20) |i| data[i] = @intCast(i);
    const e = base32Encode(&out, &data);
    try testing.expectEqual(@as(usize, 32), e.len);
    // Verify only alphabet chars.
    for (e) |ch| {
        const ok = (ch >= 'A' and ch <= 'Z') or (ch >= '2' and ch <= '7');
        try testing.expect(ok);
    }
}

test "generateJwt + decodeJwt: round-trip with signature and claims" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Fixed seed: test keys replay byte-for-byte; production uses
    // io.randomSecure in the ctx paths above.
    var seed: [32]u8 = undefined;
    @memset(&seed, 0xA5);
    const kp = try Ed25519.KeyPair.generateDeterministic(seed);

    const token = try generateJwt(a, "http://test:7125", "alice", "kid123", seed, .access, 1000, 3600);
    const claims = try decodeJwt(a, token, kp.public_key, .access, "http://test:7125", 1500, true);
    try testing.expectEqualStrings("alice", claims.username);
    try testing.expectEqualStrings("kid123", claims.jwk_id);
    try testing.expectEqualStrings("access", claims.token_type);
    try testing.expectEqual(@as(i64, 4600), claims.exp);
    try testing.expectEqual(@as(i64, 1000), claims.iat);
}

test "decodeJwt: expired token rejected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Fixed seed: test keys replay byte-for-byte; production uses
    // io.randomSecure in the ctx paths above.
    var seed: [32]u8 = undefined;
    @memset(&seed, 0xA5);
    const kp = try Ed25519.KeyPair.generateDeterministic(seed);
    const token = try generateJwt(a, "iss", "bob", "k", seed, .access, 1000, 100);
    try testing.expectError(error.Expired, decodeJwt(a, token, kp.public_key, .access, "iss", 5000, true));
}

test "decodeJwt: wrong token_type rejected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Fixed seed: test keys replay byte-for-byte; production uses
    // io.randomSecure in the ctx paths above.
    var seed: [32]u8 = undefined;
    @memset(&seed, 0xA5);
    const kp = try Ed25519.KeyPair.generateDeterministic(seed);
    const token = try generateJwt(a, "iss", "bob", "k", seed, .access, 1000, 3600);
    try testing.expectError(error.TokenTypeMismatch, decodeJwt(a, token, kp.public_key, .refresh, "iss", 1500, true));
}

test "TokenType parse/str round-trip covers every variant" {
    inline for (std.meta.tags(TokenType)) |tag| {
        try testing.expectEqual(tag, TokenType.parse(tag.str()).?);
    }
    try testing.expectEqual(null, TokenType.parse("ACCESS"));
    try testing.expectEqual(null, TokenType.parse(""));
}

test "fuzz TokenType parse: round-trips str values" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [32]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            if (TokenType.parse(&buf)) |tag| try testing.expectEqualStrings(&buf, tag.str());
        }
    }.run, .{});
}

test "decodeJwt: tampered signature rejected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Fixed seed: test keys replay byte-for-byte; production uses
    // io.randomSecure in the ctx paths above.
    var seed: [32]u8 = undefined;
    @memset(&seed, 0xA5);
    const kp = try Ed25519.KeyPair.generateDeterministic(seed);
    const token = try generateJwt(a, "iss", "bob", "k", seed, .access, 1000, 3600);
    // Flip a char near the start of the signature segment (length-preserving so
    // base64 decode succeeds but the Ed25519 verification fails).
    const mutable = try a.dupe(u8, token);
    const last_dot = std.mem.findScalarLast(u8, mutable, '.').?;
    const sidx = last_dot + 2;
    mutable[sidx] = if (mutable[sidx] == 'A') 'B' else 'A';
    try testing.expectError(error.BadSignature, decodeJwt(a, mutable, kp.public_key, .access, "iss", 1500, true));
}

test "decodeJwt: wrong issuer/audience rejected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Fixed seed: test keys replay byte-for-byte; production uses
    // io.randomSecure in the ctx paths above.
    var seed: [32]u8 = undefined;
    @memset(&seed, 0xA5);
    const kp = try Ed25519.KeyPair.generateDeterministic(seed);
    const token = try generateJwt(a, "iss-A", "bob", "k", seed, .access, 1000, 3600);
    try testing.expectError(error.InvalidIssuer, decodeJwt(a, token, kp.public_key, .access, "iss-B", 1500, true));
}

test "JWT header/payload are compact JSON in fixed order (Moonraker parity)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Fixed seed: test keys replay byte-for-byte; production uses
    // io.randomSecure in the ctx paths above.
    var seed: [32]u8 = undefined;
    @memset(&seed, 0xA5);
    const token = try generateJwt(a, "http://h:7125", "u", "kid", seed, .access, 100, 3600);
    const first_dot = std.mem.findScalar(u8, token, '.').?;
    const enc_header = token[0..first_dot];
    const header = try b64urlDecodeAlloc(a, enc_header);
    try testing.expectEqualStrings("{\"kid\":\"kid\",\"alg\":\"EdDSA\",\"typ\":\"JWT\"}", header);
    const rest = token[first_dot + 1 ..];
    const second_dot = std.mem.findScalar(u8, rest, '.').?;
    const payload = try b64urlDecodeAlloc(a, rest[0..second_dot]);
    try testing.expectEqualStrings(
        "{\"iss\":\"http://h:7125\",\"aud\":\"Moonraker\",\"iat\":100,\"exp\":3700,\"username\":\"u\",\"token_type\":\"access\"}",
        payload,
    );
}

// --- User lifecycle / handler tests ---

test "create user → login → JWT validates → refresh → access" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();

    // Create user (POST /access/user).
    const create_params = try mkParams(a, "{\"username\":\"alice\",\"password\":\"hunter2\"}");
    const created = try handleUserPost(@ptrCast(&ctx), create_params, a);
    try testing.expectEqualStrings("alice", created.object.get("username").?.string);
    try testing.expectEqualStrings("user_created", created.object.get("action").?.string);
    const refresh_token = created.object.get("refresh_token").?.string;

    // Login (POST /access/login) returns a valid access token.
    const login_params = try mkParams(a, "{\"username\":\"alice\",\"password\":\"hunter2\"}");
    const logged = try handleLogin(@ptrCast(&ctx), login_params, a);
    try testing.expectEqualStrings("user_logged_in", logged.object.get("action").?.string);
    const access_token = logged.object.get("token").?.string;

    // The access token authenticates via the chain.
    const creds = RequestCreds{ .jwt = access_token, .remote_ip = "127.0.0.1" };
    const outcome = authenticateRequest(&ctx, a, .HTTP, creds, true);
    try testing.expect(outcome == .user);
    try testing.expectEqualStrings("alice", outcome.user);

    // refresh_jwt mints a new access token.
    const refresh_params = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = blk: {
        var o: std.json.ObjectMap = .empty;
        try o.put(a, "refresh_token", .{ .string = refresh_token });
        break :blk o;
    } }, .{});
    const rp = try mkParams(a, refresh_params);
    const refreshed = try handleRefreshJwt(@ptrCast(&ctx), rp, a);
    try testing.expectEqualStrings("user_jwt_refresh", refreshed.object.get("action").?.string);
    const new_access = refreshed.object.get("token").?.string;
    const creds2 = RequestCreds{ .jwt = new_access, .remote_ip = "127.0.0.1" };
    try testing.expect(authenticateRequest(&ctx, a, .HTTP, creds2, true) == .user);
}

test "authenticateRequest: expired JWT rejected even when auth not required" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();

    _ = try handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"alice\",\"password\":\"hunter2\"}"), a);
    const u = ctx.users.getPtr("alice").?;
    var seed: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&seed, u.jwt_secret);
    // Issued at t=1000 with a 100s life: long expired at wall-clock now.
    const expired = try generateJwt(a, ctx.issuer, "alice", u.jwk_id, seed, .access, 1000, 100);

    const open = authenticateRequest(&ctx, a, .HTTP, .{ .jwt = expired, .remote_ip = "8.8.8.8" }, false);
    try testing.expect(open == .unauthorized);
    const closed = authenticateRequest(&ctx, a, .HTTP, .{ .jwt = expired, .remote_ip = "8.8.8.8" }, true);
    try testing.expect(closed == .unauthorized);
    try testing.expect(validateJwt(&ctx, a, expired) == null);
}

test "login: wrong password rejected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();

    _ = try handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"bob\",\"password\":\"good\"}"), a);
    try testing.expectError(error.InvalidPassword, handleLogin(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"bob\",\"password\":\"bad\"}"),
        a,
    ));
}

test "login: unknown user indistinguishable from wrong password; throttle engages" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();

    _ = try handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"victim\",\"password\":\"good\"}"), a);
    // Unknown user answers exactly like a wrong password (no enumeration).
    try testing.expectError(error.InvalidPassword, handleLogin(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"nosuch\",\"password\":\"bad\"}"),
        a,
    ));
    // Repeated failures throttle further attempts for the username.
    for (0..max_login_failures) |_| {
        try testing.expectError(error.InvalidPassword, handleLogin(
            @ptrCast(&ctx),
            try mkParams(a, "{\"username\":\"victim\",\"password\":\"bad\"}"),
            a,
        ));
    }
    try testing.expectError(error.TooManyAttempts, handleLogin(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"victim\",\"password\":\"good\"}"),
        a,
    ));
    // A different username from the same (absent) IP bucket style is not
    // throttled by the victim's bucket alone: username key is per-user.
    try testing.expectError(error.InvalidPassword, handleLogin(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"nosuch2\",\"password\":\"bad\"}"),
        a,
    ));
}

test "validateIdentifyCredential: failed WS guesses count toward login throttle" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();
    try testing.expect(validateIdentifyCredential(&ctx, a, "203.0.113.9", null, &ctx.api_key) != null);
    for (0..max_login_failures) |_| {
        try testing.expect(validateIdentifyCredential(&ctx, a, "203.0.113.9", null, "00000000000000000000000000000000") == null);
    }
    try testing.expect(validateIdentifyCredential(&ctx, a, "203.0.113.9", null, &ctx.api_key) == null);
    try testing.expect(validateIdentifyCredential(&ctx, a, "203.0.113.10", null, &ctx.api_key) != null);
}

test "login-failure eviction breaks oldest ties by key (seeded replay)" {
    // At capacity, two buckets sharing the oldest timestamp must evict
    // the lexicographically smaller key regardless of hash iteration.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();
    ctx.mutex.lockUncancelable(testing.io);
    defer ctx.mutex.unlock(testing.io);
    for ([_][]const u8{ "ubbb", "uaaa" }) |k| {
        const owned = try a.dupe(u8, k);
        var list: std.ArrayList(i64) = .empty;
        try list.append(a, 1000);
        try ctx.login_failures.put(a, owned, list);
        ctx.login_failure_count += 1;
    }
    const cap = ctx.login_failure_count;
    ctx.login_failure_count = max_login_failure_entries;
    recordLoginFailure(&ctx, "newuser", null, 2000);
    ctx.login_failure_count = cap + 1;
    try testing.expect(ctx.login_failures.contains("uaaa") == false);
    try testing.expect(ctx.login_failures.contains("ubbb"));
}

test "create user: throttled from a failed-login-flooded IP" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();
    _ = try handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"victim\",\"password\":\"good\"}"), a);
    for (0..max_login_failures) |_| {
        _ = handleLogin(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"victim\",\"password\":\"bad\",\"_remote_ip\":\"203.0.113.7\"}"), a) catch {};
    }
    try testing.expectError(error.TooManyAttempts, handleUserPost(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"newbie\",\"password\":\"p\",\"_remote_ip\":\"203.0.113.7\"}"),
        a,
    ));
    try testing.expect(!ctx.users.contains("newbie"));
}

test "create user: duplicate rejected; reserved rejected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();

    _ = try handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"x\",\"password\":\"p\"}"), a);
    try testing.expectError(error.UserExists, handleUserPost(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"x\",\"password\":\"p\"}"),
        a,
    ));
    try testing.expectError(error.ReservedUser, handleUserPost(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"_API_KEY_USER_\",\"password\":\"p\"}"),
        a,
    ));
}

test "handleUserPost: Idempotency-Key replay returns tokens, wrong password stays UserExists" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();

    // Transport injects the header as `_idempotency_key`; a lost-response
    // retry must not strand the client on UserExists.
    const p = try mkParams(a, "{\"username\":\"retry\",\"password\":\"pw\",\"_idempotency_key\":\"create-1\"}");
    const first = try handleUserPost(@ptrCast(&ctx), p, a);
    try testing.expectEqualStrings("user_created", first.object.get("action").?.string);
    const retry = try handleUserPost(@ptrCast(&ctx), p, a);
    try testing.expectEqualStrings("user_created", retry.object.get("action").?.string);
    try testing.expectEqualStrings("retry", retry.object.get("username").?.string);
    try testing.expect(retry.object.get("token") != null);
    // Same key, wrong password: no credential minted.
    try testing.expectError(error.UserExists, handleUserPost(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"retry\",\"password\":\"nope\",\"_idempotency_key\":\"create-1\"}"),
        a,
    ));
    // Same key reused for a different name: not honored.
    try testing.expectError(error.UserExists, handleUserPost(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"other\",\"password\":\"pw\",\"_idempotency_key\":\"create-1\"}"),
        a,
    ));
    try testing.expect(!ctx.users.contains("other"));
    // Keyless duplicate keeps the Moonraker UserExists behavior.
    try testing.expectError(error.UserExists, handleUserPost(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"retry\",\"password\":\"pw\"}"),
        a,
    ));
    // A different key does not replay either.
    try testing.expectError(error.UserExists, handleUserPost(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"retry\",\"password\":\"pw\",\"_idempotency_key\":\"create-2\"}"),
        a,
    ));
}

test "fuzz handleUserPost idempotency replay: never panics, bounded ledger" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var ctx = try mkCtx(a, &mem);
            defer ctx.deinit();
            var kb: [16]u8 = undefined;
            smith.bytesWithHash(&kb, 0);
            const key = kb[0..];
            var ub: [16]u8 = undefined;
            smith.bytesWithHash(&ub, 1);
            const name = ub[0..];
            var params: std.json.ObjectMap = .empty;
            defer params.deinit(a);
            try params.put(a, "username", .{ .string = name });
            try params.put(a, "password", .{ .string = "pw" });
            try params.put(a, "_idempotency_key", .{ .string = key });
            _ = handleUserPost(@ptrCast(&ctx), .{ .object = params }, a) catch {};
            _ = handleUserPost(@ptrCast(&ctx), .{ .object = params }, a) catch {};
            try std.testing.expect(ctx.user_create_replays.items.len <= max_user_create_replays);
        }
    }.run, .{});
}

test "users.list excludes API user; includes created users" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();

    _ = try handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"u1\",\"password\":\"p\"}"), a);
    const list = try handleUsersList(@ptrCast(&ctx), .null, a);
    const arr = list.object.get("users").?.array;
    var found_u1 = false;
    var found_api = false;
    for (arr.items) |it| {
        const n = it.object.get("username").?.string;
        if (std.mem.eql(u8, n, "u1")) found_u1 = true;
        if (std.mem.eql(u8, n, api_user)) found_api = true;
    }
    try testing.expect(found_u1);
    try testing.expect(!found_api);
}

test "users.list: usernames serialize sorted for byte-for-byte replay (DST)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();

    // Insert in reverse-sorted order; the list must still be sorted.
    _ = try handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"zeta\",\"password\":\"p\"}"), a);
    _ = try handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"alpha\",\"password\":\"p\"}"), a);
    _ = try handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"mid\",\"password\":\"p\"}"), a);
    const list = try handleUsersList(@ptrCast(&ctx), .null, a);
    const arr = list.object.get("users").?.array;
    try testing.expectEqual(@as(usize, 3), arr.items.len);
    try testing.expectEqualStrings("alpha", arr.items[0].object.get("username").?.string);
    try testing.expectEqualStrings("mid", arr.items[1].object.get("username").?.string);
    try testing.expectEqualStrings("zeta", arr.items[2].object.get("username").?.string);
}

test "password reset: verifies old, replaces hash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();

    _ = try handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"pw\",\"password\":\"old\"}"), a);
    // wrong old password → Forbidden
    try testing.expectError(error.Forbidden, handlePasswordReset(
        @ptrCast(&ctx),
        try mkParams(a, "{\"_current_user\":\"pw\",\"password\":\"WRONG\",\"new_password\":\"new\"}"),
        a,
    ));
    // correct old → success
    const res = try handlePasswordReset(
        @ptrCast(&ctx),
        try mkParams(a, "{\"_current_user\":\"pw\",\"password\":\"old\",\"new_password\":\"new\"}"),
        a,
    );
    try testing.expectEqualStrings("user_password_reset", res.object.get("action").?.string);
    // login with new password works.
    _ = try handleLogin(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"pw\",\"password\":\"new\"}"), a);
}

test "delete user: reserved + self rejected; deletes otherwise" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();

    _ = try handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"d1\",\"password\":\"p\"}"), a);
    try testing.expectError(error.Forbidden, handleUserDelete(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"_API_KEY_USER_\"}"),
        a,
    ));
    try testing.expectError(error.Forbidden, handleUserDelete(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"d1\",\"_current_user\":\"d1\"}"),
        a,
    ));
    const res = try handleUserDelete(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"d1\"}"), a);
    try testing.expectEqualStrings("user_deleted", res.object.get("action").?.string);
    try testing.expect(ctx.users.getPtr("d1") == null);
}

test "api_key: get then regenerate changes value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();

    const k1 = (try handleGetApiKey(@ptrCast(&ctx), .null, a)).string;
    try testing.expectEqual(@as(usize, 32), k1.len);
    const k1_copy = try a.dupe(u8, k1);
    const k2 = (try handlePostApiKey(@ptrCast(&ctx), .null, a)).string;
    try testing.expect(!std.mem.eql(u8, k1_copy, k2));
    // The new key authenticates.
    const creds = RequestCreds{ .api_key = k2, .remote_ip = "1.2.3.4" };
    const out = authenticateRequest(&ctx, a, .HTTP, creds, true);
    try testing.expect(out == .user);
    try testing.expectEqualStrings(api_user, out.user);
}

test "handlePostApiKey: Idempotency-Key replay returns first minted key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();

    // Transport injects the header as `_idempotency_key`; a lost-response
    // retry must not rotate again (would orphan the first returned key).
    const p = try mkParams(a, "{\"_idempotency_key\":\"rotate-1\"}");
    const k1 = (try handlePostApiKey(@ptrCast(&ctx), p, a)).string;
    const k1_copy = try a.dupe(u8, k1);
    const retry = (try handlePostApiKey(@ptrCast(&ctx), p, a)).string;
    try testing.expectEqualStrings(k1_copy, retry);
    const creds = RequestCreds{ .api_key = retry, .remote_ip = "1.2.3.4" };
    try testing.expectEqualStrings(api_user, (authenticateRequest(&ctx, a, .HTTP, creds, true)).user);
    // A keyless call is a new logical rotation; its result supersedes the
    // ledger, so a late replay of the old key rotates instead of returning
    // the now-invalid key.
    const k3 = (try handlePostApiKey(@ptrCast(&ctx), .null, a)).string;
    try testing.expect(!std.mem.eql(u8, k1_copy, k3));
    const k4 = (try handlePostApiKey(@ptrCast(&ctx), p, a)).string;
    try testing.expect(!std.mem.eql(u8, k1_copy, k4));
    try testing.expect(!std.mem.eql(u8, k3, k4));
}

test "oneshot token: single-use, IP-bound" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();

    const ip = try parseIp("10.0.0.5");
    const tok = try ctx.createOneshot(ip, "_API_KEY_USER_", 1000);

    // Wrong IP → null.
    const wrong_ip = try parseIp("10.0.0.6");
    try testing.expect(ctx.consumeOneshot(a, &tok, wrong_ip, 1001) == null);

    // Re-mint (the wrong-IP attempt consumed the token in Moonraker semantics).
    const tok2 = try ctx.createOneshot(ip, "_API_KEY_USER_", 1000);
    const u = ctx.consumeOneshot(a, &tok2, ip, 1001);
    try testing.expect(u != null);
    if (u) |un| {
        defer a.free(un);
        try testing.expectEqualStrings("_API_KEY_USER_", un);
    }
    // Second use → null (single-use).
    try testing.expect(ctx.consumeOneshot(a, &tok2, ip, 1001) == null);
}

test "oneshot token: expires after TTL" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();
    const ip = try parseIp("127.0.0.1");
    const tok = try ctx.createOneshot(ip, api_user, 1000);
    // now = 1000 + 6 > 1000 + ONESHOT_TIMEOUT(5) → expired.
    try testing.expect(ctx.consumeOneshot(a, &tok, ip, 1006) == null);
}

test "oneshot tokens are bounded and prune frees room" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();
    const ip = try parseIp("127.0.0.1");
    for (0..max_oneshot_tokens) |_| _ = try ctx.createOneshot(ip, api_user, 1000);
    try testing.expectEqual(max_oneshot_tokens, ctx.oneshot.items.len);
    try testing.expectError(error.ServiceUnavailable, ctx.createOneshot(ip, api_user, 1000));
    // Past expiry, pruning on the next mint frees the whole live set.
    _ = try ctx.createOneshot(ip, api_user, 1000 + oneshot_timeout_s + 1);
    try testing.expectEqual(@as(usize, 1), ctx.oneshot.items.len);
}

test "user accounts are bounded at creation and at load" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var ctx = try mkCtx(testing.allocator, &mem);
    defer ctx.deinit();
    // Fill to the cap directly (putUser dupes + persists; no PBKDF2 cost).
    var i: usize = 0;
    while (ctx.users.count() < max_users) : (i += 1) {
        try ctx.putUser(.{ .username = try std.fmt.allocPrint(a, "user{d}", .{i}), .password = "x", .salt = "y" });
    }
    try testing.expectEqual(max_users, ctx.users.count());
    // New creation is refused at the cap; existing accounts are untouched.
    try testing.expectError(error.ServiceUnavailable, handleUserPost(&ctx, try mkParams(a, "{\"username\":\"overflow\",\"password\":\"secret\"}"), a));
    try testing.expect(!ctx.users.contains("overflow"));
    // A fresh context loading the same (over-cap) store truncates to the cap
    // instead of growing without limit; the API user is still adopted.
    var ctx2 = try mkCtx(testing.allocator, &mem);
    defer ctx2.deinit();
    try testing.expectEqual(max_users, ctx2.users.count());
    try testing.expect(ctx2.users.contains(api_user));
}

test "trusted client: exact IP and CIDR match" {
    const ip1 = try parseIp("192.168.1.10");
    const ip2 = try parseIp("10.0.0.50");
    const ip3 = try parseIp("172.16.0.1");
    const ips = [_]IpAddress{ip1};
    const ranges = [_]TrustedConfig.Cidr{.{ .addr = try parseIp("10.0.0.0"), .prefix = 24 }};
    const cfg = TrustedConfig{ .ips = &ips, .ranges = &ranges };
    try testing.expect(cfg.isTrusted(ip1));
    try testing.expect(cfg.isTrusted(ip2));
    try testing.expect(!cfg.isTrusted(ip3));
}

test "trusted client: IPv4-mapped IPv6 matches the IPv4 trust table" {
    // ::ffff:127.0.0.1 is the same host as 127.0.0.1 (dual-stack socket
    // peers, forwarded headers). The default loopback trust and explicit
    // IPv4 CIDRs must match either spelling.
    const mapped_loopback = try parseIp("::ffff:127.0.0.1");
    try testing.expect((TrustedConfig{}).isTrusted(mapped_loopback));
    const ranges = [_]TrustedConfig.Cidr{.{ .addr = try parseIp("10.0.0.0"), .prefix = 8 }};
    const cfg = TrustedConfig{ .ips = &.{}, .ranges = &ranges };
    try testing.expect(cfg.isTrusted(try parseIp("::ffff:10.2.3.4")));
    try testing.expect(!cfg.isTrusted(try parseIp("::ffff:11.2.3.4")));
    try testing.expect(!cfg.isTrusted(try parseIp("::1")));
    try testing.expect(!cfg.isTrusted(try parseIp("fd00::1")));
    // Reverse spelling: a mapped exact entry trusts the plain IPv4 peer.
    const mapped_ips = [_]IpAddress{try parseIp("::ffff:192.168.1.9")};
    const cfg2 = TrustedConfig{ .ips = &mapped_ips };
    try testing.expect(cfg2.isTrusted(try parseIp("192.168.1.9")));
}

test "setTrustedClients: 0.0.0.0/0 trusts every IPv4 address" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();
    try ctx.setTrustedClients("127.0.0.1\n0.0.0.0/0\n");
    try testing.expect(ctx.trusted.isTrusted(try parseIp("8.8.8.8")));
    try testing.expect(ctx.trusted.isTrusted(try parseIp("192.168.0.150")));
    try testing.expect(!ctx.trusted.isTrusted(try parseIp("::1")));
}

test "parseTrustedEntry: ip, cidr, domain" {
    const e1 = try parseTrustedEntry("192.168.0.1");
    try testing.expect(e1 == .ip);
    const e2 = try parseTrustedEntry("10.0.0.0/8");
    try testing.expect(e2 == .cidr);
    try testing.expectEqual(@as(u8, 8), e2.cidr.prefix);
    const e3 = try parseTrustedEntry("example.com");
    try testing.expect(e3 == .domain);
}

test "parseTrustedEntry: CIDR with host bits or an oversized prefix is rejected" {
    try testing.expectError(error.InvalidEntry, parseTrustedEntry("192.168.1.5/24"));
    try testing.expectError(error.InvalidEntry, parseTrustedEntry("10.0.0.0/33"));
    try testing.expectError(error.InvalidEntry, parseTrustedEntry("fd00::1/64"));
    try testing.expectError(error.InvalidEntry, parseTrustedEntry("10.128.0.0/8"));
    _ = try parseTrustedEntry("192.168.1.0/24");
    _ = try parseTrustedEntry("192.168.1.5/32");
    _ = try parseTrustedEntry("0.0.0.0/0");
    _ = try parseTrustedEntry("10.0.0.0/9");
    _ = try parseTrustedEntry("fd00::/64");
    _ = try parseTrustedEntry("::1/128");
}

test "fuzz parseTrustedEntry: an accepted CIDR contains its own network address" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var bytes: [4]u8 = undefined;
            smith.bytesWithHash(&bytes, 0);
            const prefix = smith.valueRangeAtMostWithHash(u8, 0, 40, 1);
            var buf: [32]u8 = undefined;
            const text = try std.mem.print(&buf, "{d}.{d}.{d}.{d}/{d}", .{ bytes[0], bytes[1], bytes[2], bytes[3], prefix });
            const entry = parseTrustedEntry(text) catch return;
            try testing.expect(prefix <= 32);
            try testing.expect(cidrContains(entry.cidr, entry.cidr.addr));
            const host_bits: u32 = if (prefix == 32) 0 else @as(u32, 0xffff_ffff) >> @intCast(prefix);
            try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, &bytes, .big) & host_bits);
        }
    }.run, .{});
}

test "setTrustedClients skips a CIDR with host bits set" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var ctx = try mkCtx(testing.allocator, &mem);
    defer ctx.deinit();
    try ctx.setTrustedClients("192.168.1.5/24 10.0.0.0/8");
    try testing.expect(!ctx.trusted.isTrusted(try parseIp("192.168.1.9")));
    try testing.expect(ctx.trusted.isTrusted(try parseIp("10.2.3.4")));
}

test "setTrustedClients rejects a list with no usable entry and keeps the old table" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var ctx = try mkCtx(testing.allocator, &mem);
    defer ctx.deinit();
    try ctx.setTrustedClients("10.0.0.0/8");
    try testing.expectError(error.InvalidEntry, ctx.setTrustedClients("printer..local"));
    try testing.expectError(error.InvalidEntry, ctx.setTrustedClients("192.168.1.5/24"));
    // Previous table untouched: a typo must not silently trust nobody.
    try testing.expect(ctx.trusted.isTrusted(try parseIp("10.1.2.3")));
    // Empty present value is explicit trust-nobody and still clears.
    try ctx.setTrustedClients("");
    try testing.expect(!ctx.trusted.isTrusted(try parseIp("10.1.2.3")));
}

test "createOneshot frees the username when storing the token fails" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var ctx = try mkCtx(failing.allocator(), &mem);
    defer ctx.deinit();
    failing.fail_index = failing.alloc_index + 1;
    try testing.expectError(error.OutOfMemory, ctx.createOneshot(try parseIp("127.0.0.1"), "alice", 1000));
    try testing.expectEqual(@as(usize, 0), ctx.oneshot.items.len);
}

test "default trusted_clients is loopback only and a configured list replaces it" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var ctx = try mkCtx(testing.allocator, &mem);
    defer ctx.deinit();
    // No config applied (the server.config reported default): loopback
    // passes, a remote address does not.
    const loop = authenticateRequest(&ctx, testing.allocator, .HTTP, .{ .remote_ip = "127.0.0.1" }, true);
    try testing.expect(loop == .user);
    try testing.expectEqualStrings(trusted_user, loop.user);
    try testing.expect(authenticateRequest(&ctx, testing.allocator, .HTTP, .{ .remote_ip = "8.8.8.8" }, true) == .unauthorized);
    // A present-but-empty/remote-only list replaces the default wholesale:
    // loopback is no longer trusted.
    try ctx.setTrustedClients("10.0.0.0/8");
    try testing.expect(authenticateRequest(&ctx, testing.allocator, .HTTP, .{ .remote_ip = "127.0.0.1" }, true) == .unauthorized);
    try testing.expect(authenticateRequest(&ctx, testing.allocator, .HTTP, .{ .remote_ip = "10.1.2.3" }, true) == .user);
    try ctx.setTrustedClients("");
    try testing.expect(authenticateRequest(&ctx, testing.allocator, .HTTP, .{ .remote_ip = "127.0.0.1" }, true) == .unauthorized);
}

test "authenticateRequest waits for a handler holding the auth lock" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var ctx = try mkCtx(testing.allocator, &mem);
    defer ctx.deinit();
    const Probe = struct {
        done: std.atomic.Value(bool) = .init(false),
        fn run(p: *@This(), c: *AuthCtx) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            _ = authenticateRequest(c, arena.allocator(), .HTTP, .{ .remote_ip = "127.0.0.1" }, true);
            p.done.store(true, .release);
        }
    };
    var probe: Probe = .{};
    ctx.mutex.lockUncancelable(testing.io);
    var future = try testing.io.concurrent(Probe.run, .{ &probe, &ctx });
    try std.Io.sleep(testing.io, .fromMilliseconds(50), .awake);
    const finished_while_locked = probe.done.load(.acquire);
    ctx.mutex.unlock(testing.io);
    future.await(testing.io);
    try testing.expect(!finished_while_locked);
    try testing.expect(probe.done.load(.acquire));
}

test "authenticateRequest: a request without a client address is not trusted" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var ctx = try mkCtx(testing.allocator, &mem);
    defer ctx.deinit();
    try ctx.setTrustedClients("0.0.0.0/0");
    try testing.expect(authenticateRequest(&ctx, testing.allocator, .HTTP, .{}, true) == .unauthorized);
    try testing.expect(authenticateRequest(&ctx, testing.allocator, .HTTP, .{}, false) == .anonymous);
}

test "authenticateRequest: chain order and INTERNAL bypass" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();

    // INTERNAL → anonymous (bypass).
    try testing.expect(authenticateRequest(&ctx, a, .INTERNAL, .{}, true) == .anonymous);

    // No creds, auth required → unauthorized.
    try testing.expect(authenticateRequest(&ctx, a, .HTTP, .{ .remote_ip = "8.8.8.8" }, true) == .unauthorized);

    // No creds, auth not required → anonymous.
    try testing.expect(authenticateRequest(&ctx, a, .HTTP, .{ .remote_ip = "8.8.8.8" }, false) == .anonymous);

    // Trusted IP → trusted_user.
    const tip = try parseIp("127.0.0.1");
    const ips = [_]IpAddress{tip};
    ctx.trusted = .{ .ips = &ips };
    const out = authenticateRequest(&ctx, a, .HTTP, .{ .remote_ip = "127.0.0.1" }, true);
    try testing.expect(out == .user);
    try testing.expectEqualStrings(trusted_user, out.user);
}

test "authenticateRequest: invalid api key rejects even a trusted IP" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();
    const tip = try parseIp("127.0.0.1");
    const ips = [_]IpAddress{tip};
    ctx.trusted = .{ .ips = &ips };
    const bad = authenticateRequest(&ctx, a, .HTTP, .{ .api_key = "deadbeef", .remote_ip = "127.0.0.1" }, true);
    try testing.expect(bad == .unauthorized);
    const blank = authenticateRequest(&ctx, a, .HTTP, .{ .api_key = "  ", .remote_ip = "127.0.0.1" }, true);
    try testing.expect(blank == .user);
    try testing.expectEqualStrings(trusted_user, blank.user);
}

test "resolveClientAddr: xheaders rewrites the client and keeps the socket as proxy" {
    const off = resolveClientAddr("10.0.0.8", "192.168.1.9", "1.1.1.1, 192.168.1.9", false);
    try testing.expectEqualStrings("10.0.0.8", off.client);
    try testing.expect(off.proxy == null);

    const via_xff = resolveClientAddr("10.0.0.8", null, "1.1.1.1, 192.168.1.9", true);
    try testing.expectEqualStrings("192.168.1.9", via_xff.client);
    try testing.expectEqualStrings("10.0.0.8", via_xff.proxy.?);

    const via_real = resolveClientAddr("10.0.0.8", "192.168.1.9", "1.1.1.1, 10.0.0.8", true);
    try testing.expectEqualStrings("192.168.1.9", via_real.client);
    try testing.expectEqualStrings("10.0.0.8", via_real.proxy.?);
}

test "authenticateRequest: untrusted proxy is rejected, trusted proxy is accepted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();
    const client = try parseIp("192.168.1.9");
    const proxy = try parseIp("10.0.0.8");
    const only_client = [_]IpAddress{client};
    ctx.trusted = .{ .ips = &only_client };
    for ([_]bool{ true, false }) |required| {
        const blocked = authenticateRequest(&ctx, a, .HTTP, .{
            .remote_ip = "192.168.1.9",
            .proxy_ip = "10.0.0.8",
        }, required);
        try testing.expect(blocked == .unauthorized);
    }

    const both = [_]IpAddress{ client, proxy };
    ctx.trusted = .{ .ips = &both };
    for ([_]bool{ true, false }) |required| {
        const allowed = authenticateRequest(&ctx, a, .HTTP, .{
            .remote_ip = "192.168.1.9",
            .proxy_ip = "10.0.0.8",
        }, required);
        try testing.expect(allowed == .user);
        try testing.expectEqualStrings(trusted_user, allowed.user);
    }
}

test "authenticateRequest: invalid api key → unauthorized" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();
    const out = authenticateRequest(&ctx, a, .HTTP, .{ .api_key = "deadbeef", .remote_ip = "8.8.8.8" }, true);
    try testing.expect(out == .unauthorized);
}

test "info: shape matches Moonraker" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();
    const info = try handleInfo(@ptrCast(&ctx), .null, a);
    try testing.expectEqualStrings("moonraker", info.object.get("default_source").?.string);
    // Exact values, not types: an inverted login_required (auth bypass signal
    // to clients) or an emptied available_sources would pass == .bool/.array.
    // mkCtx: force_logins defaults false, no users; anon .null params: untrusted.
    const sources = info.object.get("available_sources").?.array.items;
    try testing.expectEqual(@as(usize, 1), sources.len);
    try testing.expectEqualStrings("moonraker", sources[0].string);
    try testing.expectEqual(false, info.object.get("login_required").?.bool);
    try testing.expectEqual(false, info.object.get("trusted").?.bool);
}

test "login: source folds like Python str.lower without byte truncation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();
    _ = try handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"alice\",\"password\":\"hunter2\"}"), a);
    // U+212A KELVIN SIGN lowercases to "k" in Python str.lower(), so this
    // source is "moonraker" and must authenticate.
    const kelvin = try handleLogin(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"alice\",\"password\":\"hunter2\",\"source\":\"MOONRA\\u212aER\"}"), a);
    try testing.expectEqualStrings("user_logged_in", kelvin.object.get("action").?.string);
    // Overlong sources must not be byte-truncated into a valid one.
    try testing.expectError(error.InvalidSource, handleLogin(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"alice\",\"password\":\"hunter2\",\"source\":\"moonrakerxxxxxxxxxxxxxxx\"}"),
        a,
    ));
}

test "user GET: no current user → all null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();
    const res = try handleUserGet(@ptrCast(&ctx), .null, a);
    try testing.expect(res.object.get("username").? == .null);
}

test "registerAuthorization wires routes + jsonrpc methods" {
    const alloc = testing.allocator;
    const jsonrpc = @import("../jsonrpc.zig");
    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();

    var mem = MemStore.init(alloc);
    defer mem.deinit();
    var ctx = try mkCtx(alloc, &mem);
    defer ctx.deinit();

    try registerAuthorization(&reg, &ctx);

    try testing.expect(reg.lookup(.POST, "/access/login") != null);
    try testing.expect(reg.lookup(.POST, "/access/logout") != null);
    try testing.expect(reg.lookup(.POST, "/access/refresh_jwt") != null);
    try testing.expect(reg.lookup(.GET, "/access/user") != null);
    try testing.expect(reg.lookup(.POST, "/access/user") != null);
    try testing.expect(reg.lookup(.DELETE, "/access/user") != null);
    try testing.expect(reg.lookup(.GET, "/access/users/list") != null);
    try testing.expect(reg.lookup(.POST, "/access/user/password") != null);
    try testing.expect(reg.lookup(.GET, "/access/api_key") != null);
    try testing.expect(reg.lookup(.POST, "/access/api_key") != null);
    try testing.expect(reg.lookup(.GET, "/access/oneshot_token") != null);
    try testing.expect(reg.lookup(.GET, "/access/info") != null);

    try testing.expect(d.methods.get("access.login") != null);
    try testing.expect(d.methods.get("access.logout") != null);
    try testing.expect(d.methods.get("access.refresh_jwt") != null);
    try testing.expect(d.methods.get("access.get_user") != null);
    try testing.expect(d.methods.get("access.post_user") != null);
    try testing.expect(d.methods.get("access.delete_user") != null);
    try testing.expect(d.methods.get("access.user") == null); // renamed
    try testing.expect(d.methods.get("access.users.list") != null);
    try testing.expect(d.methods.get("access.user.password") != null);
    try testing.expect(d.methods.get("access.get_api_key") != null);
    try testing.expect(d.methods.get("access.post_api_key") != null);
    try testing.expect(d.methods.get("access.oneshot_token") != null);
    try testing.expect(d.methods.get("access.info") != null);
}

test "horizontal escalation: regular user cannot administer other accounts or the api key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();

    _ = try handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"alice\",\"password\":\"secret\"}"), a);
    _ = try handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"bob\",\"password\":\"secret\"}"), a);

    // A regular user (bob) minting a new account is denied.
    try testing.expectError(error.Forbidden, handleUserPost(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"mallory\",\"password\":\"p\",\"_current_user\":\"bob\"}"),
        a,
    ));
    try testing.expect(ctx.users.getPtr("mallory") == null);

    // A regular user deleting another account, or themselves, is denied.
    try testing.expectError(error.Forbidden, handleUserDelete(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"alice\",\"_current_user\":\"bob\"}"),
        a,
    ));
    try testing.expectError(error.Forbidden, handleUserDelete(
        @ptrCast(&ctx),
        try mkParams(a, "{\"username\":\"bob\",\"_current_user\":\"bob\"}"),
        a,
    ));
    try testing.expect(ctx.users.getPtr("alice") != null);
    try testing.expect(ctx.users.getPtr("bob") != null);

    // A regular user cannot read or rotate the global API key.
    try testing.expectError(error.Forbidden, handleGetApiKey(
        @ptrCast(&ctx),
        try mkParams(a, "{\"_current_user\":\"bob\"}"),
        a,
    ));
    try testing.expectError(error.Forbidden, handlePostApiKey(
        @ptrCast(&ctx),
        try mkParams(a, "{\"_current_user\":\"bob\"}"),
        a,
    ));

    // A regular user cannot enumerate other accounts (object-level read
    // miss: the list leaks every username/source/created_on).
    try testing.expectError(error.Forbidden, handleUsersList(
        @ptrCast(&ctx),
        try mkParams(a, "{\"_current_user\":\"bob\"}"),
        a,
    ));

    // The reserved principals still can.
    _ = try handleUsersList(@ptrCast(&ctx), try mkParams(a, "{\"_current_user\":\"_TRUSTED_USER_\"}"), a);
    _ = try handleUsersList(@ptrCast(&ctx), try mkParams(a, "{\"_current_user\":\"_API_KEY_USER_\"}"), a);
    _ = try handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"mallory\",\"password\":\"p\",\"_current_user\":\"_TRUSTED_USER_\"}"), a);
    try testing.expect(ctx.users.getPtr("mallory") != null);
    _ = try handleGetApiKey(@ptrCast(&ctx), try mkParams(a, "{\"_current_user\":\"_API_KEY_USER_\"}"), a);
    _ = try handlePostApiKey(@ptrCast(&ctx), try mkParams(a, "{\"_current_user\":\"_API_KEY_USER_\"}"), a);
    const deleted = try handleUserDelete(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"mallory\",\"_current_user\":\"_TRUSTED_USER_\"}"), a);
    try testing.expectEqualStrings("user_deleted", deleted.object.get("action").?.string);
    try testing.expect(ctx.users.getPtr("mallory") == null);
}

test "oneshot token: only reserved principals may mint; absent identity denied" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mem = MemStore.init(a);
    defer mem.deinit();
    var ctx = try mkCtx(a, &mem);
    defer ctx.deinit();
    _ = try handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"bob\",\"password\":\"secret\"}"), a);

    // A regular user minting a token bound to their own name is denied:
    // presented later, it would authenticate as that user.
    try testing.expectError(error.Forbidden, handleOneshot(
        @ptrCast(&ctx),
        try mkParams(a, "{\"_current_user\":\"bob\",\"_remote_ip\":\"127.0.0.1\"}"),
        a,
    ));
    try testing.expectEqual(@as(usize, 0), ctx.oneshot.items.len);
    // No injected identity must not silently gain the API-user principal.
    try testing.expectError(error.Forbidden, handleOneshot(
        @ptrCast(&ctx),
        try mkParams(a, "{\"_remote_ip\":\"127.0.0.1\"}"),
        a,
    ));
    try testing.expectEqual(@as(usize, 0), ctx.oneshot.items.len);

    _ = try handleOneshot(@ptrCast(&ctx), try mkParams(a, "{\"_current_user\":\"_API_KEY_USER_\",\"_remote_ip\":\"127.0.0.1\"}"), a);
    _ = try handleOneshot(@ptrCast(&ctx), try mkParams(a, "{\"_current_user\":\"_TRUSTED_USER_\",\"_remote_ip\":\"127.0.0.1\"}"), a);
    try testing.expectEqual(@as(usize, 2), ctx.oneshot.items.len);
}

test "login auth_required=false on the route" {
    const alloc = testing.allocator;
    const jsonrpc = @import("../jsonrpc.zig");
    var d = jsonrpc.Dispatcher.init(alloc);
    defer d.deinit();
    var reg = Registry.init(alloc, &d);
    defer reg.deinit();
    var mem = MemStore.init(alloc);
    defer mem.deinit();
    var ctx = try mkCtx(alloc, &mem);
    defer ctx.deinit();
    try registerAuthorization(&reg, &ctx);
    try testing.expect(!reg.lookup(.POST, "/access/login").?.auth_required);
    try testing.expect(!reg.lookup(.GET, "/access/info").?.auth_required);
    try testing.expect(reg.lookup(.POST, "/access/logout").?.auth_required);
}

// --- Fuzz tests ---

test "fuzz decodeJwt: arbitrary tokens never crash" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [128]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const n = @as(usize, buf[0]) % buf.len;
            // Build a token-ish string from a safe alphabet incl '.'.
            const alphabet = "ABCdef012._-";
            var tbuf: [129]u8 = undefined;
            var len: usize = 0;
            for (buf[0..n]) |b| {
                tbuf[len] = alphabet[b % alphabet.len];
                len += 1;
            }
            var seed: [32]u8 = undefined;
            @memset(&seed, 0xA5);
            const kp = Ed25519.KeyPair.generateDeterministic(seed) catch return;
            _ = decodeJwt(a, tbuf[0..len], kp.public_key, .access, "iss", 1000, true) catch {};
        }
    }.run, .{});
}

test "fuzz hashPassword: never crashes; deterministic" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const n = @as(usize, buf[0]) % buf.len;
            const h1 = hashPassword(buf[0..n], "saltsalt");
            const h2 = hashPassword(buf[0..n], "saltsalt");
            try testing.expectEqualStrings(&h1, &h2);
        }
    }.run, .{});
}

test "fuzz authenticateRequest: arbitrary creds never crash" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(a);
            defer mem.deinit();
            var ctx = AuthCtx.init(a, testing.io, mem.dataStore(), "http://test:7125") catch return;
            defer ctx.deinit();

            var buf: [96]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const alphabet = "ABCdef0123.-_ ";
            var tbuf: [96]u8 = undefined;
            for (buf, 0..) |b, i| tbuf[i] = alphabet[b % alphabet.len];
            const split = buf[0] % 32;
            const creds = RequestCreds{
                .jwt = tbuf[0..split],
                .oneshot = tbuf[split..@min(split + 16, tbuf.len)],
                .api_key = tbuf[0..@min(32, tbuf.len)],
                .remote_ip = "127.0.0.1",
            };
            _ = authenticateRequest(&ctx, a, .HTTP, creds, (buf[1] & 1) == 0);
        }
    }.run, .{});
}

test "fuzz auth handlers: arbitrary params never crash and replies stay serializable" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var mem = MemStore.init(testing.allocator);
            defer mem.deinit();
            var ctx = try mkCtx(testing.allocator, &mem);
            defer ctx.deinit();

            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);

            const seeded = handleUserPost(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"alice\",\"password\":\"secret\"}"), a) catch return;
            const seeded_token = seeded.object.get("token").?.string;

            const alphabet = "abcXYZ019._- /\x00\xff\u{85}\u{202e}";
            var fbuf: [48]u8 = undefined;
            for (buf[0..fbuf.len], 0..) |b, i| fbuf[i] = alphabet[b % alphabet.len];
            const flen = buf[0] % (fbuf.len + 1);
            const field = fbuf[0..flen];

            var params: std.json.ObjectMap = .empty;
            try params.put(a, "username", .{ .string = if (buf[1] & 1 == 0) "alice" else field });
            try params.put(a, "password", .{ .string = if (buf[2] & 1 == 0) "secret" else field });
            try params.put(a, "new_password", .{ .string = field });
            try params.put(a, "refresh_token", .{ .string = seeded_token });
            try params.put(a, "_current_user", switch (buf[3] % 4) {
                0 => .{ .string = "alice" },
                1 => .{ .string = field },
                2 => .{ .integer = @intCast(buf[4]) },
                else => .null,
            });
            try params.put(a, "_remote_ip", switch (buf[5] % 3) {
                0 => .{ .string = "127.0.0.1" },
                1 => .{ .string = field },
                else => .{ .bool = true },
            });
            try params.put(a, "_method", switch (buf[6] % 3) {
                0 => .{ .string = "POST" },
                1 => .{ .string = field },
                else => .{ .integer = @intCast(buf[7]) },
            });
            if (buf[8] & 1 == 0) _ = params.orderedRemove("username");
            if (buf[9] & 1 == 0) _ = params.orderedRemove("password");

            const v: std.json.Value = .{ .object = params };

            const handlers = [_]*const fn (*anyopaque, std.json.Value, std.mem.Allocator) anyerror!std.json.Value{
                handleLogin,          handleLogout,    handleRefreshJwt, handleInfo,
                handleUserGet,        handleUserPost,  handleUserDelete, handleUsersList,
                handlePasswordReset,  handleGetApiKey, handlePostApiKey, handleOneshot,
                handleApiKeyDispatch,
            };
            for (handlers) |h| {
                if (h(@ptrCast(&ctx), v, a)) |result| {
                    const text = std.json.Stringify.valueAlloc(a, result, .{}) catch continue;
                    const parsed = std.json.parseFromSlice(std.json.Value, a, text, .{}) catch return error.TestUnexpectedResult;
                    _ = parsed;
                } else |_| {}
            }
            for (handlers) |h| {
                _ = h(@ptrCast(&ctx), .null, a) catch {};
            }
            if (ctx.users.getPtr("alice") != null) {
                const login = handleLogin(@ptrCast(&ctx), try mkParams(a, "{\"username\":\"alice\",\"password\":\"secret\"}"), a) catch null;
                if (login) |l| {
                    const tok = l.object.get("token").?.string;
                    try testing.expectEqualStrings("alice", validateJwt(&ctx, a, tok).?);
                }
            }
        }
    }.run, .{});
}

test "fuzz resolveClientAddr: forwarded headers never crash and keep proxy semantics" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var buf: [128]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const alphabet = "0123456789abcdef.:, \t\x00\xff";
            var fbuf: [129]u8 = undefined;
            for (buf, 0..) |b, i| fbuf[i] = alphabet[b % alphabet.len];
            const n = buf[0] % fbuf.len;
            const xff = fbuf[0..n];
            const real_ip = fbuf[n..];
            const use_x = (buf[1] & 1) == 0;
            const out = resolveClientAddr("10.0.0.8", real_ip, xff, use_x);
            const hop = lastForwardedHop(xff);
            try testing.expect(out.client.len == 0 or std.mem.eql(u8, out.client, "10.0.0.8") or std.mem.find(u8, xff, out.client) != null or std.mem.find(u8, real_ip, out.client) != null);
            if (use_x and !std.mem.eql(u8, out.client, "10.0.0.8")) {
                try testing.expectEqualStrings("10.0.0.8", out.proxy.?);
            } else {
                try testing.expect(out.proxy == null);
            }
            try testing.expect(std.mem.findScalar(u8, hop, ',') == null);
            try testing.expect(hop.len == 0 or (hop[0] != ' ' and hop[0] != '\t' and hop[hop.len - 1] != ' ' and hop[hop.len - 1] != '\t'));
            const stripped = stripBearer(xff);
            try testing.expect(std.mem.eql(u8, stripped, xff) or (std.mem.startsWith(u8, xff, "Bearer ") and std.mem.eql(u8, stripped, xff["Bearer ".len..])));
        }
    }.run, .{});
}

test "fuzz jwtKid: crafted headers yield only the encoded kid or null" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var buf: [96]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            const n = buf[0] % buf.len;
            var token_buf: [288]u8 = undefined;
            var token: []const u8 = undefined;
            if (buf[1] & 1 == 0) {
                var hdr: [176]u8 = undefined;
                const hdr_len = @min(n, hdr.len - 16);
                const prefix = "{\"kid\":\"";
                const hex_len = hdr_len / 2 * 2;
                if (prefix.len + hex_len + 2 > hdr.len) return;
                @memcpy(hdr[0..prefix.len], prefix);
                const hexdigits = "0123456789abcdef";
                for (buf[2..][0 .. hex_len / 2], 0..) |b, i| {
                    hdr[prefix.len + i * 2] = hexdigits[b >> 4];
                    hdr[prefix.len + i * 2 + 1] = hexdigits[b & 15];
                }
                hdr[prefix.len + hex_len] = '"';
                hdr[prefix.len + hex_len + 1] = '}';
                const header_json = hdr[0 .. prefix.len + hex_len + 2];
                const enc_len = b64url.Encoder.calcSize(header_json.len);
                if (enc_len + 2 > token_buf.len) return;
                _ = b64url.Encoder.encode(token_buf[0..enc_len], header_json);
                token_buf[enc_len] = '.';
                token_buf[enc_len + 1] = 'x';
                token = token_buf[0 .. enc_len + 2];
            } else {
                const alphabet = "ABCdef012._-+/= \x00\xff";
                var tbuf: [97]u8 = undefined;
                for (buf, 0..) |b, i| tbuf[i] = alphabet[b % alphabet.len];
                token = tbuf[0..n];
            }
            const kid = jwtKid(a, token);
            if (kid) |k| {
                const first_dot = std.mem.findScalar(u8, token, '.').?;
                const decoded = b64urlDecodeAlloc(a, token[0..first_dot]) catch unreachable;
                try testing.expect(std.mem.find(u8, decoded, k) != null);
                try testing.expectEqualStrings(k, jwtKid(a, token).?);
            }
        }
    }.run, .{});
}

test "fuzz base32Encode: never overruns; only alphabet chars" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) anyerror!void {
            var data: [20]u8 = undefined;
            smith.bytesWithHash(&data, 0);
            var out: [32]u8 = undefined;
            const e = base32Encode(&out, &data);
            try testing.expectEqual(@as(usize, 32), e.len);
            for (e) |ch| {
                const ok = (ch >= 'A' and ch <= 'Z') or (ch >= '2' and ch <= '7');
                try testing.expect(ok);
            }
        }
    }.run, .{});
}

test "trusted domain configuration matches resolved hosts and expires" {
    var mem = MemStore.init(testing.allocator);
    defer mem.deinit();
    var ctx = try mkCtx(testing.allocator, &mem);
    defer ctx.deinit();
    try ctx.setTrustedClients("Printer.local 192.0.2.1");
    const domains = ctx.domains.?;
    domains.lookup = struct {
        fn run(_: std.Io, ip: IpAddress, buf: []u8) ![]const u8 {
            if (ip.ip4.bytes[3] == 42) return std.mem.print(buf, "{s}", .{"PRINTER.local."});
            return error.Timeout;
        }
    }.run;
    ctx.resolvePeer("192.0.2.42");
    try testing.expect(ctx.trustedPeer(try parseIp("192.0.2.42")));
    domains.cache[0].expires = 0;
    try testing.expect(!ctx.trustedPeer(try parseIp("192.0.2.42")));
    ctx.resolvePeer("192.0.2.33");
    try testing.expect(!ctx.trustedPeer(try parseIp("192.0.2.33")));
    try testing.expect(ctx.trustedPeer(try parseIp("192.0.2.1")));
    try ctx.setTrustedClients("");
    try testing.expect(ctx.domains == null);
}

test "fuzz trusted domain parsing and bounded resolver cache" {
    try testing.fuzz({}, struct {
        fn run(_: void, smith: *testing.Smith) !void {
            var buf: [64]u8 = undefined;
            smith.bytesWithHash(&buf, 0);
            _ = parseTrustedEntry(&buf) catch {};
            var cache = Domains{};
            const peer = try parseIp("192.0.2.1");
            const i = smith.valueRangeAtMostWithHash(u8, 0, 31, 1);
            cache.cache[i] = .{ .ip = peer, .allowed = true, .expires = 1 };
            try testing.expectEqual(@as(?bool, true), cache.cached(peer, 0));
            try testing.expectEqual(@as(?bool, null), cache.cached(peer, 1));
        }
    }.run, .{});
}
