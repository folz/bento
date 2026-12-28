# Conformance to the BitTorrent specifications

This report compares Bento with the specifications it implements: BEP-3 for
bencoding and torrent files, BEP-9 and BEP-53 for magnet links, and the parts of
BEP-12, BEP-19, BEP-47 and BEP-52 that it reads. The tests in `test/spec_model/`
do the comparing, against a model of BEP-3's grammar and of the rules the other
BEPs set.

**Bencoding conforms.** By default, the decoder accepts exactly what BEP-3
allows, returns the right value, and reports where invalid input stops being
valid. The one exception is a documented limit of 1,024 digits for integers. The
encoder only emits what BEP-3 allows, unless it is given an `OrderedDict` or a
`Fragment`.

**Torrent files and magnet links conform** as well, apart from the deliberate
differences below. Info-hashes are right, even for files with unsorted or
repeated keys.

**One deviation is open:** `Bento.torrent/1` does not read v2 torrents.

## What `torrent/1` leaves out

**v2 torrents.** They describe their files in `file tree` instead of `length`,
`files` and `pieces` (BEP-52). `torrent/1` refuses them with an error that says
so, and of hybrid torrents it only returns the v1 part. `magnet/1` and
`Metainfo.info_hash_v2/1` support both kinds.

Support in `torrent/1` needs new fields or a new struct. That can be added
without breaking existing code.

BEP-52 also requires the following, which no function checks:

* The `piece length` is "a power of two and at least 16KiB".
* The `piece layers` are present and match the hashes in the file tree.
* Both parts of a hybrid torrent "describe the same data in the same order".
  Clients that join both swarms with the hashes from `magnet/1` "must validate
  that the content (file names, order, piece alignment) is identical" themselves.

**Web seeds and file attributes.** `url-list` (BEP-19) and the `attr` of files
(BEP-47) are ignored like unknown keys. So padding files look like content, and
symlinks like other files. `magnet/1` considers both keys.

## Deliberate differences

**Integers have at most 1,024 digits.** BEP-3 says "Integers have no size
limitation." The limit protects against slow conversions, and libtorrent already
stops at 64 bits. The encoder has no limit, so Bento cannot read everything it
writes, for example `10 ** 1024`. (String lengths are limited to 16 digits, but
no input is that long.)

**Magnet links have at most 10,000 parameters, keywords and select-only items,**
and numbers of up to 20 digits. No BEP sets a limit. This one keeps short items
from taking up many times the size of the link in memory.

**Magnet links with a foreign topic are rejected,** even if they have a
BitTorrent topic as well: `xt=urn:sha1:...&xt=urn:btih:...`. BEP-9 does not
mention this case, and libtorrent accepts such links.

**`magnet/1` falls back to `announce`** if `announce-list` is present but has no
usable URL. BEP-12 says that "the client will ignore the "announce" key" then.
libtorrent falls back as well.

**`torrent/1` accepts some torrents that BEP-3 does not allow:**

* those without `announce`, since trackerless torrents (BEP-5) have none,
* names and paths that are not UTF-8. Such torrents exist, which is what the
  `name.utf-8` key is for, and libtorrent accepts them,
* symlinks without `length` and padding files without `path` (BEP-47).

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

* `torrent/1` checks the info dictionary against BEP-3, but not the types of
  other values: `announce`, `comment` or `private`, for example, can be anything.
* `magnet/1`, `Metainfo.info_hash/1` and `Metainfo.info_hash_v2/1` only check
  whether the info dictionary has `pieces` or a `meta version`. The first two
  return a hash for `d4:infod6:pieces1:xee`, although `torrent/1` refuses it.
* Magnet parameters have to be in lower case: a link with `XT=` instead of `xt=`
  has no topic for Bento. BEP-9 does not say anything about case, and libtorrent
  accepts both.
* `Magnet.parse/1` accepts bytes that a URI may not contain (RFC 3986), such as
  spaces and quotes. So does libtorrent.
* A `:keys` function that maps two keys to the same one drops a pair without
  notice: with `&String.downcase/1`, `d1:Ai1e1:ai2ee` becomes `%{"a" => 1}`.
* `nil` is encoded as `null`, but as `nil` if it is a key.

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

**Torrent files:** 28,016 torrents that combine valid, missing and broken values
of every field that BEP-3 defines. `torrent/1` has to accept 48 of them, and no
others. Also file trees up to two levels deep, and arbitrary values in each
field.

**Magnet links:** each parameter in turn, for example every percent escape,
11,342 peer addresses, and every combination of 3 out of 13 parameters.

**Not covered:**

* The 255 states are those of the model. If the decoder did something different
  only at a depth of, say, 1,000 containers, these tests would not notice.
* BEP-52's hash trees. Neither Bento nor these tests verify them.
* Other implementations. They were compared by hand, not in the tests.

## Running the tests

```shell
mix test test/spec_model          # part of `mix test`, takes a few seconds
mix test --only spec_deviation    # fails until `torrent/1` reads v2 torrents
mix test --only lockstep          # traces the parser, takes about 20 seconds

# Every input of up to 8 bytes, takes a few minutes. The default is 5.
BENTO_MODEL_DEPTH=8 mix test test/spec_model/bencoding_test.exs
```

If you find another deviation, add a test for it that is tagged
`:spec_deviation`, and describe it here. Whoever fixes it removes both the tag
and the description.
