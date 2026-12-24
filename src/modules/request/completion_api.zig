const std = @import("std");
const template = @import("../../scripting/template.zig");

// What the script editor offers: the dover.* API the runtime registers (scripting/prelude.js and
// scripting/lib/*), the JavaScript builtins talas supports, and keywords. The tests below run the
// real engine and fail when a registered member has no item here, or when a listed builtin is
// missing from talas, so this list can't drift from the runtime.

pub const Kind = enum { object, function, property, keyword, local };

pub const Item = struct {
    label: []const u8,
    kind: Kind,
    detail: []const u8 = "", // signature, shown muted after the label
    doc: []const u8 = "", // one-liner in the side panel
    post_only: bool = false, // only meaningful after the response exists; hidden pre-request
};

fn obj(label: []const u8, doc: []const u8) Item {
    return .{ .label = label, .kind = .object, .doc = doc };
}
fn func(label: []const u8, detail: []const u8, doc: []const u8) Item {
    return .{ .label = label, .kind = .function, .detail = detail, .doc = doc };
}
fn post(it: Item) Item {
    var out = it;
    out.post_only = true;
    return out;
}
fn prop(label: []const u8, doc: []const u8) Item {
    return .{ .label = label, .kind = .property, .doc = doc };
}

pub const globals = [_]Item{
    obj("dover", "Root of the Dover scripting API."),
    obj("console", "console.log / info / warn / error, shown in the Console tab."),
    obj("req", "The outgoing request (dover.request)."),
    post(obj("res", "The response (dover.response).")),
    obj("env", "Active-environment variables (dover.environment)."),
    obj("vars", "Run-scoped variables (dover.variables)."),
    obj("cookies", "The cookie jar (dover.cookies)."),
    post(func("test", "(name, fn)", "Define a test; it shows in the Tests tab.")),
    post(func("expect", "(actual)", "Chai-style assertion: expect(x).to.equal(y).")),
    obj("Math", "Math functions and constants."),
    obj("JSON", "JSON.parse / JSON.stringify."),
    obj("Date", "Dates: Date.now(), new Date().toISOString()."),
    obj("Object", "Object.keys / values / entries / assign."),
    obj("Array", "Array.isArray / from / of."),
    obj("String", "String(x), String.fromCharCode."),
    obj("Number", "Number(x), Number.isInteger / parseFloat."),
    obj("Boolean", "Boolean(x)."),
    obj("Promise", "Promise.resolve."),
    obj("Map", "A keyed collection: new Map()."),
    obj("Set", "A collection of unique values: new Set()."),
    obj("RegExp", "A regular expression: new RegExp(source, flags)."),
    obj("Error", "new Error(message), to throw."),
    func("parseInt", "(text, radix?)", "Parse an integer."),
    func("parseFloat", "(text)", "Parse a number."),
    func("isNaN", "(value)", "Whether value is NaN."),
    func("isFinite", "(value)", "Whether value is a finite number."),
    func("encodeURIComponent", "(text)", "Percent-encode a URL component."),
    func("decodeURIComponent", "(text)", "Decode a percent-encoded URL component."),
    func("encodeURI", "(text)", "Percent-encode a whole URL."),
    func("decodeURI", "(text)", "Decode a percent-encoded URL."),
    func("btoa", "(text)", "Base64-encode a Latin-1 string."),
    func("atob", "(base64)", "Decode base64 to a Latin-1 string."),
};

pub const keywords = [_]Item{
    .{ .label = "const", .kind = .keyword },
    .{ .label = "let", .kind = .keyword },
    .{ .label = "var", .kind = .keyword },
    .{ .label = "function", .kind = .keyword },
    .{ .label = "return", .kind = .keyword },
    .{ .label = "if", .kind = .keyword },
    .{ .label = "else", .kind = .keyword },
    .{ .label = "for", .kind = .keyword },
    .{ .label = "while", .kind = .keyword },
    .{ .label = "true", .kind = .keyword },
    .{ .label = "false", .kind = .keyword },
    .{ .label = "null", .kind = .keyword },
    .{ .label = "typeof", .kind = .keyword },
    .{ .label = "new", .kind = .keyword },
};

