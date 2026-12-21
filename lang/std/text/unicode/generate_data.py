#!/usr/bin/env python3
"""
Generates binary Unicode lookup data files for Kestrel.

Generates binary .bin files in data/ directory that are loaded at compile time
via @fileconstant attribute. The .ks source files are now static and don't need
to be regenerated.

Usage:
    python generate_data.py

Requires raw Unicode data files from fetch_unicode_data.py.
"""

import os
import struct
from pathlib import Path
from dataclasses import dataclass
from typing import Optional

UNICODE_VERSION = "15.1.0"
BLOCK_SIZE = 256  # Two-stage lookup: codepoint >> 8 -> block, then block[codepoint & 0xFF]


# ============================================================================
# DATA STRUCTURES
# ============================================================================

@dataclass
class CaseMapping:
    """Case mapping for a single code point."""
    upper: Optional[int] = None
    lower: Optional[int] = None
    title: Optional[int] = None


# ============================================================================
# PARSING (unchanged from generate_tables.py)
# ============================================================================

def parse_unicode_data(path: Path) -> dict[int, CaseMapping]:
    """Parse UnicodeData.txt for simple case mappings."""
    mappings: dict[int, CaseMapping] = {}

    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue

            fields = line.split(";")
            if len(fields) < 14:
                continue

            codepoint = int(fields[0], 16)
            upper_str = fields[12].strip()
            lower_str = fields[13].strip()
            title_str = fields[14].strip() if len(fields) > 14 else upper_str

            mapping = CaseMapping()
            if upper_str:
                mapping.upper = int(upper_str, 16)
            if lower_str:
                mapping.lower = int(lower_str, 16)
            if title_str:
                mapping.title = int(title_str, 16)

            if mapping.upper or mapping.lower or mapping.title:
                mappings[codepoint] = mapping

    return mappings


def parse_case_folding(path: Path) -> dict[int, list[int]]:
    """Parse CaseFolding.txt for case folding mappings."""
    folding: dict[int, list[int]] = {}

    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            if "#" in line:
                line = line[:line.index("#")]
            line = line.strip()
            if not line:
                continue

            fields = [f.strip() for f in line.split(";")]
            if len(fields) < 3:
                continue

            codepoint = int(fields[0], 16)
            status = fields[1]

            if status not in ("C", "F"):
                continue

            fold = [int(x, 16) for x in fields[2].split()]
            folding[codepoint] = fold

    return folding


def parse_grapheme_break_property(path: Path) -> dict[int, str]:
    """Parse GraphemeBreakProperty.txt for grapheme cluster boundaries."""
    properties: dict[int, str] = {}

    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            if "#" in line:
                line = line[:line.index("#")]
            line = line.strip()
            if not line:
                continue

            fields = [f.strip() for f in line.split(";")]
            if len(fields) < 2:
                continue

            cp_range = fields[0].strip()
            prop = fields[1].strip()

            if ".." in cp_range:
                start, end = cp_range.split("..")
                start_cp = int(start, 16)
                end_cp = int(end, 16)
                for cp in range(start_cp, end_cp + 1):
                    properties[cp] = prop
            else:
                properties[int(cp_range, 16)] = prop

    return properties


def parse_general_categories(path: Path) -> dict[int, str]:
    """Parse UnicodeData.txt for the General_Category of each codepoint.

    `<..., First>` / `<..., Last>` pairs cover whole ranges (CJK, Hangul,
    private use) and are expanded.
    """
    categories: dict[int, str] = {}
    range_start: int | None = None

    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            fields = line.strip().split(";")
            if len(fields) < 3:
                continue
            cp = int(fields[0], 16)
            name, category = fields[1], fields[2]
            if name.endswith(", First>"):
                range_start = cp
                continue
            if name.endswith(", Last>") and range_start is not None:
                for c in range(range_start, cp + 1):
                    categories[c] = category
                range_start = None
                continue
            categories[cp] = category

    return categories


def parse_property_ranges(path: Path, include_missing: bool = False) -> list[tuple[int, int, str]]:
    """Parse a `start..end ; Value` UCD file into (start, end, value) ranges.

    With `include_missing`, `# @missing:` default lines are returned
    first, so explicit entries applied afterwards override them.
    """
    missing: list[tuple[int, int, str]] = []
    explicit: list[tuple[int, int, str]] = []

    def parse_entry(text: str) -> tuple[int, int, str] | None:
        fields = [f.strip() for f in text.split(";")]
        if len(fields) < 2 or not fields[0]:
            return None
        if ".." in fields[0]:
            start, end = fields[0].split("..")
            return (int(start, 16), int(end, 16), fields[1])
        cp = int(fields[0], 16)
        return (cp, cp, fields[1])

    with open(path, "r", encoding="utf-8") as f:
        for line in f:
            if line.startswith("# @missing:"):
                entry = parse_entry(line[len("# @missing:"):])
                if include_missing and entry:
                    missing.append(entry)
                continue
            if "#" in line:
                line = line[:line.index("#")]
            entry = parse_entry(line.strip())
            if entry:
                explicit.append(entry)

    return missing + explicit


