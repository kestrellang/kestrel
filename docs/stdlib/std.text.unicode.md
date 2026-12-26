# std.text.unicode

## enum `GraphemeBreakProperty`

```kestrel
public enum GraphemeBreakProperty
```

One of the UAX #29 Grapheme_Cluster_Break property values.

Returned by `Char.graphemeBreakProperty`. Variant names match the Unicode property
labels — see UAX #29 for the precise definitions and the boundary
rules (GB1–GB999) that consume them.

### Representation

A 14-state tag enum (no payload). `ordinal()` gives the numeric
encoding used by the stage-2 lookup table.

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

### Members

#### case `CR`

```kestrel
case CR
```

Carriage Return (`U+000D`).

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

#### case `Control`

```kestrel
case Control
```

Other control characters that always force a break.

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

#### case `Extend`

```kestrel
case Extend
```

Combining marks and other extending characters.

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

#### case `L`

```kestrel
case L
```

Hangul leading consonant jamo (L).

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

#### case `LF`

```kestrel
case LF
```

Line Feed (`U+000A`).

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

#### case `LV`

```kestrel
case LV
```

Hangul precomposed LV syllable.

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

#### case `LVT`

```kestrel
case LVT
```

Hangul precomposed LVT syllable.

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

#### case `Other`

```kestrel
case Other
```

Default class — anything not in another category.

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

#### case `Prepend`

```kestrel
case Prepend
```

Prepended concatenation marks.

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

#### case `RegionalIndicator`

```kestrel
case RegionalIndicator
```

Regional Indicator codepoints (used to form flag emoji in pairs).

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

#### case `SpacingMark`

```kestrel
case SpacingMark
```

Spacing combining marks.

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

#### case `T`

```kestrel
case T
```

Hangul trailing consonant jamo (T).

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

#### case `V`

```kestrel
case V
```

Hangul vowel jamo (V).

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

#### case `ZWJ`

```kestrel
case ZWJ
```

Zero Width Joiner (`U+200D`).

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

#### function `ordinal`

```kestrel
func ordinal() -> Int32
```

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

### Implements `Equatable`

#### function `isEqual`

```kestrel
public func isEqual(to: GraphemeBreakProperty) -> Bool
```

Equality by ordinal — same variant, same value.

_Defined in `lang/std/text/unicode/grapheme_tables.ks`._

### Implements `Matchable`

## field `unicodeVersion`

```kestrel
public let unicodeVersion: String
```

Unicode version these tables track. Bump alongside the regeneration
of the underlying `data/*.bin` files.

_Defined in `lang/std/text/unicode/case_tables.ks`._