const m_dover = [_]Item{
    obj("request", "The outgoing request."),
    post(obj("response", "The response (post-response only).")),
    obj("variables", "Run-scoped variables."),
    obj("environment", "Active-environment variables; set() saves to the environment."),
    obj("cookies", "The cookie jar."),
    post(func("test", "(name, fn)", "Define a test.")),
    post(func("expect", "(actual)", "Chai-style assertion.")),
    obj("crypto", "Hashes, HMAC, base64, signing, AES and post-quantum keys."),
    obj("uuid", "UUIDs: v4 (random) and v7 (time-ordered)."),
    obj("faker", "Generated test data: names, emails, numbers."),
    obj("template", "The {{$fn}} template functions, callable."),
    obj("lodash", "get / has / set / pick / omit by path."),
    obj("jsonpath", "query(obj, path): JSONPath matches."),
};
const m_request = [_]Item{
    prop("url", "The request URL (writable pre-request)."),
    prop("method", "The HTTP method (writable pre-request)."),
    obj("headers", "The request headers."),
    obj("body", "The request body."),
};
const m_response = [_]Item{
    prop("code", "HTTP status code (number)."),
    prop("status", "HTTP status text."),
    prop("responseTime", "Time to the response, in ms."),
    prop("size", "Body size in bytes."),
    obj("headers", "The response headers."),
    func("json", "()", "Parse the body as JSON."),
    func("text", "()", "The raw response body."),
};
const m_store = [_]Item{ // environment + variables share this shape
    func("get", "(key)", "The value, or undefined."),
    func("set", "(key, value)", "Set a value."),
    func("has", "(key)", "Whether the key is set."),
    func("unset", "(key)", "Remove the key."),
    func("toObject", "()", "Every key and value as an object."),
};
const m_cookies = [_]Item{
    func("get", "(name)", "A cookie's value."),
    func("has", "(name)", "Whether the cookie is set."),
    func("getAll", "()", "Every cookie: name, value, domain, path."),
    func("set", "(name, value, opts?)", "Set a cookie; opts: domain, path."),
    func("unset", "(name)", "Remove a cookie."),
    func("clear", "()", "Remove every cookie."),
};
const m_console = [_]Item{
    func("log", "(...args)", "Log to the Console tab."),
    func("info", "(...args)", "Log an info line."),
    func("warn", "(...args)", "Log a warning."),
    func("error", "(...args)", "Log an error."),
    func("debug", "(...args)", "Log a line (as log)."),
};
const m_req_headers = [_]Item{
    func("get", "(name)", "A header's value."),
    func("has", "(name)", "Whether the header is set."),
    func("set", "(name, value)", "Add or replace a header (pre-request)."),
    func("add", "(name, value)", "Add a header, keeping any of the same name (pre-request)."),
    func("all", "()", "Every header as { key, value }."),
    func("remove", "(name)", "Remove a header (pre-request)."),
};
const m_res_headers = [_]Item{
    func("get", "(name)", "A header's value."),
    func("has", "(name)", "Whether the header is set."),
    func("all", "()", "Every header as { key, value }."),
};
const m_body = [_]Item{
    prop("raw", "The body text (writable pre-request)."),
    func("json", "(value?)", "Parse the body, or set it to value as JSON."),
    prop("kind", "json, raw, form, multipart or none."),
};
const m_uuid = [_]Item{
    func("v4", "()", "A random UUID."),
    func("v7", "()", "A time-ordered UUID (sorts by creation)."),
    func("uuid", "()", "A random UUID (as v4)."),
};
const m_crypto = [_]Item{
    func("MD5", "(text)", "MD5 hash, hex."),
    func("SHA1", "(text)", "SHA-1 hash, hex."),
    func("SHA256", "(text)", "SHA-256 hash, hex."),
    func("SHA512", "(text)", "SHA-512 hash, hex."),
    func("HmacMD5", "(text, key)", "HMAC-MD5, hex."),
    func("HmacSHA1", "(text, key)", "HMAC-SHA1, hex."),
    func("HmacSHA256", "(text, key)", "HMAC-SHA256, hex."),
    func("HmacSHA512", "(text, key)", "HMAC-SHA512, hex."),
    func("base64Encode", "(text)", "Base64."),
    func("base64Decode", "(text)", "From base64."),
    func("base64UrlEncode", "(text)", "URL-safe base64, no padding."),
    func("base64UrlDecode", "(text)", "From URL-safe base64."),
    func("signEd25519", "(payload, privateKeyPem, encoding?)", "Ed25519 signature."),
    func("verifyEd25519", "(payload, signature, publicKeyPem)", "Check an Ed25519 signature."),
    func("signRSA", "(payload, privateKeyPem, encoding?)", "RSA PKCS#1 v1.5 SHA-256 signature."),
    func("verifyRSA", "(payload, signature, publicKeyPem)", "Check an RSA signature."),
    func("signRSAPSS", "(payload, privateKeyPem, encoding?)", "RSA-PSS SHA-256 signature."),
    func("verifyRSAPSS", "(payload, signature, publicKeyPem)", "Check an RSA-PSS signature."),
    func("signECDSA", "(payload, privateKeyPem, encoding?)", "ECDSA P-256 signature."),
    func("verifyECDSA", "(payload, signature, publicKeyPem)", "Check an ECDSA signature."),
    func("aesEncrypt", "(plaintext, keyBase64)", "AES-256-GCM, base64 with the nonce in front."),
    func("aesDecrypt", "(ciphertext, keyBase64)", "The plaintext; throws on a wrong key or changed data."),
    func("mldsaKeygen", "(level?)", "ML-DSA key pair { publicKey, privateKey }; level 44, 65 or 87."),
    func("signMLDSA", "(payload, privateKey, level?, encoding?)", "ML-DSA signature."),
    func("verifyMLDSA", "(payload, signature, publicKey, level?)", "Check an ML-DSA signature."),
    func("mlkemKeygen", "(level?)", "ML-KEM key pair; level 512, 768 or 1024."),
    func("mlkemEncapsulate", "(publicKey, level?)", "{ ciphertext, sharedSecret } for an ML-KEM key."),
    func("mlkemDecapsulate", "(ciphertext, privateKey, level?)", "The ML-KEM shared secret."),
    func("hybridKeygen", "()", "X25519 + ML-KEM-768 (X-Wing) key pair."),
    func("hybridEncapsulate", "(publicKey)", "{ ciphertext, sharedSecret } for a hybrid key."),
    func("hybridDecapsulate", "(ciphertext, privateKey)", "The hybrid shared secret."),
};
const m_faker = [_]Item{
    func("firstName", "()", "A made-up first name."),
    func("lastName", "()", "A made-up last name."),
    func("name", "()", "A made-up full name."),
    func("email", "()", "A made-up email address."),
    func("word", "()", "A made-up word."),
    func("number", "(max?)", "An integer in [0, max); max defaults to 1,000,000."),
    func("bool", "()", "true or false."),
    func("uuid", "()", "A random UUID."),
};
const m_lodash = [_]Item{
    func("get", "(obj, path, default?)", "The value at a path like 'a.b[0]'."),
    func("has", "(obj, path)", "Whether the path exists."),
    func("set", "(obj, path, value)", "Set the value at a path."),
    func("pick", "(obj, keys)", "A copy with only these keys."),
    func("omit", "(obj, keys)", "A copy without these keys."),
};
const m_jsonpath = [_]Item{
    func("query", "(obj, path)", "Every match of a JSONPath like $.items[*].id."),
};

