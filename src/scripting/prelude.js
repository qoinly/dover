// Bootstrap for dover pre/post request scripts. Assembles the dover.* host surface over the
// native primitives (__console_push / __env_queue / __cookie_queue / __test_push) and the
// injected data globals (__req_json / __resp_json / __vars_json / __env_json / __cookies_json /
// __stage). Runs once per script, before the user source. No globalThis in talas: top-level
// `var` binds a global in REPL mode.

var console = (function () {
  function fmt(x) {
    if (typeof x === 'string') return x;
    if (x === undefined) return 'undefined';
    if (x === null) return 'null';
    try { return JSON.stringify(x); } catch (e) { return String(x); }
  }
  function mk(level) {
    return function () {
      var a = [];
      for (var i = 0; i < arguments.length; i++) a.push(fmt(arguments[i]));
      __console_push(level, a);
    };
  }
  return { log: mk('log'), info: mk('info'), warn: mk('warn'), error: mk('error'), debug: mk('log') };
})();

var dover = (function () {
  var d = {};
  var isPre = (typeof __stage === 'undefined') || __stage === 'pre';
  var sent = function () { throw new Error('dover.request: request already sent'); };

  // dover.request
  var rq = (typeof __req_json !== 'undefined')
    ? JSON.parse(__req_json) : { url: '', method: 'GET', headers: [], body: { raw: '', kind: '' } };
  function findH(name) {
    var ln = name.toLowerCase();
    for (var i = 0; i < rq.headers.length; i++) if (rq.headers[i].key.toLowerCase() === ln) return rq.headers[i];
    return null;
  }
  var reqHeaders = {
    get: function (name) { var h = findH(name); return h ? h.value : undefined; },
    has: function (name) { return findH(name) !== null; },
    all: function () { return rq.headers.map(function (h) { return { key: h.key, value: h.value }; }); },
    toJSON: function () { return this.all(); },
    set: isPre ? function (name, value) { var h = findH(name); if (h) { h.value = value; } else { rq.headers.push({ key: name, value: value }); } } : sent,
    add: isPre ? function (name, value) { rq.headers.push({ key: name, value: value }); } : sent,
    remove: isPre ? function (name) { var ln = name.toLowerCase(); rq.headers = rq.headers.filter(function (h) { return h.key.toLowerCase() !== ln; }); } : sent,
  };
  var reqBody = {
    json: function (v) {
      if (arguments.length === 0) return rq.body.raw ? JSON.parse(rq.body.raw) : undefined;
      if (!isPre) sent();
      rq.body.raw = JSON.stringify(v);
    },
    toJSON: function () { return { kind: rq.body.kind, raw: rq.body.raw }; },
  };
  Object.defineProperty(reqBody, 'raw', { get: function () { return rq.body.raw; }, set: isPre ? function (v) { rq.body.raw = v; } : sent, enumerable: true });
  Object.defineProperty(reqBody, 'kind', { get: function () { return rq.body.kind; }, enumerable: true });
  var req = { headers: reqHeaders, body: reqBody, toJSON: function () { return { method: rq.method, url: rq.url, headers: rq.headers, body: { kind: rq.body.kind, raw: rq.body.raw } }; } };
  Object.defineProperty(req, 'url', { get: function () { return rq.url; }, set: isPre ? function (v) { rq.url = v; } : sent, enumerable: true });
  Object.defineProperty(req, 'method', { get: function () { return rq.method; }, set: isPre ? function (v) { rq.method = v; } : sent, enumerable: true });
  d.request = req;
  d.__rq = rq; // the host reads the request back from here after the script

  // dover.response, post-response only
  if (typeof __resp_json !== 'undefined') {
    var rs = JSON.parse(__resp_json);
    var resHeaders = {
      get: function (name) { var ln = name.toLowerCase(); for (var i = 0; i < rs.headers.length; i++) if (rs.headers[i].key.toLowerCase() === ln) return rs.headers[i].value; return undefined; },
      has: function (name) { return this.get(name) !== undefined; },
      all: function () { return rs.headers.map(function (h) { return { key: h.key, value: h.value }; }); },
      toJSON: function () { return this.all(); },
    };
    var res = {
      headers: resHeaders,
      text: function () { return rs.body; },
      json: function () { if (!rs.body || !rs.body.trim()) throw new Error('dover.response.json: response body is empty'); return JSON.parse(rs.body); },
      toJSON: function () { return { code: rs.code, status: rs.statusText, responseTime: rs.responseTime, size: rs.size, headers: rs.headers, body: rs.body }; },
    };
    Object.defineProperty(res, 'code', { get: function () { return rs.code; }, enumerable: true });
    Object.defineProperty(res, 'status', { get: function () { return rs.statusText; }, enumerable: true });
    Object.defineProperty(res, 'responseTime', { get: function () { return rs.responseTime; }, enumerable: true });
    Object.defineProperty(res, 'size', { get: function () { return rs.size; }, enumerable: true });
    d.response = res;
  }

  // dover.variables, for this run only
  var varsData = JSON.parse((typeof __vars_json !== 'undefined') ? __vars_json : '{}');
  d.variables = {
    get: function (k) { return varsData.hasOwnProperty(k) ? varsData[k] : undefined; },
    has: function (k) { return varsData.hasOwnProperty(k); },
    set: function (k, v) { varsData[k] = v; },
    unset: function (k) { delete varsData[k]; },
    toObject: function () { var o = {}; for (var k in varsData) if (varsData.hasOwnProperty(k)) o[k] = varsData[k]; return o; },
  };

  // dover.environment: writes are queued for the host to persist
  var envData = JSON.parse((typeof __env_json !== 'undefined') ? __env_json : '{}');
  d.environment = {
    get: function (k) { return envData.hasOwnProperty(k) ? envData[k] : undefined; },
    has: function (k) { return envData.hasOwnProperty(k); },
    set: function (k, v) { envData[k] = String(v); __env_queue('set', k, String(v)); },
    unset: function (k) { delete envData[k]; __env_queue('unset', k); },
    toObject: function () { var o = {}; for (var k in envData) if (envData.hasOwnProperty(k)) o[k] = envData[k]; return o; },
  };

  // dover.cookies: changes are queued for the host's jar
  var cookiesData = JSON.parse((typeof __cookies_json !== 'undefined') ? __cookies_json : '[]');
  function findCookie(name) { for (var i = 0; i < cookiesData.length; i++) if (cookiesData[i].name === name) return cookiesData[i]; return null; }
  d.cookies = {
    get: function (name) { var c = findCookie(name); return c ? c.value : undefined; },
    has: function (name) { return findCookie(name) !== null; },
    getAll: function () { return cookiesData.map(function (c) { return { name: c.name, value: c.value, domain: c.domain, path: c.path }; }); },
    set: function (name, value, opts) {
      var c = findCookie(name);
      if (c) { c.value = value; } else { cookiesData.push({ name: name, value: value, domain: (opts && opts.domain) || '', path: (opts && opts.path) || '/' }); }
      __cookie_queue('set', name, String(value), JSON.stringify(opts || {}));
    },
    unset: function (name) { cookiesData = cookiesData.filter(function (c) { return c.name !== name; }); __cookie_queue('unset', name); },
    clear: function () { cookiesData = []; __cookie_queue('clear'); },
  };

  // dover.test and a subset of chai's expect
  function jsType(v) { if (v === null) return 'null'; if (Array.isArray(v)) return 'array'; return typeof v; }
  function deepEq(a, b) {
    if (a === b) return true;
    if (typeof a !== 'object' || typeof b !== 'object' || a === null || b === null) return false;
    var ka = Object.keys(a), kb = Object.keys(b);
    if (ka.length !== kb.length) return false;
    for (var i = 0; i < ka.length; i++) if (!deepEq(a[ka[i]], b[ka[i]])) return false;
    return true;
  }
  function includesVal(hay, needle) {
    if (typeof hay === 'string') return hay.indexOf(String(needle)) >= 0;
    if (Array.isArray(hay)) { for (var i = 0; i < hay.length; i++) if (deepEq(hay[i], needle)) return true; return false; }
    if (hay && typeof hay === 'object') return hay.hasOwnProperty(String(needle));
    return false;
  }
  function descr(v) {
    if (v === undefined) return 'undefined';
    if (v === null) return 'null';
    if (typeof v === 'string') return '"' + v + '"';
    if (typeof v === 'object') { try { return JSON.stringify(v); } catch (e) { return String(v); } }
    return String(v);
  }
  function matchers(actual, negated, deep) {
    var m = {};
    function check(ok, msg) { if (negated) { ok = !ok; msg = msg.replace(' to ', ' to not '); } if (!ok) throw new Error('AssertionError: ' + msg); }
    function chain() { return matchers(actual, negated, deep); }
    var words = ['to', 'be', 'been', 'is', 'that', 'which', 'and', 'has', 'have', 'with', 'at', 'of', 'same', 'does'];
    for (var w = 0; w < words.length; w++) Object.defineProperty(m, words[w], { get: chain });
    Object.defineProperty(m, 'not', { get: function () { return matchers(actual, !negated, deep); } });
    Object.defineProperty(m, 'deep', { get: function () { return matchers(actual, negated, true); } });
    Object.defineProperty(m, 'ok', { get: function () { check(!!actual, 'expected ' + descr(actual) + ' to be truthy'); return chain(); } });
    Object.defineProperty(m, 'exist', { get: function () { check(actual != null, 'expected ' + descr(actual) + ' to exist'); return chain(); } });
    Object.defineProperty(m, 'true', { get: function () { check(actual === true, 'expected ' + descr(actual) + ' to be true'); return chain(); } });
    Object.defineProperty(m, 'false', { get: function () { check(actual === false, 'expected ' + descr(actual) + ' to be false'); return chain(); } });
    Object.defineProperty(m, 'null', { get: function () { check(actual === null, 'expected ' + descr(actual) + ' to be null'); return chain(); } });
    Object.defineProperty(m, 'undefined', { get: function () { check(actual === undefined, 'expected ' + descr(actual) + ' to be undefined'); return chain(); } });
    Object.defineProperty(m, 'empty', { get: function () { var e = actual == null || (typeof actual === 'string' && actual.trim() === '') || (Array.isArray(actual) && actual.length === 0) || (typeof actual === 'object' && Object.keys(actual).length === 0); check(e, 'expected ' + descr(actual) + ' to be empty'); return chain(); } });
    m.eql = function (x) { check(deepEq(actual, x), 'expected ' + descr(actual) + ' to deep equal ' + descr(x)); };
    m.equal = deep ? m.eql : function (x) { check(actual === x, 'expected ' + descr(actual) + ' to equal ' + descr(x)); };
    m.equals = m.equal;
    m.eq = m.equal;
    m.a = function (t) { check(jsType(actual) === t, 'expected ' + descr(actual) + ' to be a ' + t); };
    m.an = m.a;
    m.property = function (k, v) { var has = actual != null && typeof actual === 'object' && actual.hasOwnProperty(k); if (arguments.length >= 2) check(has && deepEq(actual[k], v), 'expected property ' + descr(k) + ' to equal ' + descr(v)); else check(has, 'expected object to have property ' + descr(k)); };
    m.include = function (x) { check(includesVal(actual, x), 'expected ' + descr(actual) + ' to include ' + descr(x)); };
    m.contain = m.include;
    m.includes = m.include;
    m.contains = m.include;
    m.string = m.include;
    m.below = function (n) { check(Number(actual) < n, 'expected ' + descr(actual) + ' to be below ' + n); };
    m.above = function (n) { check(Number(actual) > n, 'expected ' + descr(actual) + ' to be above ' + n); };
    m.least = function (n) { check(Number(actual) >= n, 'expected ' + descr(actual) + ' to be at least ' + n); };
    m.most = function (n) { check(Number(actual) <= n, 'expected ' + descr(actual) + ' to be at most ' + n); };
    m.lt = m.below;
    m.lessThan = m.below;
    m.gt = m.above;
    m.greaterThan = m.above;
    m.lte = m.most;
    m.gte = m.least;
    m.within = function (lo, hi) { var v = Number(actual); check(v >= lo && v <= hi, 'expected ' + descr(actual) + ' to be within ' + lo + '..' + hi); };
    m.oneOf = function (list) { var hit = false; for (var i = 0; i < list.length; i++) if (deep ? deepEq(list[i], actual) : list[i] === actual) hit = true; check(hit, 'expected ' + descr(actual) + ' to be one of ' + descr(list)); };
    m.lengthOf = function (n) { var len = actual == null ? undefined : actual.length; check(len === n, 'expected ' + descr(actual) + ' to have length ' + n + ' (got ' + len + ')'); };
    m.length = m.lengthOf;
    function keysOf(args) { return (args.length === 1 && Array.isArray(args[0])) ? args[0] : Array.prototype.slice.call(args); }
    function hasKeys(want, exact) {
      var got = (actual != null && typeof actual === 'object') ? Object.keys(actual) : [];
      var all = !exact || got.length === want.length;
      for (var i = 0; i < want.length; i++) if (got.indexOf(String(want[i])) < 0) all = false;
      return all;
    }
    m.keys = function () { var want = keysOf(arguments); check(hasKeys(want, true), 'expected ' + descr(actual) + ' to have keys ' + descr(want)); };
    m.match = function (re) { var r = (re instanceof RegExp) ? re : new RegExp(re); check(r.test(String(actual)), 'expected ' + descr(actual) + ' to match ' + String(re)); };
    m.matches = m.match;
    m.status = function (code) { var c = (actual && typeof actual === 'object' && ('code' in actual)) ? actual.code : actual; check(c === code, 'expected status ' + code + ' (got ' + c + ')'); };
    // talas's Function.prototype.apply/call drop a throw from a JS callee, so forward by arity.
    function chained(f) {
      return function () {
        var a = arguments, n = a.length;
        if (n === 0) f(); else if (n === 1) f(a[0]); else if (n === 2) f(a[0], a[1]);
        else if (n === 3) f(a[0], a[1], a[2]); else f(Array.prototype.slice.call(a));
        return chain();
      };
    }
    for (var k in m) if (typeof m[k] === 'function') m[k] = chained(m[k]);
    // .include.keys(...) as in chai: at least these keys.
    var incl = ['include', 'contain', 'includes', 'contains'];
    for (var j = 0; j < incl.length; j++) m[incl[j]].keys = function () {
      var want = keysOf(arguments);
      check(hasKeys(want, false), 'expected ' + descr(actual) + ' to include keys ' + descr(want));
      return chain();
    };
    // As in chai, an assertion after .property(k) is about the property's value.
    var hasProp = m.property;
    m.property = function (k, v) {
      if (arguments.length >= 2) hasProp(k, v); else hasProp(k);
      return matchers(actual != null ? actual[k] : undefined, negated, deep);
    };
    return m;
  }
  d.expect = function (actual) { return matchers(actual, false, false); };
  d.test = function (name, fn) {
    if (typeof fn !== 'function') throw new Error('dover.test: second argument must be a function');
    var passed = true, error = '';
    try { fn(); } catch (e) { passed = false; error = ((e && e.message) ? String(e.message) : String(e)).replace(/^AssertionError: /, ''); }
    __test_push(name, passed, error);
  };

  return d;
})();

// Built-in libraries: namespace objects assembled in Zig (scripting/lib/*) and exposed as globals.
if (typeof __crypto !== 'undefined') dover.crypto = __crypto;
if (typeof __uuid !== 'undefined') dover.uuid = __uuid;
if (typeof __faker !== 'undefined') dover.faker = __faker;
if (typeof __template !== 'undefined') dover.template = __template;

var req = dover.request;
var res = dover.response;
var vars = dover.variables;
var env = dover.environment;
var cookies = dover.cookies;
var test = dover.test;
var expect = dover.expect;
