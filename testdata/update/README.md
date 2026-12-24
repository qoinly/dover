# Update signature test vector (TEST ONLY)

`manifest.json`, `manifest.sig` and `test-only-key.pub`, copied byte for byte from the signing
tool's `testdata/update` (its commit 5634afb). The key comes from a constant seed, so it is public
knowledge: its id `3fa0184dd300c14b724b923bf443d38196e40de49b3afd87b588ee7041b7e60d` must never
be in `src/modules/update/keys.zig`, and a test checks that.

`src/modules/update/verify.zig` checks these exact bytes, so dover's verifier and the signing tool
keep the same framing. Don't edit or re-save the files: any changed byte, including a
line ending, breaks the vector.