// dover.template mirrors template.names: a name added there without a line here fails to compile.
const template_docs = [_][2][]const u8{
    .{ "timestamp", "Unix seconds." },
    .{ "timestampMs", "Unix milliseconds." },
    .{ "isoTimestamp", "Now as ISO 8601." },
    .{ "uuid", "A random UUID." },
    .{ "uuid7", "A time-ordered UUID." },
    .{ "randomInt", "An integer in [min, max]: (min, max)." },
    .{ "randomString", "Random letters and digits: (length?)." },
    .{ "randomEmail", "A made-up email address." },
    .{ "randomFromList", "One of the arguments, at random." },
    .{ "base64Encode", "Base64 of the argument." },
    .{ "base64UrlEncode", "URL-safe base64 of the argument." },
    .{ "urlEncode", "Percent-encode the argument." },
};
const m_template = blk: {
    var out: [template.names.len]Item = undefined;
    for (template.names, 0..) |name, i| {
        var doc: ?[]const u8 = null;
        for (template_docs) |d| {
            if (std.mem.eql(u8, d[0], name)) doc = d[1];
        }
        const d = doc orelse @compileError("no completion doc for dover.template." ++ name);
        out[i] = func(name, "(...args)", d);
    }
    break :blk out;
};

const m_expect = [_]Item{
    prop("to", "Language chain (no-op)."),
    prop("be", "Language chain (no-op)."),
    prop("have", "Language chain (no-op)."),
    prop("been", "Language chain (no-op)."),
    prop("is", "Language chain (no-op)."),
    prop("that", "Language chain (no-op)."),
    prop("which", "Language chain (no-op)."),
    prop("and", "Language chain (no-op)."),
    prop("has", "Language chain (no-op)."),
    prop("with", "Language chain (no-op)."),
    prop("at", "Language chain (no-op)."),
    prop("of", "Language chain (no-op)."),
    prop("same", "Language chain (no-op)."),
    prop("does", "Language chain (no-op)."),
    prop("not", "Negate the assertion."),
    prop("deep", "Make equal and oneOf compare deeply."),
    prop("ok", "Asserts actual is truthy."),
    prop("exist", "Asserts actual is not null or undefined."),
    func("equal", "(value)", "Strict === equality."),
    func("equals", "(value)", "As equal."),
    func("eq", "(value)", "As equal."),
    func("eql", "(value)", "Deep equality."),
    func("a", "(type)", "typeof check, e.g. 'string'."),
    func("an", "(type)", "typeof check (as a)."),
    func("property", "(key, value?)", "Own property, optionally equal to value."),
    func("include", "(value)", "String, array or object contains."),
    func("contain", "(value)", "As include."),
    func("includes", "(value)", "As include."),
    func("contains", "(value)", "As include."),
    func("string", "(text)", "The string contains text."),
    func("below", "(n)", "Less than n."),
    func("above", "(n)", "Greater than n."),
    func("lt", "(n)", "As below."),
    func("lessThan", "(n)", "As below."),
    func("gt", "(n)", "As above."),
    func("greaterThan", "(n)", "As above."),
    func("least", "(n)", "At least n."),
    func("gte", "(n)", "As least."),
    func("most", "(n)", "At most n."),
    func("lte", "(n)", "As most."),
    func("within", "(lo, hi)", "Between lo and hi, inclusive."),
    func("oneOf", "(list)", "One of the listed values."),
    func("lengthOf", "(n)", "The length is n."),
    func("length", "(n)", "As lengthOf."),
    func("keys", "(...keys)", "Exactly these own keys."),
    func("match", "(regexp)", "Regex test against String(actual)."),
    func("matches", "(regexp)", "As match."),
    func("status", "(code)", "Response status code (with res)."),
    prop("true", "Asserts actual === true."),
    prop("false", "Asserts actual === false."),
    prop("null", "Asserts actual === null."),
    prop("undefined", "Asserts actual === undefined."),
    prop("empty", "Asserts an empty string, array or object."),
};

