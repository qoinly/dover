// dover.jsonpath: query(obj, path) returns the array of matches. A pragmatic JSONPath subset (the
// shapes that show up against real API bodies): `$`, `.key` / `['key']`, `[n]`, `[*]` / `.*`, and
// `..key` recursive descent. Pure JS; concatenated into the prelude.
dover.jsonpath = (function () {
  function tokenize(path) {
    var s = String(path), i = 0, toks = [];
    if (s[i] === '$') i += 1;
    while (i < s.length) {
      var ch = s[i];
      if (ch === '.') {
        if (s[i + 1] === '.') { toks.push({ t: 'desc' }); i += 2; } else i += 1;
      } else if (ch === '*') {
        toks.push({ t: 'wild' }); i += 1;
      } else if (ch === '[') {
        var j = s.indexOf(']', i);
        var inner = s.slice(i + 1, j).trim();
        if (inner === '*') toks.push({ t: 'wild' });
        else if (inner[0] === "'" || inner[0] === '"') toks.push({ t: 'key', k: inner.slice(1, -1) });
        else toks.push({ t: 'index', k: parseInt(inner, 10) });
        i = j + 1;
      } else {
        var start = i;
        while (i < s.length && s[i] !== '.' && s[i] !== '[') i += 1;
        toks.push({ t: 'key', k: s.slice(start, i) });
      }
    }
    return toks;
  }
  function descend(node, key, out) {
    if (node == null || typeof node !== 'object') return;
    if (Array.isArray(node)) {
      for (var i = 0; i < node.length; i++) descend(node[i], key, out);
      return;
    }
    for (var k in node) {
      if (!Object.prototype.hasOwnProperty.call(node, k)) continue;
      if (k === key) out.push(node[k]);
      descend(node[k], key, out);
    }
  }
  function step(nodes, tok) {
    var out = [];
    for (var i = 0; i < nodes.length; i++) {
      var n = nodes[i];
      if (n == null || typeof n !== 'object') continue;
      if (tok.t === 'key') { if (tok.k in n) out.push(n[tok.k]); }
      else if (tok.t === 'index') { if (Array.isArray(n) && tok.k >= 0 && tok.k < n.length) out.push(n[tok.k]); }
      else if (tok.t === 'wild') {
        if (Array.isArray(n)) for (var j = 0; j < n.length; j++) out.push(n[j]);
        else for (var k in n) if (Object.prototype.hasOwnProperty.call(n, k)) out.push(n[k]);
      }
    }
    return out;
  }
  function query(obj, path) {
    var toks = tokenize(path), nodes = [obj];
    for (var i = 0; i < toks.length; i++) {
      var tok = toks[i];
      if (tok.t === 'desc') {
        var next = toks[i + 1], out = [];
        if (next && next.t === 'key') {
          for (var j = 0; j < nodes.length; j++) descend(nodes[j], next.k, out);
          i += 1;
        }
        nodes = out;
      } else nodes = step(nodes, tok);
    }
    return nodes;
  }
  return { query: query };
})();
