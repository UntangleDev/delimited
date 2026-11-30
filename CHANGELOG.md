# Changelog

This project follows [Semantic Versioning](https://semver.org/).

## Unreleased

## 0.5.0

### Breaking

- Reject duplicate terms, duplicate file spellings, and `nil` terms when
  compiling an `{:enum, values}` type so every enumeration is injective in both
  directions.
- Return `:missing_header_row` when `headers: true` and the input ends while
  `skip_rows` still has rows to discard, under both delimited and fixed layouts.
- Reject negative byte options, comment bytes equal to the delimiter or quote
  character, layout-inapplicable dialect and embed options, non-boolean embed
  `:required` values, invalid embed `:at` or `:prefix` values, `nil` embed
  names, and non-atom schemas with `ArgumentError`.
- Reject empty `:format` lists, non-binary formats, trailing `%`, and duplicate
  temporal components at compile time. Require exact digit counts for `%Y`,
  `%y`, `%M`, `%S`, and numeric directives adjacent without a separator.
- Refuse line-framed fixed-width values and headers that contain a line feed,
  end a record with a carriage return, or start a record with the declared
  comment byte.
- Reject non-finite `Decimal` values (`NaN`, `Infinity`) in `Type.dump/3` as
  `:dump_failed` rather than returning text that fails write-time read-back.

### Other changes

- Preserve a one- or two-byte prefix of the UTF-8 byte order mark when the input
  ends before the mark is complete. The delimited parser now reads those bytes
  as field data instead of discarding them, and the fixed-width framer frames
  them under short fixed record lengths instead of reporting `:record_too_short`.
- Import `field/1` inside `delimited_schema` so omitting the type defaults to
  `:string` as documented.
- Correct the `:utc_datetime` error description to state that an offset is
  required.
- Quote column 1 in delimited output when it starts with the declared comment
  byte, and anchor formula-escaping numeric checks with `\A...\z`.
- Allow optional embedded groups to read and write `nil` even when the embedded
  schema declares `required: true` fields; enforce child requirements only when
  the group is present.
- Populate `:schema` on parse and framing errors, `:path` on errors returned by
  `write/4`, `:schema` and `:line` on prelude errors, `:column` on field write
  errors, and `:dump_failed` on the embed field when an embedded value is not a
  map or `nil`. Return `:io_error` with `operation: :read` from `read/3` when
  reading from an open file fails.
- Copy retained fixed-width string slices so returned structs do not pin raw
  input chunks in memory.

## 0.4.0

### Breaking

- Refuse a value before writing it when the declared read path would reject it
  or return a different term. This covers required fields and embeds, non-nil
  defaults, null-marker collisions, trimming, fixed-width padding, temporal
  precision, and custom types whose callbacks are not inverses. The new
  `:unrepresentable_value` reason reports the values that would differ.
- Refuse a call-site format or option that changes a compiled schema's layout.
  A layout determines field positions and embedded shapes when the schema
  compiles, so changing it at runtime could crash or read the wrong columns.

### Other changes

- Record whether an `:io_error` occurred while opening, writing, or closing the
  file, and give an action for that operation. A delayed close failure no longer
  reports that the file could not be opened.
- Correct the public contract for headerless extra cells, formatted dates,
  encoding, embedded map shapes, formula escaping, and partial writes.
- Remove repeated pattern compilation from the default writer. Deciding whether
  a cell needs quoting handed `:binary.match/2` a fresh pattern list for every
  cell, so `quoting: :always` was beating the default. A direct byte scan took
  the then-current default write benchmark from 67.2 ms to 15.5 ms. After adding
  write-time read-back validation, the current path takes 25.1 ms and remains
  2.0 times faster than always quoting on the recorded fixture.
- Add a benchmark suite under `bench/`, with what it found recorded in
  `bench/README.md`.

## 0.3.0

### Embedded schemas

- Add `embeds_one/3` and `embeds_many/3`, so that a group of columns a file
  carries more than once is declared once:
  `embeds_one :billing, Address, prefix: "billing_"`. Two copies of a column
  list drift apart, and the way they drift is one group quietly reading
  another's columns.
- `embeds_many` repeats a group a declared number of times, numbering the
  copies through a `{n}` in its prefix: `count: 2, prefix: "item_{n}_"`.
- Under the fixed layout an embed says where its bytes start instead of
  carrying a prefix, and the embedded schema's own positions are counted from
  there. Repeated blocks follow one another by the embedded schema's width, or
  by a declared `:stride`.
- Read a group whose every column is empty as `nil`, recursively, and write
  `nil` back as empty columns, which is the rule the fixed layout already used
  for a blank field. `required: true` makes an absent group an error.
- An embed is expanded when the schema compiles, so `__delimited__(:fields)`,
  `Delimited.headers/1`, and the fixed-position checks are unchanged and work on
  embedded fields without knowing they are embedded.
- Check embeds when the schema compiles: a module that is not a schema, one
  declared with the other layout, a repeated group with no `:count` or an
  unnumbered prefix, and two embeds claiming the same columns are all build
  failures.
- Field and embed names are now unique within one schema rather than across the
  whole file, so two embeds of the same schema may each hold a `:street`.
  Headers stay unique across the file, except under the fixed layout, where a
  column is identified by where it starts and repeated blocks necessarily repeat
  their names. Both are relaxations: every schema that compiled under 0.2.0
  still compiles and reads the same file.

## 0.2.0

### Breaking

- `:format`, `:at`, `:align`, and `:pad` are now field options, so a custom type
  that took an option under one of those names no longer receives it. Every
  other option is still passed through untouched. Rename the option in the type,
  or read the value from one of the field options that now owns the name.

### Dates and times that are not ISO 8601

- Add the field option `:format`, taking `Calendar.strftime/3`'s directives, so
  that one declaration both reads and writes: `field :invoiced_on, :date,
  format: "%d/%m/%Y"`. Give a list to read a source that uses more than one
  spelling; the first is the one written.
- Check a format when the schema compiles: a directive that cannot be read back
  such as `%A`, a format that never states what its type needs such as `"%Y-%m"`
  for a `:date`, and a format on a type that has none are all build failures.
- Read `%y` through the POSIX century window, where 69-99 are the 1900s and
  00-68 the 2000s. Documented as the guess it is.
- This reverses part of the documented refusal of locale-specific values. A
  thousands separator and a currency symbol are still a custom type's business.

### Other formats and comments

- Add the `:psv` and `:ssv` format names, for pipe- and space-separated files.
- Add `comment: "#"`, which discards a commented line while the file is being
  framed, before any cell is read, so a commented line may hold an unclosed
  quote. Fixed-length blocks have no lines and so have no comments.

### Fixed-width layouts

- Add `layout: :fixed`, where a field is a range of bytes rather than a cell.
  Declare positions 1-based and inclusive, as a file specification writes them:
  `field :account, :string, at: 8..15`.
- Add the field options `:at`, `:align`, and `:pad`. Alignment defaults to the
  right for `:integer`, `:float`, and `:decimal`, and to the left otherwise.
- Add `record_length: N` for a file with no line terminators, alongside the
  default `record_length: :line`.
- Read an all-pad field as its pad value and a blank one as no value, so that
  `"00000000"` is zero and `"        "` is `nil`. Write `nil` blank whatever the
  field's pad, so that the two survive a round trip.
- Refuse, rather than guess at, a record that ends before a declared field
  (`:record_too_short`), a field whose bytes are not valid UTF-8
  (`:invalid_encoding`), and a value wider than the field that must hold it
  (`:value_too_wide`).
- Check positions when the schema is compiled: a field with no position, two
  fields covering the same bytes, a field beyond the declared record length, and
  a position declared on a delimited schema are all build failures.
- Reverse the documented refusal of fixed-width files in `README.md` and
  `AGENTS.md`.

### Dependencies

- Accept Decimal 3.x as well as 2.x for the optional `:decimal` dependency. The
  API this library uses is unchanged across the major version; the test suite
  passes against 2.0.0, 2.4.1, and 3.1.1.
- Document that the version resolved decides what a hostile number does.
  Decimal 3.0 made the IEEE 754 decimal128 limits its defaults, so a cell
  holding `1e1000000000` is refused as it is read; 2.x accepts it and renders
  it in full when writing. `Delimited.Type` and the README now say so, and
  recommend 3.x for files from an untrusted source.

## 0.1.0

- Add `Delimited.Schema`, declaring the columns of a delimited file as a struct
  with `delimited_schema/3` and `field/3`.
- Add `Delimited.read/3`, `read!/3`, `stream/3`, `decode/3`, and `decode!/3` for
  reading, and `write/4`, `write!/4`, and `encode!/3` for writing.
- Add a resumable RFC 4180 parser that reads a file in slices, reports the line
  and column of a failure, and reads the same rows however the input is sliced.
- Add the built-in types `:string`, `:integer`, `:float`, `:boolean`, `:date`,
  `:time`, `:naive_datetime`, `:utc_datetime`, `:decimal`, and `{:enum, values}`,
  and the `Delimited.Type` behaviour for declaring others.
- Add `Delimited.Dialect`, covering the delimiter, quote character, header row,
  null strings, trimming, skipped rows, line ending, byte order mark, and
  formula escaping.
- Add `Delimited.Error`, carrying a reason to match on and a message that states
  the next action.
