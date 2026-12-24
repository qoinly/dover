const std = @import("std");

// Server trust on iOS. An app's sandbox holds no root store to load, and the system's own
// evaluation is the right authority anyway: SecTrust builds the path from the chain the
// server sent, applies the SSL policy for the host, the device's trust store (with any
// roots the user installed) and Apple's own rules (validity, distrusted CAs).
// Nothing is cached here; the system keeps its own results. It runs on the request's worker
// thread, since an evaluation may fetch a missing intermediate or a revocation status.
pub fn verify(chain: []const []const u8, host: []const u8) bool {
    std.debug.assert(chain.len > 0);
    std.debug.assert(MAX_CHAIN > 0);
    // Checked, not asserted: `certs` below is a fixed array and the caller is network-fed.
    if (chain.len > MAX_CHAIN) return false;
    if (host.len == 0) return false; // a host is what the policy checks the leaf against
    var certs: [MAX_CHAIN]CFTypeRef = undefined;
    var made: usize = 0;
    defer for (certs[0..made]) |c| CFRelease(c);
    for (chain) |der| {
        certs[made] = certificate(der) orelse return false;
        made += 1;
    }
    const array = CFArrayCreate(null, &certs, @intCast(made), &kCFTypeArrayCallBacks) orelse
        return false;
    defer CFRelease(array);
    return evaluate(array, host);
}

// The TLS client hands over at most this many (it cuts a longer chain).
pub const MAX_CHAIN = 8;

fn certificate(der: []const u8) CFTypeRef {
    std.debug.assert(der.len > 0);
    std.debug.assert(der.len <= std.math.maxInt(u24)); // a TLS certificate entry's limit
    const data = CFDataCreate(null, der.ptr, @intCast(der.len)) orelse return null;
    defer CFRelease(data);
    return SecCertificateCreateWithData(null, data);
}

fn evaluate(certs: CFTypeRef, host: []const u8) bool {
    std.debug.assert(certs != null);
    std.debug.assert(host.len > 0);
    const name = CFStringCreateWithBytes(null, host.ptr, @intCast(host.len), UTF8, 0) orelse
        return false;
    defer CFRelease(name);
    const policy = SecPolicyCreateSSL(1, name) orelse return false; // 1: a server's chain
    defer CFRelease(policy);
    var trust: CFTypeRef = null;
    if (SecTrustCreateWithCertificates(certs, policy, &trust) != 0) return false;
    const t = trust orelse return false;
    defer CFRelease(t);
    return SecTrustEvaluateWithError(t, null) != 0;
}

const CFTypeRef = ?*const anyopaque;
const CFIndex = c_long;
const UTF8: u32 = 0x0800_0100;

extern "c" var kCFTypeArrayCallBacks: anyopaque;
extern "c" fn CFRelease(cf: CFTypeRef) void;
extern "c" fn CFDataCreate(alloc: CFTypeRef, bytes: [*]const u8, len: CFIndex) CFTypeRef;
extern "c" fn CFArrayCreate(
    alloc: CFTypeRef,
    values: [*]const CFTypeRef,
    count: CFIndex,
    callbacks: *const anyopaque,
) CFTypeRef;
extern "c" fn CFStringCreateWithBytes(
    alloc: CFTypeRef,
    bytes: [*]const u8,
    len: CFIndex,
    encoding: u32,
    is_external: u8,
) CFTypeRef;
extern "c" fn SecCertificateCreateWithData(alloc: CFTypeRef, data: CFTypeRef) CFTypeRef;
extern "c" fn SecPolicyCreateSSL(server: u8, hostname: CFTypeRef) CFTypeRef;
extern "c" fn SecTrustCreateWithCertificates(certs: CFTypeRef, policies: CFTypeRef, trust: *CFTypeRef) i32;
extern "c" fn SecTrustEvaluateWithError(trust: CFTypeRef, err: ?*CFTypeRef) u8;
