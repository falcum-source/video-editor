# Nearby transfer v1 for Windows

Implement both **Send files** and **Receive**. The iOS entry point is Projects → Nearby transfer. Use a single local TCP connection, one foreground session. No account, server, QR, permanent device identity or remembered trust. Confirm the code every time. Both peers may cancel by closing TCP at any stage. Fail closed on unexpected messages, lengths, authentication errors or disconnect. Keep unpublished files in private storage, including completed files in an interrupted batch.

## Discovery and wire format

The receiver publishes a short random display name under Bonjour DNS-SD `_destinova-xfer._tcp.local.` with an ephemeral TCP port and no required TXT keys while waiting. The sender browses and dials the selected service as initiator. Stop advertising on connection. The sender writes eight unframed bytes `44 53 54 58 01 00 00 00`. Reject any difference. These bytes are also the Noise prologue.

Everything thereafter is framed by a big-endian unsigned 32-bit byte count excluding the count itself. Reject lengths over 65535 before allocation. Handle split headers and coalesced frames. Use Noise_XX_25519_ChaChaPoly_SHA256 rev 34 with fresh static and ephemeral X25519 keys on each connection. Reject all-zero DH. The three Noise handshake frames have payloads empty, responder hello, initiator hello respectively. Hello is plain UTF-8 JSON inside Noise, with no record type byte. Send e.g.

```json
{"t":"hello","name":"Destinova","id":"0123456789abcdef0123456789abcdef","platform":"windows","app":"1","features":["batch1"],"role":"control"}
```

Omit role on responder. Verify id equals lowercase hex of the first 16 bytes of SHA-256 of the remote static public key. Treat names as untrusted. After Split, use standard Noise transport with independent counters starting at zero, empty associated data, nonce four zero bytes then counter as LE64. Each encrypted frame has a 16-byte tag and decrypts to one type byte followed by at most 65518 bytes. Type 1 carries a UTF-8 JSON object with the discriminator in `t`, type 2 raw file bytes. JSON key order is irrelevant. Hashes in JSON are lowercase hex. Hash inputs below are raw bytes, not hex.

## Authenticate the session

Let H be the final Noise handshake hash. Generate independent random 32-byte S on sender and R on receiver. In strict order send type 1 messages with these t and v fields.

1. Sender pair.commit, v = hex(SHA256(H || S)).
2. Receiver pair.nonce, v = hex(R).
3. Sender pair.reveal, v = hex(S). Receiver checks commitment before continuing.

Both show the first four bytes of SHA256(H || S || R) as unsigned big-endian modulo 1000000, padded to six decimal digits. The test case of three 32-byte all-zero inputs gives 871441. Each sends `{"t":"pair.confirm","ok":true}` only when the user confirms a visual match. Require both confirmations before sharing any metadata. Cancel on mismatch. Give every prompt a fresh local identifier. Handle confirmation only for the prompt that displayed that button. A delayed click on the code must never accept the file list or confirm another session.

## iOS timeouts

These are local iOS limits. The peers do not negotiate them.

- When the whole app enters the background, iOS dismisses unapproved prompts and closes the connection. A transient inactive state or another active iPad window does not interrupt the transfer. Pair again and retry the same ordered offer to resume. If final confirmation was in flight, check for an already published copy first.
- Each pending TCP write normally has 60 seconds. The first read has 60 seconds. After the first bytes arrive, each subsequent read normally has 300 seconds. These deadlines apply per socket operation, including reads that return just part of a frame.
- Each local confirmation prompt (code comparison or file review) expires after 240 seconds. Allow time for the other person to answer before giving up on the connection.
- After approval both ends rehash the agreed prefix. A faster peer may start reading or writing while the other is still checking its disk. iOS allows one extra second for each full 32 MiB of prefix, up to two hours, measured from the start of local verification. Subtract elapsed time before adding any remaining allowance to a read or write deadline. Consecutive verified files share this allowance until peer bytes arrive. Successful writes alone do not reset the clock.
- For example, with 80 GiB already received, the allowance is 2,560 seconds. If the local check finishes in 80 seconds, the next read gets 300 + 2,480 seconds. The next incoming bytes clear the allowance. A Windows peer can choose its own local deadlines. Allow for unequal disk speeds to avoid repeated timeouts on the same prefix.
- iOS uses TCP keepalive during silence, including local verification. Cancel and background interruption still close the connection immediately. Do not insert ping or keepalive records into v1. Unexpected records end the session. After a timeout, reconnect, pair again and retry the same ordered offer. If done may have reached the receiver, check for a published copy first.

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

Treat the transfer ID as an opaque lowercase UUID string with 8-4-4-4-12 hex digits. Accept any version and variant bits. The iOS sender formats the first 16 bytes of a manifest hash directly as a UUID, without setting those bits. For example, `15a25f4d-e208-972d-fcbf-a4bbd3e422b3` is valid. Echo the exact string in every reply. Windows senders can choose their own stable ID and must reuse it when retrying the same offer. The hello id is a separate, per-connection value.