// JavaScript builtins (each checked against talas by the tests below).
const m_math = [_]Item{
    func("abs", "(x)", "Absolute value."),
    func("ceil", "(x)", "Round up."),
    func("floor", "(x)", "Round down."),
    func("random", "()", "A random number in [0, 1)."),
    func("round", "(x)", "Round to the nearest integer."),
    func("trunc", "(x)", "Drop the fraction."),
    func("sign", "(x)", "-1, 0 or 1."),
    func("min", "(...n)", "The smallest."),
    func("max", "(...n)", "The largest."),
    func("pow", "(x, y)", "x to the power y."),
    func("sqrt", "(x)", "Square root."),
    func("cbrt", "(x)", "Cube root."),
    func("exp", "(x)", "e to the power x."),
    func("log", "(x)", "Natural logarithm."),
    func("log2", "(x)", "Base-2 logarithm."),
    func("log10", "(x)", "Base-10 logarithm."),
    func("sin", "(x)", "Sine."),
    func("cos", "(x)", "Cosine."),
    func("tan", "(x)", "Tangent."),
    func("asin", "(x)", "Arcsine."),
    func("acos", "(x)", "Arccosine."),
    func("atan", "(x)", "Arctangent."),
    func("atan2", "(y, x)", "Angle of (x, y)."),
    func("hypot", "(...n)", "Square root of the sum of squares."),
    prop("PI", "π."),
    prop("E", "Euler's number."),
    prop("LN2", "Natural log of 2."),
    prop("SQRT2", "Square root of 2."),
};
const m_json = [_]Item{
    func("parse", "(text)", "Parse JSON text."),
    func("stringify", "(value, replacer?, indent?)", "JSON text of a value."),
};
const m_date = [_]Item{
    func("now", "()", "Milliseconds since 1970 (the run's clock)."),
    func("parse", "(text)", "Milliseconds of a date string."),
    func("UTC", "(year, month, ...)", "Milliseconds of a UTC date."),
};
pub const m_date_proto = [_]Item{
    func("toISOString", "()", "2025-06-15T09:47:00.000Z."),
    func("toJSON", "()", "As toISOString."),
    func("getTime", "()", "Milliseconds since 1970."),
    func("valueOf", "()", "As getTime."),
    func("getFullYear", "()", "Local year."),
    func("getMonth", "()", "Local month, 0 to 11."),
    func("getDate", "()", "Local day of the month."),
    func("getDay", "()", "Local day of the week, 0 is Sunday."),
    func("getHours", "()", "Local hours."),
    func("getMinutes", "()", "Local minutes."),
    func("getSeconds", "()", "Local seconds."),
    func("getMilliseconds", "()", "Local milliseconds."),
    func("getUTCFullYear", "()", "UTC year."),
    func("getUTCMonth", "()", "UTC month, 0 to 11."),
    func("getUTCDate", "()", "UTC day of the month."),
    func("getUTCHours", "()", "UTC hours."),
    func("getUTCMinutes", "()", "UTC minutes."),
    func("getUTCSeconds", "()", "UTC seconds."),
    func("getTimezoneOffset", "()", "Minutes from UTC."),
    func("setTime", "(ms)", "Set from milliseconds."),
    func("setFullYear", "(year)", "Set the year."),
    func("setDate", "(day)", "Set the day of the month."),
    func("setHours", "(hours)", "Set the hours."),
    func("toString", "()", "A readable date and time."),
    func("toUTCString", "()", "The UTC date and time."),
    func("toDateString", "()", "The date part."),
    func("toTimeString", "()", "The time part."),
    func("toLocaleDateString", "()", "The date in the locale's form."),
    func("toLocaleString", "()", "Date and time in the locale's form."),
};
const m_object = [_]Item{
    func("keys", "(obj)", "Own keys."),
    func("values", "(obj)", "Own values."),
    func("entries", "(obj)", "Own [key, value] pairs."),
    func("assign", "(target, ...sources)", "Copy properties onto target."),
    func("fromEntries", "(pairs)", "An object from [key, value] pairs."),
    func("freeze", "(obj)", "Make obj read-only."),
    func("create", "(proto)", "A new object with this prototype."),
    func("defineProperty", "(obj, key, descriptor)", "Define a property."),
};
const m_array = [_]Item{
    func("isArray", "(value)", "Whether value is an array."),
    func("from", "(iterable)", "An array from a list-like value."),
    func("of", "(...items)", "An array of the arguments."),
};
const m_number = [_]Item{
    func("isInteger", "(value)", "Whether value is an integer."),
    func("isFinite", "(value)", "Whether value is a finite number."),
    func("isNaN", "(value)", "Whether value is NaN."),
    func("parseInt", "(text, radix?)", "Parse an integer."),
    func("parseFloat", "(text)", "Parse a number."),
};
const m_string = [_]Item{
    func("fromCharCode", "(...codes)", "A string from character codes."),
};
const m_promise = [_]Item{
    func("resolve", "(value)", "A promise resolved with value."),
};

