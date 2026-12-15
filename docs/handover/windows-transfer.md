# Nearby transfer v1 for Windows

Implement both **Send file** and **Receive**. The iOS entry point is Projects → Nearby transfer. Use a single local TCP connection, one file, one foreground session. No account, server, QR, permanent device identity or remembered trust. Confirm the code every time. Both peers may cancel by closing TCP at any stage. Fail closed on unexpected messages, lengths, authentication errors or disconnect. Keep only the incomplete file in private storage.

## Discovery and wire format

The receiver publishes a short random display name under Bonjour DNS-SD `_destinova-xfer._tcp.local.` with an ephemeral TCP port and no required TXT keys while waiting. The sender browses and dials the selected service as initiator. Stop advertising on connection. The sender writes eight unframed bytes `44 53 54 58 01 00 00 00`. Reject any difference. These bytes are also the Noise prologue.

Everything thereafter is framed by a big-endian unsigned 32-bit byte count excluding the count itself. Reject lengths over 65535 before allocation. Handle split headers and coalesced frames. Use Noise_XX_25519_ChaChaPoly_SHA256 rev 34 with fresh static and ephemeral X25519 keys on each connection. Reject all-zero DH. The three Noise handshake frames have payloads empty, responder hello, initiator hello respectively. Hello is plain UTF-8 JSON inside Noise, with no record type byte. Send e.g.

```json
{"t":"hello","name":"Destinova","id":"0123456789abcdef0123456789abcdef","platform":"windows","app":"1","features":[],"role":"control"}
```

Omit role on responder. Verify id equals lowercase hex of the first 16 bytes of SHA-256 of the remote static public key. Treat names as untrusted. After Split, use standard Noise transport with independent counters starting at zero, empty associated data, nonce four zero bytes then counter as LE64. Each encrypted frame has a 16-byte tag and decrypts to one type byte followed by at most 65518 bytes. Type 1 carries a UTF-8 JSON object with the discriminator in `t`, type 2 raw file bytes. JSON key order is irrelevant. Hashes in JSON are lowercase hex. Hash inputs below are raw bytes, not hex.

## Authenticate the session

Let H be the final Noise handshake hash. Generate independent random 32-byte S on sender and R on receiver. In strict order send type 1 messages with these t and v fields.

1. Sender pair.commit, v = hex(SHA256(H || S)).
2. Receiver pair.nonce, v = hex(R).
3. Sender pair.reveal, v = hex(S). Receiver checks commitment before continuing.

Both show the first four bytes of SHA256(H || S || R) as unsigned big-endian modulo 1000000, padded to six decimal digits. The test case of three 32-byte all-zero inputs gives 871441. Each sends `{"t":"pair.confirm","ok":true}` only when the user confirms a visual match. Require both confirmations before sharing any metadata. Cancel on mismatch.

## File flow

Use these type 1 messages. Values illustrate a three-byte file. Use integer fields, signed 64-bit size, offset and modified time. Keep a stable lowercase UUID for a retry of the same file. One stream and 4194304-byte chunks are mandatory.

```json
{"t":"offer","transfer":"e16a6b60-7756-49fa-a578-508292861a38","files":[{"i":0,"name":"clip.mov","size":3,"modified":0,"kind":"video"}],"chunkSize":4194304,"streams":1}
{"t":"accept","transfer":"e16a6b60-7756-49fa-a578-508292861a38","streams":1,"have":[]}
{"t":"chunk","f":0,"c":0,"offset":0,"length":3}
{"t":"chunkEnd","f":0,"c":0,"sha256":"<chunk hash>"}
{"t":"ack","f":0,"c":0,"ok":true}
{"t":"done","transfer":"e16a6b60-7756-49fa-a578-508292861a38","files":[{"i":0,"sha256":"<file digest>"}]}
{"t":"complete","transfer":"e16a6b60-7756-49fa-a578-508292861a38"}
```

- Sender offers one regular file of 0 to 2^40 bytes. Modified is UTC Unix milliseconds. Kind is video, image, gif, audio, project or other, informational only. Validate the basename as TransferPlan.swift does, max 200 UTF-8 bytes. Reject Windows device names and unsafe paths locally. Never overwrite or auto-open. Show name and size before accepting. Check free space.
- Receiver accepts with have empty, or one object `{"i":0,"chunks":"/wE="}` for nine present chunks of nine. Use canonical padded RFC 4648 base64 of ceil(chunkCount/8) bytes. Bit i%8 of byte i/8 denotes chunk i, least significant first. Only contiguous prefixes allowed, spare bits zero. Discard incomplete trailing bytes and recompute hashes of the retained prefix on both sides.
- Sender sends missing chunks in order, c zero-based, offset = c × chunkSize, length = min(chunkSize, size − offset). Between chunk and chunkEnd send nonempty type 2 records totaling exactly length. Receiver checks the header and SHA-256 of bytes, writes to its private temporary file, replies ack. Wait for each ack before continuing.
- Sender sends done with SHA-256 of the concatenation of all raw 32-byte chunk hashes, including resumed chunks. Empty file skips directly to done with SHA-256 of empty input. Receiver checks digest, discards corrupt partials, flushes and moves to a fresh destination before sending complete. Sender waits for complete.

Test both directions with 0, 1, 65519, 4194304 and 4194305 bytes, a multi-GB recording, cancellation and reconnection, wrong code, modified prefix, duplicate name and truncated frame. Compare final file hashes. Native interoperability and throughput are pending real devices.