- Without negotiated batch support the sender offers one regular file of 0 to 2^40 bytes. Modified is UTC Unix milliseconds. Kind is video, image, gif, audio, project or other, informational only. Validate the basename as TransferPlan.swift does, max 200 UTF-8 bytes. Reject Windows device names and unsafe paths locally. Never overwrite or auto-open. Show name and size before accepting. Check free space.
- Apply the same filename checks before sending and before presenting a received offer. Treat the first literal dot as the extension separator even when a combining mark follows it. Reject leading dots, Unicode line and paragraph separators (U+2028 and U+2029), Unicode control and format characters (Cc and Cf, including U+200D), and trailing spaces or dots. Check the trimmed stem case-insensitively against CON, PRN, AUX, NUL, CONIN$, CONOUT$, and COM or LPT followed by a single digit 1–9 or ¹, ², ³. Reject device names even with extensions. Show names literally, one entry per file.
- Receiver accepts with have empty, or one object `{"i":0,"chunks":"/wE="}` for nine present chunks of nine. Use canonical padded RFC 4648 base64 of ceil(chunkCount/8) bytes. Leave forward slashes unescaped in JSON. Escaping every slash can push a large all-ones bitmap over the 65518-byte record limit. Bit i%8 of byte i/8 denotes chunk i, least significant first. Only contiguous prefixes allowed, spare bits zero. Omit a file from `have` when it has no complete chunks, including a zero-byte file. iOS rejects entries with an empty or all-zero bitmap. Send `"have":[]` when no file has a complete chunk. Discard incomplete trailing bytes and recompute hashes of the retained prefix on both sides.
- Sender sends missing chunks in order, c zero-based, offset = c × chunkSize, length = min(chunkSize, size − offset). Between chunk and chunkEnd send nonempty type 2 records totaling exactly length. Receiver checks the header and SHA-256 of bytes, writes to its private temporary file, replies ack. Wait for each ack before continuing.
- Sender sends done with SHA-256 of the concatenation of all raw 32-byte chunk hashes, including resumed chunks. Empty file skips directly to done with SHA-256 of empty input. Receiver checks digest, discards corrupt partials, flushes and moves to a fresh destination before sending complete. Sender waits for complete. If complete is lost, the receiver still owns a verified copy. Ask the sender to check the destination before retrying when the final reply is missing. A new offer after successful publication creates a separate copy.

Test both directions with 0, 1, 65519, 4194304 and 4194305 bytes, a multi-GB recording, cancellation and reconnection, wrong code, modified prefix, duplicate name and truncated frame. Compare final file hashes. Native interoperability and throughput are pending real devices.

## Multi-file extension

Both peers must include `"batch1"` in the hello features array to enable it. Otherwise retain all single-file behaviour. A multi-file selection against a legacy receiver must prompt the sender to select one file. No extra TCP streams, pairing steps or message types.

1. One offer holds 1–64 regular files totaling at most 2^40 bytes. Indices i are zero-based and match array order. Require unique case-insensitive basenames, rejecting trailing spaces, trailing dots and Windows device names. Show every name, count and aggregate size before one acceptance.
   For collision checks, apply the full locale-independent Unicode uppercase mapping to the basename, then normalize to NFC. Windows filesystem comparisons alone can miss collisions. For example, iOS rejects a batch containing both `Straße.mov` and `STRASSE.mov`, or both `Café.mov` and `Cafe` + U+0301 + `.mov`. Recheck for conflicts on the destination filesystem before publishing.
   When sending local files with colliding names, iOS reserves all original names first. It keeps the first occurrence and adds a space and the first available number from 2 before the last extension on later copies, shortening the stem if needed to stay within 200 UTF-8 bytes. For example, two `clip.mov` files followed by `clip 2.mov` become `clip.mov`, `clip 3.mov`, `clip 2.mov`. These are the names in the reviewed offer and the retry manifest. Never rename or accept duplicates in an incoming offer.
2. Keep the same ordered manifest and transfer UUID for retry. Cache partials privately by the complete offer. Return one have entry per file with any complete prefix, including finished files. Reject duplicate or invalid indices. Re-hash all retained bytes before publishing. A file with a complete short final chunk may include that chunk in its prefix.
3. Process files in array order. Set f in chunk, chunkEnd and ack to the file index and restart c at zero per file. Skip complete prefixes. Display current file ordinal, total file count and byte progress for the current file. Cancel by closing the socket and retaining private partials.
4. Send one done containing all file digests in offer order, even for empty and previously completed files. Validate every digest before publishing the directory as one unit. Reply with a single complete. On integrity failure, discard the invalid cached data. If a decoded `done` fails the final comparison, iOS clears the cached contents of the entire batch, even files whose digests matched. On each retry use only the new `accept.have` to determine what to skip. Earlier acknowledgments do not guarantee retained chunks.

For a two-file offer with sizes 1 and 4194305, have equal to `[{"i":0,"chunks":"AQ=="},{"i":1,"chunks":"AQ=="}]` leaves just one byte to send with f=1, c=1 and offset=4194304.

## Interruption and retry