pub const Namespace = struct { names: []const []const u8, items: []const Item };

// Members reachable through `<base>.`, keyed by the identifier before the dot (so `res.headers.`
// resolves via "headers"). `res_headers` picks the read-only response headers.
pub const namespaces = [_]Namespace{
    .{ .names = &.{"dover"}, .items = &m_dover },
    .{ .names = &.{ "req", "request" }, .items = &m_request },
    .{ .names = &.{ "res", "response" }, .items = &m_response },
    .{ .names = &.{ "env", "environment", "vars", "variables" }, .items = &m_store },
    .{ .names = &.{"cookies"}, .items = &m_cookies },
    .{ .names = &.{"console"}, .items = &m_console },
    .{ .names = &.{"headers"}, .items = &m_req_headers },
    .{ .names = &.{"res_headers"}, .items = &m_res_headers },
    .{ .names = &.{"body"}, .items = &m_body },
    .{ .names = &.{"uuid"}, .items = &m_uuid },
    .{ .names = &.{"crypto"}, .items = &m_crypto },
    .{ .names = &.{"faker"}, .items = &m_faker },
    .{ .names = &.{"template"}, .items = &m_template },
    .{ .names = &.{"lodash"}, .items = &m_lodash },
    .{ .names = &.{"jsonpath"}, .items = &m_jsonpath },
    .{ .names = &.{ "expect", "to", "be", "have", "not" }, .items = &m_expect },
    .{ .names = &.{"Math"}, .items = &m_math },
    .{ .names = &.{"JSON"}, .items = &m_json },
    .{ .names = &.{"Date"}, .items = &m_date },
    .{ .names = &.{"date"}, .items = &m_date_proto }, // new Date(), or a local holding one
    .{ .names = &.{"Object"}, .items = &m_object },
    .{ .names = &.{"Array"}, .items = &m_array },
    .{ .names = &.{"Number"}, .items = &m_number },
    .{ .names = &.{"String"}, .items = &m_string },
    .{ .names = &.{"Promise"}, .items = &m_promise },
};

