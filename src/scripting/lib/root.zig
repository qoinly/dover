// The dover.* built-in libraries. Each registers a `__<lib>` global (a namespace object built in
// Zig); prelude.js attaches them to `dover`. Pure-JS libs (lodash/jsonpath) live beside these as
// .js files concatenated into the prelude. Registered once on the warm engine, at Runner init.

const talas = @import("talas");
const crypto = @import("crypto.zig");
const uuid = @import("uuid.zig");
const faker = @import("faker.zig");

pub fn register(eng: *talas.Engine) !void {
    try crypto.register(eng);
    try uuid.register(eng);
    try faker.register(eng);
}

// Pure-JS libs, appended to the prelude source (they run after `dover` is built and attach onto it).
pub const js = @embedFile("lodash.js") ++ @embedFile("jsonpath.js") ++ @embedFile("crypto.js");