- Decline a code or offer by closing the connection. Do not send a refusal record. Tie both acceptance and rejection to the visible prompt. A declined retry must reveal no cached progress, and leaves a previously accepted prefix untouched.
- On restart, pair again and review the full offer before revealing any resume state. The iOS cache is private and the OS may evict it. Retry with the same file order, names, sizes, modified times, kinds and transfer UUID. Keep the exact Unicode spelling of each offered name. Changing a composed é to e + U+0301 can restart the whole batch even though the names compare equal. Derive progress from the new receiver's reply, never from remembered trust or a saved project path.
- iOS records local file identity immediately after selection, before discovery. It rechecks the full selection after pairing before sending the offer and checks each open file before sending its bytes. Abort if a recording changes, even if the replacement has the same size and date. Keep local file IDs and paths out of the manifest. They do not change the v1 transfer ID.
- Before accepting, check free space for the bytes still needed. If a write runs out of space, do not acknowledge it. Roll back the incomplete write, close the connection and keep the verified prefix for a future retry. Verify the full digest and flush the staged files before publishing. Check each staged file still matches the version hashed before publishing the batch. On a local change, iOS drops the changed cache entry and aborts the transfer.

## Noise handshake test vector

For testing only, use the standard preamble and 32-byte private keys filled with 01 (sender static), 02 (receiver static), 03 (sender ephemeral), 04 (receiver ephemeral). Use handshake payloads empty, hex 01, hex 02 instead of hello JSON. Compare lowercase hex. The handshake nonce is **1** when encrypting the initiator static key in message 3. Message 2 already used nonce 0 for its payload under the same key. Reset to zero on the next MixKey.

- Final handshake hash `199523f18aa3153befe91f2bf93e6ba1d65fc7dbd301b8e72828e06cb750a71f`
- Sender transport key `57dd3802ffbaa50ec09f2273e24e7676b6bfaea55cb2b6790ebf213b185350c1`
- Receiver transport key `b5b137a6f2200c7d458fbe6b9b7472d7104c1ea67d80118b3111fdf522286807`

The full responder frame payload and expected sender reply are in App/Tests/NearbyCryptoTests.swift.

## Pairing and transport test vector

Continue from the keys and handshake hash above. For this test only, S is 32 bytes of hex 05 and R is 32 bytes of hex 1c. The sender commitment is `92e4908d15187ff583851bda973853c4ab1744d0c3458aa97356d97aaf0739d0`. Display **077509**, including the first zero.

These frames include the four-byte length. Encrypt byte 01 followed by compact UTF-8 JSON with keys sorted alphabetically, no spaces or newline. For the confirmations use exactly `{"ok":true,"t":"pair.confirm"}`. Either peer can confirm first. Continue each direction’s own counter. For counter 1 the nonce bytes are `000000000100000000000000`.

- Sender 0, pair.commit — `0000006b2effe80277a5b405fac8113d7d70268c3af300ce16125e2e4e17632506440c32eb4570650c89505e8267f66077444b5b3fab280024ff459f4c4904b490e475aa744e96e1ae2673036d074d90bf73e940caf105d2cf816bbefa6686298a976eb7a509ef2341a5df17a60526`
- Receiver 0, pair.nonce — `0000006aa49b1709125b96c040ba6b401fa202107fc11e12ac78af9aae0770c46c3d1dcd6b9d980cef144ae054508ea9b4d1ff245380d6db6457f304f00cd3836490bb92136e6e4a77536ae2288ac48fb2e5c67cc663aba73c6d54fd39690c18117ba525a985c4e67ae84c7bbd56`
- Sender 1, pair.reveal — `0000006b29b995331b329292bdc8154029ee419064b2e32cc0fdc380786efaf9dc889a24068313540253862352c802cbfaa2b8ea71f83e63136667d61d014f3636a8bf300ce9374606bdb5cdab8bee8b9990219a169cb4f2203686ece5dd4f2228fc6743e56d06095c16dfb4a04c82`
- Receiver 1, pair.confirm — `0000002fd25400c51734cecfacc23ecd529b45949f47efa6f24d5c7fcd5ce07400f8451c6a11c3c6a0ebd24677bd5895a7849a`
- Sender 2, pair.confirm — `0000002fe340a1482f4fbdd63516bbfa534016e1caadc373dea91d7b8a0a56217c726b86445efd466452f1c3682a72117e1776`

The matching Swift test is `NearbyCryptoTests.testTransportPairingVectorsAndLeadingZero`. For a resume test, offer five files of 0, 1, 65519, 4194304 and 4194305 bytes in this order. For each file, repeat bytes 00 through ff and truncate to size. Drop the connection after acknowledging chunk 0 of file 4. Pair again with fresh keys and the same offer. With all acknowledged chunks intact, expect this `have` value.

```json
[{"i":1,"chunks":"AQ=="},{"i":2,"chunks":"AQ=="},{"i":3,"chunks":"AQ=="},{"i":4,"chunks":"AQ=="}]
```

Only file 4, chunk 1 at offset 4194304 remains. Its body is one byte, hex 00. Both sides must still include all five digests in the final comparison.