pub fn members_for(base: []const u8) ?[]const Item {
    for (namespaces) |ns| for (ns.names) |n| {
        if (!std.mem.eql(u8, n, base)) continue;
        std.debug.assert(ns.items.len > 0);
        return ns.items;
    };
    std.debug.assert(base.len == 0 or namespaces.len > 0);
    return null;
}

// Bases that only make sense once a response exists: the response and the assertion chain.
pub fn post_only_base(base: []const u8) bool {
    const only = [_][]const u8{
        "res", "response", "res_headers", "expect", "to", "be", "have", "not",
    };
    std.debug.assert(only.len == 8);
    for (only) |o| {
        if (std.mem.eql(u8, o, base)) return true;
    }
    std.debug.assert(!std.mem.eql(u8, base, "res"));
    return false;
}

pub fn is_ident(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

// The base a member list is for, given the text before the `.` ending at `dot`: the identifier
// before it (`res.headers` reads "res_headers"), a call's callee (`expect(x).`), or `new Date(...)`
// and a local declared as one (`const d = new Date()`), which read "date".
pub fn base_before(buf: []const u8, dot: usize) []const u8 {
    std.debug.assert(dot < buf.len and buf[dot] == '.');
    var k = dot;
    while (k > 0 and is_ident(buf[k - 1])) k -= 1;
    if (k < dot) {
        const id = buf[k..dot];
        if (std.mem.eql(u8, id, "headers") and k >= 4 and is_res(buf, k - 1)) return "res_headers";
        if (declared_date(buf[0..k], id)) return "date";
        return id;
    }
    std.debug.assert(k == dot);
    if (dot >= 1 and buf[dot - 1] == ')') {
        const open = matching_open(buf, dot - 1) orelse return "";
        var e = open;
        while (e > 0 and buf[e - 1] == ' ') e -= 1;
        var s = e;
        while (s > 0 and is_ident(buf[s - 1])) s -= 1;
        const callee = buf[s..e];
        if (std.mem.eql(u8, callee, "Date") and preceded_by_new(buf, s)) return "date";
        return callee;
    }
    return "";
}

fn is_res(buf: []const u8, dot: usize) bool {
    std.debug.assert(dot < buf.len);
    if (buf[dot] != '.') return false;
    var k = dot;
    while (k > 0 and is_ident(buf[k - 1])) k -= 1;
    const id = buf[k..dot];
    std.debug.assert(id.len <= dot);
    return std.mem.eql(u8, id, "res") or std.mem.eql(u8, id, "response");
}

fn matching_open(buf: []const u8, close: usize) ?usize {
    std.debug.assert(buf[close] == ')');
    var depth: usize = 0;
    var j = close + 1;
    while (j > 0) {
        j -= 1;
        if (buf[j] == ')') depth += 1;
        if (buf[j] == '(') {
            depth -= 1;
            if (depth == 0) return j;
        }
    }
    std.debug.assert(depth > 0);
    return null;
}

fn preceded_by_new(buf: []const u8, at: usize) bool {
    std.debug.assert(at <= buf.len);
    const before = std.mem.trimEnd(u8, buf[0..at], " ");
    std.debug.assert(before.len <= at);
    return std.mem.endsWith(u8, before, "new") and
        (before.len == 3 or !is_ident(before[before.len - 4]));
}

// Whether `name` was declared as `= new Date(` earlier in the script.
fn declared_date(text: []const u8, name: []const u8) bool {
    std.debug.assert(name.len > 0);
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, name)) |at| {
        i = at + name.len;
        if (at > 0 and is_ident(text[at - 1])) continue;
        const rest = std.mem.trimStart(u8, text[i..], " ");
        if (!std.mem.startsWith(u8, rest, "=") or std.mem.startsWith(u8, rest, "==")) continue;
        const rhs = std.mem.trimStart(u8, rest[1..], " ");
        if (std.mem.startsWith(u8, rhs, "new Date(")) return true;
    }
    std.debug.assert(i <= text.len + name.len);
    return false;
}