# ============================================================================
# TWO-STAGE TABLE GENERATION
# ============================================================================

def build_two_stage_table(
    data: dict[int, int],
    default: int = 0,
    max_codepoint: int = 0x10FFFF
) -> tuple[list[int], list[int]]:
    """
    Build a two-stage lookup table.

    Returns (stage1, stage2_flat) where:
    - stage1[codepoint >> 8] = block index
    - stage2_flat is all blocks concatenated
    """
    num_blocks = (max_codepoint + BLOCK_SIZE) // BLOCK_SIZE

    # Build all blocks
    blocks: list[list[int]] = []
    for block_num in range(num_blocks):
        block: list[int] = []
        for offset in range(BLOCK_SIZE):
            cp = block_num * BLOCK_SIZE + offset
            block.append(data.get(cp, default))
        blocks.append(block)

    # Deduplicate blocks
    unique_blocks: list[list[int]] = []
    block_to_index: dict[tuple, int] = {}
    stage1: list[int] = []

    for block in blocks:
        block_tuple = tuple(block)
        if block_tuple not in block_to_index:
            block_to_index[block_tuple] = len(unique_blocks)
            unique_blocks.append(block)
        stage1.append(block_to_index[block_tuple])

    # Flatten stage2
    stage2_flat: list[int] = []
    for block in unique_blocks:
        stage2_flat.extend(block)

    return stage1, stage2_flat


# ============================================================================
# BINARY OUTPUT
# ============================================================================

def write_int32_binary(data: list[int], path: Path) -> None:
    """Write Int32 array as little-endian binary."""
    with open(path, 'wb') as f:
        for value in data:
            f.write(struct.pack('<i', value))
    print(f"  Wrote {path.name}: {len(data)} int32s ({len(data) * 4} bytes)")


# ============================================================================
# GENERATORS
# ============================================================================

def generate_case_data(mappings: dict[int, CaseMapping], output_dir: Path) -> None:
    """Generate binary files for case mapping tables."""

    # Build delta tables
    upper_deltas: dict[int, int] = {}
    lower_deltas: dict[int, int] = {}
    title_deltas: dict[int, int] = {}

    for cp, mapping in mappings.items():
        if mapping.upper is not None and mapping.upper != cp:
            upper_deltas[cp] = mapping.upper - cp
        if mapping.lower is not None and mapping.lower != cp:
            lower_deltas[cp] = mapping.lower - cp
        if mapping.title is not None and mapping.title != cp:
            title_deltas[cp] = mapping.title - cp

    # Build and write tables
    print("  Generating uppercase tables...")
    stage1, stage2 = build_two_stage_table(upper_deltas)
    write_int32_binary(stage1, output_dir / "upper_stage1.bin")
    write_int32_binary(stage2, output_dir / "upper_stage2.bin")

    print("  Generating lowercase tables...")
    stage1, stage2 = build_two_stage_table(lower_deltas)
    write_int32_binary(stage1, output_dir / "lower_stage1.bin")
    write_int32_binary(stage2, output_dir / "lower_stage2.bin")

    print("  Generating titlecase tables...")
    stage1, stage2 = build_two_stage_table(title_deltas)
    write_int32_binary(stage1, output_dir / "title_stage1.bin")
    write_int32_binary(stage2, output_dir / "title_stage2.bin")


def generate_fold_data(folding: dict[int, list[int]], output_dir: Path) -> None:
    """Generate binary files for case folding tables."""

    # Separate simple (single char) foldings
    simple_folding: dict[int, int] = {}
    for cp, fold in folding.items():
        if len(fold) == 1 and fold[0] != cp:
            simple_folding[cp] = fold[0] - cp

    print("  Generating case folding tables...")
    stage1, stage2 = build_two_stage_table(simple_folding)
    write_int32_binary(stage1, output_dir / "fold_stage1.bin")
    write_int32_binary(stage2, output_dir / "fold_stage2.bin")


def generate_grapheme_data(properties: dict[int, str], output_dir: Path) -> None:
    """Generate binary files for grapheme break property tables."""

    PROPERTY_MAP = {
        "Other": 0,
        "CR": 1,
        "LF": 2,
        "Control": 3,
        "Extend": 4,
        "ZWJ": 5,
        "Regional_Indicator": 6,
        "Prepend": 7,
        "SpacingMark": 8,
        "L": 9,
        "V": 10,
        "T": 11,
        "LV": 12,
        "LVT": 13,
    }

    prop_ints: dict[int, int] = {}
    for cp, prop in properties.items():
        prop_ints[cp] = PROPERTY_MAP.get(prop, 0)

    print("  Generating grapheme break property tables...")
    stage1, stage2 = build_two_stage_table(prop_ints)
    write_int32_binary(stage1, output_dir / "gbp_stage1.bin")
    write_int32_binary(stage2, output_dir / "gbp_stage2.bin")


