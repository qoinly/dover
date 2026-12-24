// PEM/DER helpers for the crypto signing functions: `to_der` decodes a PEM block, the rest walk
// std's DER parser to pull key material out of PKCS#1, PKCS#8, SEC1 and SPKI structures.

const std = @import("std");

pub const der = std.crypto.Certificate.der;
pub const Element = der.Element;

pub const Error = error{ BadPem, BadDer };

// The DER bytes of a PEM block (any label), decoded into `arena`.
pub fn to_der(arena: std.mem.Allocator, pem: []const u8) ![]const u8 {
    const begin = std.mem.indexOf(u8, pem, "-----BEGIN") orelse return Error.BadPem;
    const nl = std.mem.indexOfScalarPos(u8, pem, begin, '\n') orelse return Error.BadPem;
    const end = std.mem.indexOfPos(u8, pem, nl, "-----END") orelse return Error.BadPem;
    const body = pem[nl..end];
    const packed_b64 = try arena.alloc(u8, body.len);
    defer std.crypto.secureZero(u8, packed_b64); // the block may be a private key
    var k: usize = 0;
    for (body) |ch| if (!std.ascii.isWhitespace(ch)) {
        packed_b64[k] = ch;
        k += 1;
    };
    const dec = std.base64.standard.Decoder;
    const n = dec.calcSizeForSlice(packed_b64[0..k]) catch return Error.BadPem;
    const out = try arena.alloc(u8, n);
    dec.decode(out, packed_b64[0..k]) catch {
        std.crypto.secureZero(u8, out);
        return Error.BadPem;
    };
    return out;
}

// Parse the element at `index`; `child` parses the first element inside a container, `next` the
// sibling after `el`. `bytes_of` is an element's raw content. std's Element.parse trusts the
// lengths it reads, so this one checks the header and the content fit in `bytes` first: a key
// pasted into a script can be anything.
pub fn at(bytes: []const u8, index: u32) Error!Element {
    if (bytes.len > std.math.maxInt(u32)) return Error.BadDer;
    if (index > bytes.len or bytes.len - index < 2) return Error.BadDer;
    var i: usize = index + 2;
    var len: usize = bytes[index + 1];
    if (len & 0x80 != 0) {
        const n = len & 0x7f;
        if (n == 0 or n > 4 or bytes.len - i < n) return Error.BadDer;
        len = 0;
        for (bytes[i..][0..n]) |b| len = (len << 8) | b;
        i += n;
    }
    if (bytes.len - i < len) return Error.BadDer;
    return .{
        .identifier = @bitCast(bytes[index]),
        .slice = .{ .start = @intCast(i), .end = @intCast(i + len) },
    };
}
pub fn child(bytes: []const u8, el: Element) Error!Element {
    return at(bytes, el.slice.start);
}
pub fn next(bytes: []const u8, el: Element) Error!Element {
    return at(bytes, el.slice.end);
}
pub fn bytes_of(bytes: []const u8, el: Element) []const u8 {
    return bytes[el.slice.start..el.slice.end];
}

// A DER INTEGER's magnitude with any leading 0x00 sign byte stripped (RSA moduli/exponents are
// unsigned but DER-encoded with a leading zero when the high bit is set).
pub fn uint_of(bytes: []const u8, el: Element) []const u8 {
    var v = bytes_of(bytes, el);
    while (v.len > 1 and v[0] == 0) v = v[1..];
    return v;
}

test "a DER length past the end of the bytes is refused, not read" {
    const short = [_]u8{ 0x30, 0x05, 0x02, 0x01 }; // SEQUENCE claims 5 bytes, 2 follow
    try std.testing.expectError(Error.BadDer, at(&short, 0));
    const long_len = [_]u8{ 0x30, 0x84, 0xff, 0xff, 0xff, 0xff, 0x00 };
    try std.testing.expectError(Error.BadDer, at(&long_len, 0));
    const cut_len = [_]u8{ 0x30, 0x82, 0x01 }; // two length bytes announced, one present
    try std.testing.expectError(Error.BadDer, at(&cut_len, 0));
    try std.testing.expectError(Error.BadDer, at(&short, 4));
    try std.testing.expectError(Error.BadDer, at(&short, 9));
    const ok = [_]u8{ 0x30, 0x03, 0x02, 0x01, 0x07 };
    const seq = try at(&ok, 0);
    const int = try child(&ok, seq);
    try std.testing.expectEqualSlices(u8, &.{0x07}, bytes_of(&ok, int));
    try std.testing.expectError(Error.BadDer, next(&ok, int));
}

test "a PEM body that fails to decode leaves no decoded bytes behind" {
    var mem: [512]u8 = undefined;
    @memset(&mem, 0);
    var fba = std.heap.FixedBufferAllocator.init(&mem);
    const bad = "-----BEGIN PRIVATE KEY-----\nMDQCAQAwCwYJYIZIAWUDBAMRBCKAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZ\nGhscHR4%\n-----END PRIVATE KEY-----";
    try std.testing.expectError(Error.BadPem, to_der(fba.allocator(), bad));
    for (mem[0..fba.end_index]) |b| try std.testing.expectEqual(@as(u8, 0), b);
}