// Names the script declares (const/let/var, function names and parameters, arrow parameters),
// each once, in order, skipping `except` (the word being typed). Writes slices of `text`.
pub fn locals(text: []const u8, except: usize, out: [][]const u8) []const []const u8 {
    std.debug.assert(out.len > 0);
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n < out.len) {
        if (!is_ident(text[i]) or (i > 0 and is_ident(text[i - 1]))) {
            i += 1;
            continue;
        }
        var e = i;
        while (e < text.len and is_ident(text[e])) e += 1;
        const word = text[i..e];
        const decl = is_one(word, &.{ "const", "let", "var", "function" });
        if (decl) {
            n = names_after(text, e, except, out, n);
        } else if (std.mem.startsWith(u8, std.mem.trimStart(u8, text[e..], " "), "=>")) {
            n = add(out, n, word, i, except); // x => ...
        }
        i = e;
    }
    std.debug.assert(n <= out.len);
    return out[0..n];
}

// After a declaring keyword at `at`: the declared name, and for `function f(a, b)` the parameters.
fn names_after(text: []const u8, at: usize, except: usize, out: [][]const u8, n0: usize) usize {
    var n = n0;
    var i = at;
    while (i < text.len and text[i] == ' ') i += 1;
    var e = i;
    while (e < text.len and is_ident(text[e])) e += 1;
    if (e > i) n = add(out, n, text[i..e], i, except);
    var p = e;
    while (p < text.len and text[p] == ' ') p += 1;
    if (p < text.len and text[p] == '(') n = params(text, p, except, out, n);
    std.debug.assert(n >= n0);
    return n;
}

// The identifiers between `(` at `open` and its `)`: a function's parameters.
fn params(text: []const u8, open: usize, except: usize, out: [][]const u8, n0: usize) usize {
    std.debug.assert(text[open] == '(');
    var n = n0;
    var i = open + 1;
    while (i < text.len and text[i] != ')' and n < out.len) {
        if (!is_ident(text[i])) {
            i += 1;
            continue;
        }
        var e = i;
        while (e < text.len and is_ident(text[e])) e += 1;
        n = add(out, n, text[i..e], i, except);
        i = e;
    }
    std.debug.assert(n >= n0);
    return n;
}

fn add(out: [][]const u8, n: usize, name: []const u8, at: usize, except: usize) usize {
    std.debug.assert(n <= out.len);
    std.debug.assert(name.len > 0);
    if (n == out.len or at == except or std.ascii.isDigit(name[0])) return n;
    for (out[0..n]) |o| {
        if (std.mem.eql(u8, o, name)) return n;
    }
    out[n] = name;
    return n + 1;
}

fn is_one(word: []const u8, set: []const []const u8) bool {
    std.debug.assert(set.len > 0);
    for (set) |s| {
        if (std.mem.eql(u8, s, word)) return true;
    }
    std.debug.assert(word.len > 0 or set.len > 0);
    return false;
}

const testing = std.testing;
const engine = @import("../../scripting/engine.zig");

fn has(items: []const Item, label: []const u8) bool {
    for (items) |it| {
        if (std.mem.eql(u8, it.label, label)) return true;
    }
    return false;
}

