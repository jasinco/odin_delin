# odin_delin

[![CI](https://github.com/jasinco/odin_delin/actions/workflows/ci.yml/badge.svg)](https://github.com/jasinco/odin_delin/actions/workflows/ci.yml)

A fast parser for [DeLiN](https://delin-lang.github.io/delin/) (`.dln`) 0.1.0 in Odin. DeLiN is a
superset of JSON for configuration: the outer braces, quotes around simple keys and commas between
lines are optional, `#` starts a comment, `a.b: 1` nests, and lines that start with `\\` are raw text.

```odin
import delin "odin_delin"

v, err := delin.parse(text, arena_allocator)
if e, bad := err.?; bad do fmt.eprintfln("%d:%d: %s", e.line, e.col, e.msg)

root := v.(^delin.Object) // a file can also be one array or scalar
if port := delin.get(root, "port"); port != nil do fmt.println(port.value.(i128))
```

Use an arena or the temp allocator: there is no destroy. Strings without escapes point into the
source, so keep it as long as the result.

Needs Odin dev-2026-12 or later: it uses `core:strconv` procedures that older versions don't have.
[mise](https://mise.jdx.dev) installs the version in `mise.toml` with `mise install`.

## How it works

| File          | What it does                                                                         |
| ------------- | ------------------------------------------------------------------------------------ |
| `scan.odin`   | Finds the tokens with SIMD, 64 bytes at a time, and checks UTF-8. AVX2 if there is.  |
| `build.odin`  | Makes the tree from the tokens.                                                      |
| `memory.odin` | Memory blocks for the tree, and the check for duplicate keys in linear time.         |
| `scalar.odin` | A simple parser that is only used to say what is wrong with a source, and where.     |

The scanner uses the method of [simdjson](https://github.com/simdjson/simdjson), extended for
comments and raw text.

## Speed

GB/s, best run, one core of an AVX2 laptop. The first three files are from
[simdjson-data](https://github.com/simdjson/simdjson-data); `config.dln` is 1.7 MB of generated
DeLiN with comments, dotted keys and raw text.

| File                | first version | this parser | simdjson 5.6.0 (DOM) |
| ------------------- | ------------: | ----------: | -------------------: |
| `twitter.json`      |          0.31 |        2.33 |                 4.43 |
| `citm_catalog.json` |          0.32 |        2.50 |                 4.55 |
| `canada.json`       |          0.26 |        0.84 |                 1.29 |
| `config.dln`        |          0.06 |        0.70 |                    – |

So it is about half to two thirds as fast as simdjson. The two don't do the same work: simdjson
writes a compact tape and accepts duplicate keys, this makes a tree of Odin values and rejects them,
as DeLiN requires.

    odin build bench -o:speed -out:bench.bin && ./bench.bin twitter.json

Build with `-o:speed`. Without optimization the AVX2 scanner is not used.

## Tests

    odin test . -o:speed
    odin test . -o:speed -define:FUZZ_ROUNDS=4000000

The tests compare the fast parser with the simple one on random and damaged sources, on sources that
end at a page that can't be read, and with too little memory. For the
[conformance suite](https://github.com/delin-lang/delin/tree/main/conformance), which passes:

    odin build to_json -out:to_json.bin
    node <delin>/conformance/runner.mjs --decoder ./to_json.bin

`ci/test.sh` runs all of this and more, as CI does: every optimization mode, the address sanitizer,
a long fuzz run, the conformance suite, and compiling for other targets. It needs Node and git.

## License

[MIT](LICENSE)
