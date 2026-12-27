# Conformance to the BitTorrent specifications

This report compares Bento at commit 8759a52 (2.0.0, unreleased) with the
specifications it implements: BEP-3 for bencoding and torrent files, BEP-9
and BEP-53 for magnet links, and the parts of BEP-12, BEP-19, BEP-47 and
BEP-52 that it reads. The tests in `test/spec_model/` do the comparing, against
a model of BEP-3's grammar and of the rules the other BEPs set.

**Bencoding conforms.** By default, the decoder accepts exactly what BEP-3
allows, returns the right value, and reports where invalid input stops being
valid. The one exception is a documented limit of 1,024 digits for integers
(D13). The encoder only emits what BEP-3 allows, unless it is given an
`OrderedDict` or a `Fragment`. Info-hashes are right, even for files with
unsorted or repeated keys.

**Torrent files and magnet links deviate** as listed below. What matters most
is that `Bento.torrent/1` accepts files that are not valid torrents, although
it promises otherwise (D2), and that `Bento.Magnet.parse/1` can return
truncated info-hashes (D1).

## Deviations

| | What happens | Impact | Fix |
|---|---|---|---|
| [D1](#d1) | `Magnet.parse/1` accepts padded base32 and returns 16 to 19 bytes as an info-hash | high | one line |
| [D2](#d2) | `torrent/1` accepts any `info` dictionary with a `length` or `files` key | high | small, breaking |
| [D3](#d3) | `torrent/1` rejects v2-only torrents and drops the v2 part of hybrid ones | medium | needs a design |
| [D4](#d4) | Torrents of a future version are accepted, or get a misleading error | medium | small |
| [D5](#d5) | Symlinks can make a magnet link lose its length; some invalid file trees get one | low | small |
| [D6](#d6) | Keywords with some Unicode spaces come back as two keywords | low | one line |
| [D7](#d7) | Improper lists and malformed `OrderedDict`s raise the wrong exception | low | small |
| [D8](#d8) | `keys: :atoms` raises on keys that cannot be atoms | low | small |
| [D9](#d9) | `x.pe` accepts impossible IPv4 addresses | low | small |
| [D10](#d10) | `torrent/1` reports absent fields as if they were present | low | small, breaking |
| [D11](#d11) | The result of `torrent/1` cannot be encoded | low | small |
| [D12](#d12) | Three statements in the documentation are wrong or missing | low | documentation |

D1 to D10 have tests that fail until they are fixed; see
[Running the tests](#running-the-tests).

Suggested order: D1 and D4 to D9 are small and independent of each other. D2
and D10 change what `torrent/1` returns, so they are best done before 2.0.0 is
released. D3 needs a decision about the API first.

The fixes for D1 to D10 have been tried out together, with only a stub for D3.
All tests passed after one change to an existing test: the generator of random
hosts in `test/property_test.exs` produces all-digit hosts, which D9 rules out.

### D1

> clients should also support the 32 character base32 encoded info-hash
> (BEP-9)

`Magnet.parse/1` counts `=` padding as part of the 32 characters. A link with
31 characters and one `=` gives `{:ok, magnet}` with a 19-byte `info_hash`; 16,
17 and 18 bytes are possible too. No torrent has such a hash, and `to_string/1`
raises on the result. libtorrent rejects these links.

**Fix:** in `btih!/1` in `lib/bento/magnet.ex`, match
`{:ok, <<hash::binary-size(20)>>}` instead of `{:ok, hash}`.

### D2

`torrent/1` "ensures the data is a valid torrent metainfo file", according to
its documentation. It only checks that `info` is a dictionary with a `length`
or `files` key: `d4:infod6:lengthi-1eee` is accepted.

The tests combine valid, missing and broken values for all fields into 28,016
torrents. 48 of them are acceptable, and `torrent/1` accepts those, but also
27,552 of the others. The torrents that break exactly one rule show which rules
are missing:

| BEP-3's rule | Torrents | Bento accepts | libtorrent accepts |
|---|---|---|---|
| `info` is a dictionary | 4 | 0 | 0 |
| `name` is a string | 10 | 10 | 0 |
| `piece length` is a positive number | 40 | 40 | 0 |
| `pieces` is a string | 10 | 10 | 0 |
| the length of `pieces` is a multiple of 20 | 3 | 3 | 0 |
| `pieces` has one hash for each piece | 5 | 5 | 0 |
| there is a `length` or `files`, "but not both or neither" | 14 | 12 | 4 |
| `length` is a number of bytes | 4 | 4 | 0 |
| `files` is a list of dictionaries | 2 | 2 | 0 |
| each file has a `length`, a number of bytes | 6 | 6 | 0 |
| each file has a `path`, a list of strings | 3 | 3 | 0 |
| the `path` is not empty | 1 | 1 | 0 |

If both `length` and `files` are there, `torrent/1` returns a multi-file
torrent, while `magnet/1` uses `length`, as libtorrent does.

**Fix:** check these rules, but do not require

* `announce`, since trackerless torrents (BEP-5) have none,
* names in UTF-8. BEP-3 does, but torrents without them exist, which is what the
  `name.utf-8` key is for, and libtorrent accepts them,
* the `path` of padding files and the `length` of symlinks (BEP-47).

### D3

BEP-52 (v2) torrents describe their files in `file tree` instead of `length`,
`files` and `pieces`. `torrent/1` answers "missing info.files or info.length"
to them, although `magnet/1` and `Metainfo.info_hash_v2/1` support them. Of
hybrid torrents it only returns the v1 part. `meta version`, `file tree` and
`piece layers` are ignored like unknown keys. So are `url-list` (BEP-19) and the
`attr` of files (BEP-47), which means that padding files look like content.

No function checks what BEP-52 requires of a v2 torrent, such as a `piece
length` that is "a power of two and at least 16KiB", or `piece layers` that are
present and match the hashes in the file tree.

**Fix:** add these fields to the structs. Until then, an error that says v2 is
not supported would be clearer.

### D4

> Implementations must check this field first and indicate that a torrent is
> of a newer version than they can handle before performing other validations
> (BEP-52, on `meta version`)

For `meta version` 3, the errors are "missing info.files or info.length"
(`torrent/1`), "missing info.pieces or info."meta version"" (`magnet/1`) and
"Not a v2 torrent" (`info_hash_v2/1`). If the torrent has v1 fields as well,
`torrent/1` and `magnet/1` accept it. libtorrent reports "the torrent file has
an unknown meta version".

**Fix:** check `meta version` first in all three.

### D5

`magnet/1` leaves out the length (`xl`) of a torrent if one of its files has
none. On symlinks, though, "clients implementing with this BEP should not
require their presence" (BEP-47, on `length`), since it is always zero.

The opposite happens for two kinds of file trees that BEP-52 forbids: one whose
root is a file, and one in which a file has siblings, that is, in which it is a
directory as well. These get a length. libtorrent rejects them.

**Fix:** in `lib/bento/magnet.ex`, count symlinks (`attr` contains `l`) as
zero, just like padding files, and return no length for these trees.

### D6

`Bento.Magnet` promises that "rendered URIs always parse back". `to_string/1`
refuses keywords with ASCII whitespace, because `parse/1` would split them. But
`parse/1` also splits at 16 other characters, such as U+2003 (em space) and
U+3000 (ideographic space). A keyword with one of those comes back as two.

**Fix:** in `keywords_param/1`, refuse a keyword if `String.split(word) !=
[word]`.

### D7

`encode/2` is documented to return `{:error, %Bento.EncodeError{}}`, and
`Magnet.to_string/1` to raise `Bento.MagnetError`. For improper lists such as
`[1 | 2]`, both raise `FunctionClauseError`. So does `encode/2` for an
`OrderedDict` with entries that are not pairs.

**Fix:** add clauses for these values.

### D8

> strings including dictionary keys are arbitrary byte sequences (BEP-52)

With `keys: :atoms` or `:atoms!`, `decode/2` raises on keys that are not UTF-8
(`ArgumentError`) or are longer than 255 characters (`SystemLimitError`). It
should return an error, as for all other input: the README says decoding "must
always return a positioned error and never crash".

**Fix:** return a `SyntaxError` with the position of the key. `:atoms!` also
raises on unknown atoms, but an existing test asks for that.

### D9

BEP-9 allows peers of the form "hostname:port, ipv4-literal:port or
[ipv6-literal]:port". `parse/1` also takes numbers that are no IPv4 address,
such as `999.999.999.999:80`, `1.2.3:80` and `01.02.03.04:80`. They cannot be
hostnames either, since the last label of those is alphabetic (RFC 1123, 2.1).

**Fix:** if a host has only digits and dots, require an IPv4 address without
leading zeros.

### D10

If a torrent has no `announce-list`, `torrent/1` returns `[[]]` for it. If it
has no `creation date`, it returns 1970-01-01. Neither can be told from a
torrent that has these values. It matters for `announce-list`, whose presence
tells clients to ignore `announce` (BEP-12). The typespec is also wrong: it says
`integer()` for the date, which is a `DateTime`.

The cause is that the defaults of the struct double as the types that
`Decoder.transform/2` converts to.

**Fix:** default to `nil`, and keep the types elsewhere.

### D11

`raw |> Bento.torrent!() |> Bento.encode()` fails, because the creation date is
a `DateTime`, which cannot be encoded. If that were fixed, fields that are `nil`
would be written as the string `null`. No specification is involved, and there
is no test for this.

**Fix:** convert the date and skip `nil` when encoding `Metainfo.Torrent`, or
document that it is read-only.

### D12

* `Bento.Parser` says that the digit limit comes from `Application.get_env/3`.
  It is read at compile time, as the changelog says. Setting it at runtime has
  no effect.
* `torrent/1` should warn that `name` and `path` are passed on as they are.
  BEP-52: "path components exactly matching '.' and '..' must be sanitized
  since they could lead to directory traversal attacks".
* The README says that BEP-3 forbids duplicate keys, but BEP-3 only asks for
  sorted order.

## Deliberate differences

**D13: integers have at most 1,024 digits.** BEP-3 says "Integers have no size
limitation." The documented limit protects against slow conversions, and
libtorrent already stops at 64 bits. The encoder has no limit, so Bento cannot
read everything it writes, for example `10 ** 1024`. Recommendation: keep the
limit, but make it an option of `decode/2`. (String lengths are limited to 16
digits, but no input is that long.)

**D14: magnet links with a foreign topic are rejected,** as documented, even if
they have a BitTorrent topic as well: `xt=urn:sha1:...&xt=urn:btih:...`. BEP-9
does not mention this case, and libtorrent accepts such links. Recommendation:
ignore foreign topics if there is a BitTorrent one.

**D15: `magnet/1` falls back to `announce`** if `announce-list` is present but
has no usable URL. BEP-12 says that "the client will ignore the "announce" key"
then. libtorrent falls back as well. Recommendation: keep it, and document it.

## Where BEP-3 leaves room

BEP-3 does not mention repeated keys or data after the value, and only implies
that string lengths have no leading zeros. Bento is strict in all three cases.
This is how it compares with other implementations:

| Input | BEP-3 | Bento | fastbencode 0.3.12 | bencode.py 4.1.0 | bencoder.pyx 3.0.4 | libtorrent 2.1.3 |
|---|---|---|---|---|---|---|
| `i03e`, `i-0e` | invalid | rejects | rejects | rejects | rejects | accepts |
| unsorted keys | invalid | rejects | rejects | accepts | accepts | accepts |
| repeated keys | not mentioned | rejects | rejects | accepts | accepts | accepts |
| `03:foo` | implied to be invalid | rejects | rejects | rejects | rejects | accepts |
| data after the value | not mentioned | rejects | rejects | rejects | rejects | accepts |
| 1,025-digit integer | valid | rejects | accepts | accepts | accepts | rejects |

With `dicts: :lenient` or `:ordered`, `decode/2` accepts unsorted and repeated
keys. `torrent/1` has no such option, so it cannot read files that `magnet/1`
can.

The bencoded example in BEP-52 is itself invalid: it has `5:length` for
`6:length`. Bento is right to reject it.

## Smaller observations

* A `:keys` function that maps two keys to the same one drops a pair without
  notice: with `&String.downcase/1`, `d1:Ai1e1:ai2ee` becomes `%{"a" => 1}`.
* `nil` is encoded as `null`, but as `nil` if it is a key.
* The encoder's documentation lists `Stream`, but streams that are functions,
  such as those of `Stream.unfold/2`, are refused.
* The README says that encoding "always produces canonical Bencoding".
  `OrderedDict` and `Fragment` are exceptions.
* `Magnet.parse/1` accepts bytes that a URI may not contain (RFC 3986), such as
  spaces and quotes. So does libtorrent.

## How this was checked

**The model.** `test/spec_model/bep3_helper.exs` contains BEP-3's grammar
twice: as a state machine that reads one byte at a time, and as a generator of
valid encodings. A test checks that they agree on the 20,979 encodings of up to
8 bytes that can be made from a small set of characters.

**The decoder**, in each of the modes `:strict`, `:lenient` and `:ordered`:

* *Every state.* There are infinitely many inputs, but what may follow at any
  point only depends on what is being read, on the two innermost containers,
  and on whether there are more around them. That makes 255 states. The tests
  bring the decoder into each of them and try all 256 bytes. After each byte
  they try several continuations, chosen so that a decoder in the wrong state
  gets at least one of them wrong. Another test proves that they are sufficient.
  The order of keys is tested separately, with all pairs of keys of up to one
  byte and a selection of longer ones.
* *Every short input.* All strings of up to 5 bytes, and up to 8 for this
  report. The last byte takes all 256 values. The bytes before it take 11, as
  the grammar treats every other byte like one of those. Strings are not
  extended once they are invalid, because the decoder has to report that byte.
* *The inside.* On request, a test traces the private functions of the parser,
  and compares its position, stack and values with the model after every byte.

**The encoder:** each supported and unsupported type, in each position it can
have in a container.

**Torrent files:** the 28,016 torrents of D2, file trees up to two levels deep,
and arbitrary values in each field.

**Magnet links:** each parameter in turn, for example every percent escape, 8,433
peer addresses, and every combination of 3 out of 13 parameters.

**The tests themselves:** 565 small errors were planted in the parser, the
encoder, and the magnet and metainfo modules, one at a time. The test suite
caught 523 of them. Of the other 42, 21 do not change what the code does, and 21
only change the wording of an error message.

**Not covered:**

* The 255 states are those of the model. If the decoder did something different
  only at a depth of, say, 1,000 containers, these tests would not notice.
* BEP-52's hash trees. Neither Bento nor these tests verify them.
* Other implementations. They were compared by hand, not in the tests.

## Running the tests

```shell
mix test test/spec_model          # part of `mix test`, takes a few seconds
mix test --only spec_deviation    # D1 to D10, fail until fixed
mix test --only lockstep          # traces the parser, takes about 20 seconds

# Every input of up to 8 bytes, takes a few minutes. The default is 5.
BENTO_MODEL_DEPTH=8 mix test test/spec_model/bencoding_test.exs
```

To close a deviation, remove `@tag :spec_deviation` from its tests, and its
entry from this report.
