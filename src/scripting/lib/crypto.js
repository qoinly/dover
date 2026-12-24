// Key pairs and encapsulations come back from crypto_pq.zig as JSON text; these wrap them into
// objects on dover.crypto.
(function (c) {
  if (!c) return;
  function parsed(f) { return function () { return JSON.parse(f.apply(c, arguments)); }; }
  c.mldsaKeygen = parsed(c.__mldsaKeygen);
  c.mlkemKeygen = parsed(c.__mlkemKeygen);
  c.mlkemEncapsulate = parsed(c.__mlkemEncapsulate);
  c.hybridKeygen = parsed(c.__hybridKeygen);
  c.hybridEncapsulate = parsed(c.__hybridEncapsulate);
})(typeof __crypto !== 'undefined' ? __crypto : undefined);
