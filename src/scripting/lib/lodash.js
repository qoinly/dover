// dover.lodash: the handful of object helpers that actually get used in request scripts: deep
// get/has/set by path plus pick/omit. Pure JS (no host needed); concatenated into the prelude, so
// `dover` already exists. Path form: 'a.b.c' or 'a[0].b' (or a pre-split array).
dover.lodash = (function () {
  function toPath(p) {
    if (Array.isArray(p)) return p;
    var s = String(p), out = [], cur = '';
    for (var i = 0; i < s.length; i++) {
      var ch = s[i];
      if (ch === '.' || ch === '[' || ch === ']') {
        if (cur) { out.push(cur); cur = ''; }
      } else cur += ch;
    }
    if (cur) out.push(cur);
    return out;
  }
  function get(obj, path, def) {
    var keys = toPath(path), o = obj;
    for (var i = 0; i < keys.length; i++) {
      if (o == null) return def;
      o = o[keys[i]];
    }
    return o === undefined ? def : o;
  }
  function has(obj, path) {
    var keys = toPath(path), o = obj;
    for (var i = 0; i < keys.length; i++) {
      if (o == null || typeof o !== 'object' || !(keys[i] in o)) return false;
      o = o[keys[i]];
    }
    return keys.length > 0;
  }
  function set(obj, path, value) {
    var keys = toPath(path), o = obj;
    for (var i = 0; i < keys.length - 1; i++) {
      if (o[keys[i]] == null || typeof o[keys[i]] !== 'object') o[keys[i]] = {};
      o = o[keys[i]];
    }
    if (keys.length) o[keys[keys.length - 1]] = value;
    return obj;
  }
  function pick(obj, keys) {
    if (!Array.isArray(keys)) keys = [keys];
    var out = {};
    for (var i = 0; i < keys.length; i++) {
      if (obj != null && keys[i] in obj) out[keys[i]] = obj[keys[i]];
    }
    return out;
  }
  function omit(obj, keys) {
    if (!Array.isArray(keys)) keys = [keys];
    var skip = {};
    for (var i = 0; i < keys.length; i++) skip[keys[i]] = true;
    var out = {};
    for (var k in obj) {
      if (Object.prototype.hasOwnProperty.call(obj, k) && !skip[k]) out[k] = obj[k];
    }
    return out;
  }
  return { get: get, has: has, set: set, pick: pick, omit: omit };
})();
