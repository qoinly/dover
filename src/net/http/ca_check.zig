// The CA check Zig's std leaves out of chain building: std's `Certificate.Parsed.verify` only
// matches the issuer name, the dates and the signature, so any leaf certificate could sign a
// certificate for another host and still verify. Every certificate that signs another one in a
// server's chain goes through `require_ca` first (RFC 5280 4.2.1.9 and 4.2.1.3).

const std = @import("std");
const Certificate = std.crypto.Certificate;
const der = Certificate.der;

pub const Error = error{
    CertificateIssuerNotCa,
    CertificatePathTooLong,
    CertificateIssuerCannotSign,
    CertificateFieldHasInvalidLength,
};

const OID_BASIC_CONSTRAINTS = [_]u8{ 0x55, 0x1D, 0x13 };
const OID_KEY_USAGE = [_]u8{ 0x55, 0x1D, 0x0F };
const KEY_CERT_SIGN: u8 = 0x04; // bit 5 of the first KeyUsage byte

// `issuer` signed a certificate in the chain, with `below` CA certificates between it and the
// leaf (0 when it signed the leaf itself). It must say it is a CA, allow a path that long, and,
// when it limits its key's use, allow signing certificates.
pub fn require_ca(issuer: Certificate.Parsed, below: usize) Error!void {
    const bytes = issuer.certificate.buffer;
    const cert = try child(bytes, issuer.certificate.index, @intCast(bytes.len));
    const tbs = try child(bytes, cert.slice.start, cert.slice.end);

    var ca = false;
    var path_len: ?u64 = null;
    var key_usage: ?u8 = null;

    var i = tbs.slice.start;
    while (i < tbs.slice.end) {
        const field = try child(bytes, i, tbs.slice.end);
        i = field.slice.end;
        // extensions [3] EXPLICIT SEQUENCE OF Extension
        if (field.identifier.class != .context_specific or @backingInt(field.identifier.tag) != 3) continue;
        const list = try child(bytes, field.slice.start, field.slice.end);
        var e = list.slice.start;
        while (e < list.slice.end) {
            const ext = try child(bytes, e, list.slice.end);
            e = ext.slice.end;
            const oid = try child(bytes, ext.slice.start, ext.slice.end);
            var v = try child(bytes, oid.slice.end, ext.slice.end);
            if (v.identifier.tag == .boolean) v = try child(bytes, v.slice.end, ext.slice.end); // critical
            const id = bytes[oid.slice.start..oid.slice.end];
            if (std.mem.eql(u8, id, &OID_BASIC_CONSTRAINTS)) {
                // SEQUENCE { cA BOOLEAN DEFAULT FALSE, pathLenConstraint INTEGER OPTIONAL }
                const seq = try child(bytes, v.slice.start, v.slice.end);
                var j = seq.slice.start;
                while (j < seq.slice.end) {
                    const item = try child(bytes, j, seq.slice.end);
                    j = item.slice.end;
                    const body = bytes[item.slice.start..item.slice.end];
                    switch (item.identifier.tag) {
                        .boolean => ca = body.len == 1 and body[0] != 0,
                        .integer => path_len = try unsigned(body),
                        else => {},
                    }
                }
            } else if (std.mem.eql(u8, id, &OID_KEY_USAGE)) {
                // BIT STRING: one byte of unused bits, then the bits, highest first
                const bits = try child(bytes, v.slice.start, v.slice.end);
                const body = bytes[bits.slice.start..bits.slice.end];
                key_usage = if (body.len >= 2) body[1] else 0;
            }
        }
    }

    // A certificate with no basicConstraints (any v1 certificate too) is not a CA.
    if (!ca) return error.CertificateIssuerNotCa;
    if (path_len) |n| if (below > n) return error.CertificatePathTooLong;
    if (key_usage) |ku| if (ku & KEY_CERT_SIGN == 0) return error.CertificateIssuerCannotSign;
}