// Every member the runtime registers, per namespace, read off the real engine.
test "every registered dover.* member has a completion item" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var r = try engine.Runner.init(testing.allocator);
    defer r.deinit();
    const src =
        \\function own(o) {
        \\  return Object.getOwnPropertyNames(o).filter(function (k) {
        \\    return k !== 'toJSON' && k.slice(0, 2) !== '__';
        \\  });
        \\}
        \\var ns = { dover: dover, request: dover.request, response: dover.response,
        \\  variables: dover.variables, environment: dover.environment, cookies: dover.cookies,
        \\  console: console, headers: dover.request.headers, res_headers: dover.response.headers,
        \\  body: dover.request.body, uuid: dover.uuid, crypto: dover.crypto, faker: dover.faker,
        \\  template: dover.template, lodash: dover.lodash, jsonpath: dover.jsonpath,
        \\  expect: expect(1) };
        \\for (var k in ns) console.log(k, own(ns[k]).join(','));
    ;
    const res = r.run(arena.allocator(), .{
        .source = src,
        .stage = .post,
        .request = .{ .url = "https://x" },
        .response = .{ .code = 200, .status_text = "OK" },
    });
    try testing.expectEqual(engine.Outcome.ok, res.outcome);
    try testing.expect(res.console.len >= 17);
    for (res.console) |line| {
        const items = members_for(line.args[0]) orelse return error.NoNamespace;
        var it = std.mem.splitScalar(u8, line.args[1], ',');
        while (it.next()) |member| {
            if (member.len == 0) continue;
            if (!has(items, member)) {
                std.debug.print("no completion item for {s}.{s}\n", .{ line.args[0], member });
                return error.MissingItem;
            }
        }
    }
}

// Every builtin listed exists in talas, so a completion never offers something that throws.
test "every listed JavaScript builtin exists in the engine" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src: std.ArrayList(u8) = .empty;
    const builtin_ns = [_][]const u8{
        "Math", "JSON", "Date", "Object", "Array", "Number", "String", "Promise",
    };
    const ours = [_][]const u8{
        "dover", "console", "req", "res", "env", "vars", "cookies", "test", "expect",
    };
    for (globals) |g| {
        if (is_one(g.label, &ours)) continue;
        const line = "if (typeof {s} === 'undefined') console.log('{s}');\n";
        try src.print(a, line, .{ g.label, g.label });
    }
    for (builtin_ns) |name| for (members_for(name).?) |m| {
        const line = "if (typeof {s}.{s} === 'undefined') console.log('{s}.{s}');\n";
        try src.print(a, line, .{ name, m.label, name, m.label });
    };
    try src.appendSlice(a, "var d = new Date(0);\n");
    for (m_date_proto) |m| {
        const line = "if (typeof d.{s} !== 'function') console.log('Date#{s}');\n";
        try src.print(a, line, .{ m.label, m.label });
    }
    var r = try engine.Runner.init(testing.allocator);
    defer r.deinit();
    const res = r.run(a, .{ .source = src.items });
    try testing.expectEqual(engine.Outcome.ok, res.outcome);
    for (res.console) |line| std.debug.print("missing in talas: {s}\n", .{line.args[0]});
    try testing.expectEqual(@as(usize, 0), res.console.len);
}

test "the base before a dot: identifiers, calls, response headers and dates" {
    const cases = [_][2][]const u8{
        .{ "dover.uuid.", "uuid" },
        .{ "res.headers.", "res_headers" },
        .{ "req.headers.", "headers" },
        .{ "expect(res.json()).", "expect" },
        .{ "new Date().", "date" },
        .{ "const d = new Date(); d.", "date" },
        .{ "foo().", "foo" },
    };
    for (cases) |c| try testing.expectEqualStrings(c[1], base_before(c[0], c[0].len - 1));
}

test "names the script declares are offered, each once" {
    const text = "const total = 1;\nlet itemCount;\nfunction sum(a, b) { return a + b; }\n" ++
        "var list = [1].map(x => x * 2);\nconst total2 = total;\nto";
    var buf: [16][]const u8 = undefined;
    const got = locals(text, text.len - 2, &buf);
    const want = [_][]const u8{ "total", "itemCount", "sum", "a", "b", "list", "x", "total2" };
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}