# Format characters that render visibly (prepended concatenation marks
# and the soft hyphen) and so keep width 1 despite General_Category Cf.
VISIBLE_FORMAT_CHARS = {
    0x00AD, 0x0600, 0x0601, 0x0602, 0x0603, 0x0604, 0x0605, 0x06DD,
    0x070F, 0x0890, 0x0891, 0x08E2, 0x110BD, 0x110CD,
}


def generate_width_data(
    categories: dict[int, str],
    east_asian: list[tuple[int, int, str]],
    emoji: list[tuple[int, int, str]],
    output_dir: Path,
) -> None:
    """Generate the display-width range table.

    Each codepoint gets a terminal column width of 0, 1, or 2:
    - 2 for East_Asian_Width Wide/Fullwidth (including the unassigned
      CJK defaults from `@missing`) and Emoji_Presentation;
    - 0 for controls, nonspacing/enclosing marks, invisible format
      characters, and Hangul medial vowels / final consonants (which
      combine into the preceding syllable);
    - 1 otherwise.
    Zero width wins over wide (e.g. the combining kana voicing marks).

    Only non-1 runs are stored, as (start, end, width) Int32 triples in
    ascending order, for binary search.
    """
    MAX_CP = 0x10FFFF
    width = bytearray([1]) * (MAX_CP + 1)

    for start, end, value in east_asian:
        if value in ("W", "F"):
            width[start:end + 1] = bytes([2]) * (end - start + 1)
    for start, end, value in emoji:
        if value == "Emoji_Presentation":
            width[start:end + 1] = bytes([2]) * (end - start + 1)

    for cp, category in categories.items():
        if category in ("Cc", "Mn", "Me"):
            width[cp] = 0
        elif category == "Cf" and cp not in VISIBLE_FORMAT_CHARS:
            width[cp] = 0
    for start, end in ((0x1160, 0x11FF), (0xD7B0, 0xD7FF)):
        width[start:end + 1] = bytes([0]) * (end - start + 1)

    triples: list[int] = []
    cp = 0
    while cp <= MAX_CP:
        w = width[cp]
        run_end = cp
        while run_end + 1 <= MAX_CP and width[run_end + 1] == w:
            run_end += 1
        if w != 1:
            triples.extend([cp, run_end, w])
        cp = run_end + 1

    print("  Generating display width ranges...")
    write_int32_binary(triples, output_dir / "width_ranges.bin")


# ============================================================================
# MAIN
# ============================================================================

def main():
    script_dir = Path(__file__).parent
    data_dir = script_dir / "data"

    # Check raw data files exist
    required_files = [
        "UnicodeData.txt", "CaseFolding.txt", "GraphemeBreakProperty.txt",
        "EastAsianWidth.txt", "emoji-data.txt",
    ]
    for name in required_files:
        if not (data_dir / name).exists():
            print(f"Error: {name} not found in {data_dir}")
            print("Run fetch_unicode_data.py first.")
            return 1

    print(f"Generating Unicode {UNICODE_VERSION} binary data...")
    print()

    # Parse data files
    print("Parsing UnicodeData.txt...")
    case_mappings = parse_unicode_data(data_dir / "UnicodeData.txt")
    print(f"  Found {len(case_mappings)} case mappings")

    print("Parsing CaseFolding.txt...")
    case_folding = parse_case_folding(data_dir / "CaseFolding.txt")
    print(f"  Found {len(case_folding)} case foldings")

    print("Parsing GraphemeBreakProperty.txt...")
    grapheme_props = parse_grapheme_break_property(data_dir / "GraphemeBreakProperty.txt")
    print(f"  Found {len(grapheme_props)} grapheme properties")

    print("Parsing width data (UnicodeData.txt, EastAsianWidth.txt, emoji-data.txt)...")
    categories = parse_general_categories(data_dir / "UnicodeData.txt")
    east_asian = parse_property_ranges(data_dir / "EastAsianWidth.txt", include_missing=True)
    emoji = parse_property_ranges(data_dir / "emoji-data.txt")
    print(f"  Found {len(categories)} categorized codepoints")

    print()
    print("Generating binary files...")

    # Generate binary files
    generate_case_data(case_mappings, data_dir)
    generate_fold_data(case_folding, data_dir)
    generate_grapheme_data(grapheme_props, data_dir)
    generate_width_data(categories, east_asian, emoji, data_dir)

    print()
    print("Done! Binary files written to data/")
    return 0


if __name__ == "__main__":
    exit(main())