// The element at `index`, refused unless it lies wholly inside `end` (std's parser trusts the
// lengths it reads).
fn child(bytes: []const u8, index: u32, end: u32) Error!der.Element {
    if (end > bytes.len or index >= end or end - index < 2) return error.CertificateFieldHasInvalidLength;
    // std reads up to four long-form length bytes before any check; they must lie inside too.
    const len_byte = bytes[index + 1];
    // The length is read here first as well, so std's `start + length` can't overflow.
    var head: u32 = 2;
    var length: u64 = len_byte;
    if (len_byte & 0x80 != 0) {
        const n = len_byte & 0x7f;
        if (n == 0 or n > 4 or end - index < 2 + @as(u32, n)) return error.CertificateFieldHasInvalidLength;
        head += n;
        length = 0;
        for (bytes[index + 2 ..][0..n]) |b| length = (length << 8) | b;
    }
    if (length > end - index - head) return error.CertificateFieldHasInvalidLength;
    const el = try der.Element.parse(bytes, index);
    if (el.slice.start > el.slice.end or el.slice.end > end) return error.CertificateFieldHasInvalidLength;
    return el;
}

fn unsigned(body: []const u8) Error!u64 {
    if (body.len == 0 or body.len > 8 or body[0] & 0x80 != 0) return error.CertificateFieldHasInvalidLength;
    var n: u64 = 0;
    for (body) |b| n = (n << 8) | b;
    return n;
}

const testing = std.testing;

fn parsed(comptime name: []const u8) !Certificate.Parsed {
    const bytes = @embedFile("testdata/ca_check/" ++ name ++ ".der");
    return (Certificate{ .buffer = bytes, .index = 0 }).parse();
}

test "ca_check: a root and an intermediate CA may sign" {
    try require_ca(try parsed("root"), 0);
    try require_ca(try parsed("root"), 5); // no path length limit
    try require_ca(try parsed("inter"), 0);
}

test "ca_check: a leaf can't sign a certificate for another host" {
    const leaf = try parsed("leaf");
    const forged = try parsed("forged");
    // std alone accepts the forgery: the names match and the leaf's key signed it.
    try forged.verify(leaf, 1_800_000_000);
    try testing.expectError(error.CertificateIssuerNotCa, require_ca(leaf, 0));
}

test "ca_check: no basicConstraints means not a CA" {
    try testing.expectError(error.CertificateIssuerNotCa, require_ca(try parsed("no_bc"), 0));
}

test "ca_check: pathLen 0 allows the leaf only" {
    try testing.expectError(error.CertificatePathTooLong, require_ca(try parsed("inter"), 1));
}

test "ca_check: a CA whose key usage leaves out keyCertSign can't sign" {
    try testing.expectError(error.CertificateIssuerCannotSign, require_ca(try parsed("noku"), 0));
}

test "ca_check: truncated input is refused, not read past" {
    const bytes = @embedFile("testdata/ca_check/inter.der");
    var buf: [bytes.len]u8 = bytes.*;
    const p = try (Certificate{ .buffer = &buf, .index = 0 }).parse();
    var cut = p;
    cut.certificate.buffer = buf[0 .. buf.len - 40];
    try testing.expectError(error.CertificateFieldHasInvalidLength, require_ca(cut, 0));
}

test "ca_check: a long-form length at the very end is refused before its bytes are read" {
    // A SEQUENCE claiming a 4-byte length with none of those bytes present.
    const bytes = [_]u8{ 0x30, 0x84 };
    try testing.expectError(error.CertificateFieldHasInvalidLength, child(&bytes, 0, bytes.len));
    const zero_len = [_]u8{ 0x30, 0x80, 0x00, 0x00 };
    try testing.expectError(error.CertificateFieldHasInvalidLength, child(&zero_len, 0, zero_len.len));
    const five = [_]u8{ 0x30, 0x85, 0, 0, 0, 0, 1 };
    try testing.expectError(error.CertificateFieldHasInvalidLength, child(&five, 0, five.len));
    // A length that would wrap std's u32 sum is refused here first.
    const huge = [_]u8{ 0x30, 0x84, 0xff, 0xff, 0xff, 0xff };
    try testing.expectError(error.CertificateFieldHasInvalidLength, child(&huge, 0, huge.len));
}

test "ca_check: a length that fits exactly is read" {
    const empty = [_]u8{ 0x30, 0x81, 0x00 };
    const el = try child(&empty, 0, empty.len);
    try testing.expectEqual(@as(u32, 3), el.slice.start);
    try testing.expectEqual(@as(u32, 3), el.slice.end);
}
