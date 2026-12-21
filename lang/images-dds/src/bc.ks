module images.dds

import images.(halfToFloat)

// Block decoders for BC1 to BC7. Each turns one 4x4 block into 16 pixels,
// row by row, as integers (8-bit formats) or Float32 bits (BC4/BC5 signed
// and BC6H). BC1-BC5 follow bcdec's arithmetic; BC6H and BC7 follow the
// format specifications, which leave no choice.

/// 16 pixels of up to 4 channels, row-major.
struct BlockPixels {
    var values: Array[Int64];

    init() { self.values = Array[Int64](repeating: 0, count: 64); }
}

func byteAt(data: Array[UInt8], at: Int64) -> Int64 { Int64(from: data(at)) }

func uint16At(data: Array[UInt8], at: Int64) -> Int64 { byteAt(data, at) | (byteAt(data, at + 1) << 8) }

func uint32At(data: Array[UInt8], at: Int64) -> Int64 { uint16At(data, at) | (uint16At(data, at + 2) << 16) }

/// The 64-bit little-endian word at `at`, as two 32-bit halves joined (it
/// may wrap negative; callers shift and mask).
func uint64At(data: Array[UInt8], at: Int64) -> Int64 { uint32At(data, at) | (uint32At(data, at + 4) << 32) }

/// The four RGBA colours a BC1 block's endpoints select from (bcdec's
/// rounding). With `c0 <= c1` and not `fourColor`, the third is the midpoint
/// and the fourth transparent black. The encoder uses this too.
func colorPalette(c0: Int64, c1: Int64, fourColor: Bool, mutating palette: Array[Int64]) {
    let r0 = (c0 >> 11) & 31;
    let g0 = (c0 >> 5) & 63;
    let b0 = c0 & 31;
    let r1 = (c1 >> 11) & 31;
    let g1 = (c1 >> 5) & 63;
    let b1 = c1 & 31;
    palette(0) = (r0 * 527 + 23) >> 6;
    palette(1) = (g0 * 259 + 33) >> 6;
    palette(2) = (b0 * 527 + 23) >> 6;
    palette(3) = 255;
    palette(4) = (r1 * 527 + 23) >> 6;
    palette(5) = (g1 * 259 + 33) >> 6;
    palette(6) = (b1 * 527 + 23) >> 6;
    palette(7) = 255;
    if c0 > c1 or fourColor {
        palette(8) = ((2 * r0 + r1) * 351 + 61) >> 7;
        palette(9) = ((2 * g0 + g1) * 2763 + 1039) >> 11;
        palette(10) = ((2 * b0 + b1) * 351 + 61) >> 7;
        palette(11) = 255;
        palette(12) = ((r0 + 2 * r1) * 351 + 61) >> 7;
        palette(13) = ((g0 + 2 * g1) * 2763 + 1039) >> 11;
        palette(14) = ((b0 + 2 * b1) * 351 + 61) >> 7;
        palette(15) = 255;
        return;
    }
    // Three colours and transparent black.
    palette(8) = ((r0 + r1) * 1053 + 125) >> 8;
    palette(9) = ((g0 + g1) * 4145 + 1019) >> 11;
    palette(10) = ((b0 + b1) * 1053 + 125) >> 8;
    palette(11) = 255;
    for k in 12..<16 { palette(k) = 0; }
}

/// BC1's colour block (also the colour half of BC2 and BC3, which always
/// use the four-colour mode). Writes RGBA.
func colorBlock(data: Array[UInt8], at: Int64, opaqueOnly: Bool, mutating out: BlockPixels) {
    var palette = Array[Int64](repeating: 0, count: 16);
    colorPalette(uint16At(data, at), uint16At(data, at + 2), opaqueOnly, palette);
    var indices = uint32At(data, at + 4);
    for i in 0..<16 {
        let index = indices & 3;
        indices = indices >> 2;
        for k in 0..<4 { out.values(i * 4 + k) = palette(index * 4 + k); }
    }
}

/// BC2's explicit 4-bit alpha, into channel 3.
func sharpAlpha(data: Array[UInt8], at: Int64, mutating out: BlockPixels) {
    for i in 0..<16 {
        let nibble = (byteAt(data, at + i / 2) >> ((i % 2) * 4)) & 15;
        out.values(i * 4 + 3) = nibble * 17;
    }
}

/// The eight values a BC3 alpha (or BC4/BC5) block's endpoints select from.
/// The encoder uses this too.
func alphaPalette(a0: Int64, a1: Int64, mutating palette: Array[Int64]) {
    palette(0) = a0;
    palette(1) = a1;
    if a0 > a1 {
        for k in 1..<7 { palette(k + 1) = ((7 - k) * a0 + k * a1) / 7; }
        return;
    }
    for k in 1..<5 { palette(k + 1) = ((5 - k) * a0 + k * a1) / 5; }
    palette(6) = 0;
    palette(7) = 255;
}

/// BC3's alpha block, also BC4 and each BC5 channel: two endpoints and
/// 3-bit indices. Writes channel `channel` of `stride`-channel pixels.
func smoothAlpha(data: Array[UInt8], at: Int64, mutating out: BlockPixels, channel: Int64, stride: Int64) {
    var palette = Array[Int64](repeating: 0, count: 8);
    alphaPalette(byteAt(data, at), byteAt(data, at + 1), palette);
    // 48 bits of indices.
    let low = uint32At(data, at + 2);
    let high = uint16At(data, at + 6);
    let indices = low | (high << 32);
    for i in 0..<16 { out.values(i * stride + channel) = palette((indices >> (3 * i)) & 7); }
}

func float32Bits(value: Float32) -> Int64 { Int64(from: value.bitPattern) }

/// BC4 and BC5 signed: endpoints are -127..127 (-128 counts as -127),
/// decoded to floats in -1..1. Writes Float32 bits.
func signedAlpha(data: Array[UInt8], at: Int64, mutating out: BlockPixels, channel: Int64, stride: Int64) {
    let scale: Float32 = 127.0;
    let minusOne: Float32 = -1.0;
    let one: Float32 = 1.0;
    var e0 = byteAt(data, at);
    var e1 = byteAt(data, at + 1);
    if e0 >= 128 { e0 = e0 - 256; }
    if e1 >= 128 { e1 = e1 - 256; }
    var a0 = Float32(rounding: e0) / scale;
    var a1 = Float32(rounding: e1) / scale;
    if a0 < minusOne { a0 = minusOne; }
    if a1 < minusOne { a1 = minusOne; }
    var palette: [Float32] = [a0, a1, a0, a0, a0, a0, a0, a0];
    if a0 > a1 {
        let seven: Float32 = 7.0;
        for k in 1..<7 {
            let w0 = Float32(rounding: 7 - k);
            let w1 = Float32(rounding: k);
            // bcdec writes the k = 6 weight on a1 as a bare a1.
            var sum = w0 * a0 + w1 * a1;
            if k == 1 { sum = w0 * a0 + a1; }
            if k == 6 { sum = a0 + w1 * a1; }
            palette(k + 1) = sum / seven;
        }
    } else {
        let five: Float32 = 5.0;
        for k in 1..<5 {
            let w0 = Float32(rounding: 5 - k);
            let w1 = Float32(rounding: k);
            var sum = w0 * a0 + w1 * a1;
            if k == 1 { sum = w0 * a0 + a1; }
            if k == 4 { sum = a0 + w1 * a1; }
            palette(k + 1) = sum / five;
        }
        palette(6) = minusOne;
        palette(7) = one;
    }
    let indices = uint32At(data, at + 2) | (uint16At(data, at + 6) << 32);
    for i in 0..<16 { out.values(i * stride + channel) = float32Bits(palette((indices >> (3 * i)) & 7)); }
}

// MARK: BC6H and BC7 shared tables

/// Two-subset partitions: bit i says which subset pixel i is in.
let partitions2: [Int64] = [
    52428, 34952, 61166, 60616, 51328, 65260, 65224, 60544, 51200, 65516,
    65152, 59392, 65512, 65280, 65520, 61440, 63248, 142, 28928, 2254,
    140, 29456, 12544, 36046, 2188, 12560, 26214, 13932, 6120, 4080,
    29070, 14748, 43690, 61680, 23130, 13260, 15420, 21930, 38550, 42330,
    29646, 5064, 12876, 15324, 27030, 49980, 39270, 1632, 626, 1252,
    20032, 10016, 51510, 37740, 14790, 25500, 37686, 40134, 33150, 59160,
    52464, 4044, 30532, 60962
]

/// Three-subset partitions: 2 bits per pixel.
let partitions3: [Int64] = [
    2858963024, 1784303680, 1515864576, 1414570152, 2779054080, 2694860880, 1431675040,
    1515868240, 2857697280, 2857719040, 2863289600, 2425393296, 2492765332, 2762253476,
    2846200912, 705315408, 2777960512, 172118100, 2779096320, 1436590240, 2829603924,
    1785348160, 2762231808, 437912832, 5285028, 2862977168, 342452500, 1768494080,
    2693105056, 2860651540, 1352967248, 1784283648, 2846195712, 1351655592, 2829094992,
    606348324, 11162880, 613566756, 608801316, 1352993360, 1342874960, 2863285316,
    1717960704, 2778768800, 1352683680, 1764256040, 1152035396, 1717986816, 2856600644,
    1420317864, 2508232064, 2526451200, 2824098984, 2157286784, 2853442580, 2526412800,
    2863272980, 2689618080, 2695210400, 2516582400, 1082146944, 2846402984, 2863311428,
    709513812
]

/// The second subset's anchor pixel in two-subset partitions.
let anchors2: [Int64] = [
    15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15,
    15, 2, 8, 2, 2, 8, 8, 15, 2, 8, 2, 2, 8, 8, 2, 2,
    15, 15, 6, 8, 2, 8, 15, 15, 2, 8, 2, 2, 2, 15, 15, 6,
    6, 2, 6, 8, 15, 15, 2, 2, 15, 15, 15, 15, 15, 2, 2, 15
]

/// The second and third subsets' anchors in three-subset partitions.
let anchors3a: [Int64] = [
    3, 3, 15, 15, 8, 3, 15, 15, 8, 8, 6, 6, 6, 5, 3, 3,
    3, 3, 8, 15, 3, 3, 6, 10, 5, 8, 8, 6, 8, 5, 15, 15,
    8, 15, 3, 5, 6, 10, 8, 15, 15, 3, 15, 5, 15, 15, 15, 15,
    3, 15, 5, 5, 5, 8, 5, 10, 5, 10, 8, 13, 15, 12, 3, 3
]

let anchors3b: [Int64] = [
    15, 8, 8, 3, 15, 15, 3, 8, 15, 15, 15, 15, 15, 15, 15, 8,
    15, 8, 15, 3, 15, 8, 15, 8, 3, 15, 6, 10, 15, 15, 10, 8,
    15, 3, 15, 10, 10, 8, 9, 10, 6, 15, 8, 15, 3, 6, 6, 8,
    15, 3, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 3, 15, 15, 8
]

let weights2: [Int64] = [0, 21, 43, 64]
let weights3: [Int64] = [0, 9, 18, 27, 37, 46, 55, 64]
let weights4: [Int64] = [0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64]

func weightFor(bits: Int64, index: Int64) -> Int64 {
    if bits == 2 { return weights2(index); }
    if bits == 3 { return weights3(index); }
    weights4(index)
}

func subsetOf(subsets: Int64, partition: Int64, pixel: Int64) -> Int64 {
    if subsets == 2 { return (partitions2(partition) >> pixel) & 1; }
    if subsets == 3 { return (partitions3(partition) >> (2 * pixel)) & 3; }
    0
}

/// `count` bits starting at bit `bit` of the 16-byte block at `at`.
func blockBits(data: Array[UInt8], at: Int64, bit: Int64, count: Int64) -> Int64 {
    var value: Int64 = 0;
    for k in 0..<count {
        let b = bit + k;
        value = value | (((byteAt(data, at + b / 8) >> (b % 8)) & 1) << k);
    }
    value
}

// MARK: BC7

/// Per mode: subsets, partition bits, rotation bits, index-selection bits,
/// colour bits, alpha bits, per-endpoint p-bits, shared p-bits, index bits,
/// second index bits.
let bc7Modes: [Int64] = [
    3, 4, 0, 0, 4, 0, 1, 0, 3, 0,
    2, 6, 0, 0, 6, 0, 0, 1, 3, 0,
    3, 6, 0, 0, 5, 0, 0, 0, 2, 0,
    2, 6, 0, 0, 7, 0, 1, 0, 2, 0,
    1, 0, 2, 1, 5, 6, 0, 0, 2, 3,
    1, 0, 2, 0, 7, 8, 0, 0, 2, 2,
    1, 0, 0, 0, 7, 7, 1, 0, 4, 0,
    2, 6, 0, 0, 5, 5, 1, 0, 2, 0
]

/// v (of `bits` bits) widened to 8 by repeating its top bits.
func expandBits(v: Int64, bits: Int64) -> Int64 {
    let shifted = (v << (8 - bits)) & 255;
    shifted | (shifted >> bits)
}

func bc7Block(data: Array[UInt8], at: Int64, mutating out: BlockPixels) {
    var mode: Int64 = 0;
    while mode < 8 and ((byteAt(data, at) >> mode) & 1) == 0 { mode = mode + 1; }
    if mode >= 8 {
        // Reserved: transparent black.
        for i in 0..<64 { out.values(i) = 0; }
        return;
    }
    let m = mode * 10;
    let subsets = bc7Modes(m);
    var colorBits = bc7Modes(m + 4);
    var alphaBits = bc7Modes(m + 5);
    let indexBits = bc7Modes(m + 8);
    let indexBits2 = bc7Modes(m + 9);
    var bit = mode + 1;
    let partition = blockBits(data, at, bit, bc7Modes(m + 1));
    bit = bit + bc7Modes(m + 1);
    let rotation = blockBits(data, at, bit, bc7Modes(m + 2));
    bit = bit + bc7Modes(m + 2);
    let indexSelection = blockBits(data, at, bit, bc7Modes(m + 3));
    bit = bit + bc7Modes(m + 3);
    let endpoints = subsets * 2;
    // endpoint e, channel c at e * 4 + c.
    var e = Array[Int64](repeating: 0, count: 24);
    for c in 0..<3 {
        for i in 0..<endpoints {
            e(i * 4 + c) = blockBits(data, at, bit, colorBits);
            bit = bit + colorBits;
        }
    }
    for i in 0..<endpoints {
        if alphaBits > 0 {
            e(i * 4 + 3) = blockBits(data, at, bit, alphaBits);
            bit = bit + alphaBits;
        } else {
            e(i * 4 + 3) = 255;
        }
    }
    let channelsWithP = if alphaBits > 0 { 4 } else { 3 };
    if bc7Modes(m + 6) == 1 {
        colorBits = colorBits + 1;
        if alphaBits > 0 { alphaBits = alphaBits + 1; }
        for i in 0..<endpoints {
            let p = blockBits(data, at, bit, 1);
            bit = bit + 1;
            for c in 0..<channelsWithP { e(i * 4 + c) = (e(i * 4 + c) << 1) | p; }
        }
    }
    if bc7Modes(m + 7) == 1 {
        colorBits = colorBits + 1;
        if alphaBits > 0 { alphaBits = alphaBits + 1; }
        var i: Int64 = 0;
        while i < endpoints {
            let p = blockBits(data, at, bit, 1);
            bit = bit + 1;
            for j in 0..<2 {
                for c in 0..<channelsWithP { e((i + j) * 4 + c) = (e((i + j) * 4 + c) << 1) | p; }
            }
            i = i + 2;
        }
    }
    for i in 0..<endpoints {
        for c in 0..<3 { e(i * 4 + c) = expandBits(e(i * 4 + c), colorBits); }
        if alphaBits > 0 { e(i * 4 + 3) = expandBits(e(i * 4 + 3), alphaBits); }
    }
    var colorIndexBit = bit;
    var alphaIndexBit = colorIndexBit + 16 * indexBits - subsets;
    let separateAlpha = alphaBits > 0 and indexBits2 > 0;
    for i in 0..<16 {
        let s = subsetOf(subsets, partition, i) * 2;
        var bits = indexBits;
        if i == 0 { bits = bits - 1; }
        else if subsets == 2 and i == anchors2(partition) { bits = bits - 1; }
        else if subsets == 3 and (i == anchors3a(partition) or i == anchors3b(partition)) { bits = bits - 1; }
        let i0 = blockBits(data, at, colorIndexBit, bits);
        colorIndexBit = colorIndexBit + bits;
        var colorWeight = weightFor(indexBits, i0);
        var alphaWeight = colorWeight;
        if separateAlpha {
            var bits2 = indexBits2;
            if i == 0 { bits2 = bits2 - 1; }
            let i1 = blockBits(data, at, alphaIndexBit, bits2);
            alphaIndexBit = alphaIndexBit + bits2;
            alphaWeight = weightFor(indexBits2, i1);
            if indexSelection == 1 {
                let swap = colorWeight;
                colorWeight = alphaWeight;
                alphaWeight = swap;
            }
        }
        for c in 0..<4 {
            var w = colorWeight;
            if c == 3 { w = alphaWeight; }
            out.values(i * 4 + c) = ((64 - w) * e(s * 4 + c) + w * e((s + 1) * 4 + c) + 32) >> 6;
        }
        if rotation > 0 {
            let swap = out.values(i * 4 + rotation - 1);
            out.values(i * 4 + rotation - 1) = out.values(i * 4 + 3);
            out.values(i * 4 + 3) = swap;
        }
    }
}

// MARK: BC6H

/// Per mode: subsets, transformed, partition bits, endpoint bits, red,
/// green and blue delta bits.
let bc6Modes: [Int64] = [
    2, 1, 5, 10, 5, 5, 5,
    2, 1, 5, 7, 6, 6, 6,
    2, 1, 5, 11, 5, 4, 4,
    2, 1, 5, 11, 4, 5, 4,
    2, 1, 5, 11, 4, 4, 5,
    2, 1, 5, 9, 5, 5, 5,
    2, 1, 5, 8, 6, 5, 5,
    2, 1, 5, 8, 5, 6, 5,
    2, 1, 5, 8, 5, 5, 6,
    2, 0, 5, 6, 6, 6, 6,
    1, 0, 0, 10, 10, 10, 10,
    1, 1, 0, 11, 9, 9, 9,
    1, 1, 0, 12, 8, 8, 8,
    1, 1, 0, 16, 4, 4, 4
]

/// Where each endpoint bit of each mode goes: endpoint * 16 + bit, with
/// endpoints in the order rw, gw, bw, rx, gx, bx, ry, gy, by, rz, gz, bz.
let bc6Packings: [[Int64]] = [
    [116, 132, 180, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 48, 49, 50, 51, 52, 164, 112, 113, 114, 115, 64, 65, 66, 67, 68, 176, 160, 161, 162, 163, 80, 81, 82, 83, 84, 177, 128, 129, 130, 131, 96, 97, 98, 99, 100, 178, 144, 145, 146, 147, 148, 179],
    [117, 164, 165, 0, 1, 2, 3, 4, 5, 6, 176, 177, 132, 16, 17, 18, 19, 20, 21, 22, 133, 178, 116, 32, 33, 34, 35, 36, 37, 38, 179, 181, 180, 48, 49, 50, 51, 52, 53, 112, 113, 114, 115, 64, 65, 66, 67, 68, 69, 160, 161, 162, 163, 80, 81, 82, 83, 84, 85, 128, 129, 130, 131, 96, 97, 98, 99, 100, 101, 144, 145, 146, 147, 148, 149],
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 48, 49, 50, 51, 52, 10, 112, 113, 114, 115, 64, 65, 66, 67, 26, 176, 160, 161, 162, 163, 80, 81, 82, 83, 42, 177, 128, 129, 130, 131, 96, 97, 98, 99, 100, 178, 144, 145, 146, 147, 148, 179],
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 48, 49, 50, 51, 10, 164, 112, 113, 114, 115, 64, 65, 66, 67, 68, 26, 160, 161, 162, 163, 80, 81, 82, 83, 42, 177, 128, 129, 130, 131, 96, 97, 98, 99, 176, 178, 144, 145, 146, 147, 116, 179],
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 48, 49, 50, 51, 10, 132, 112, 113, 114, 115, 64, 65, 66, 67, 26, 176, 160, 161, 162, 163, 80, 81, 82, 83, 84, 42, 128, 129, 130, 131, 96, 97, 98, 99, 177, 178, 144, 145, 146, 147, 180, 179],
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 132, 16, 17, 18, 19, 20, 21, 22, 23, 24, 116, 32, 33, 34, 35, 36, 37, 38, 39, 40, 180, 48, 49, 50, 51, 52, 164, 112, 113, 114, 115, 64, 65, 66, 67, 68, 176, 160, 161, 162, 163, 80, 81, 82, 83, 84, 177, 128, 129, 130, 131, 96, 97, 98, 99, 100, 178, 144, 145, 146, 147, 148, 179],
    [0, 1, 2, 3, 4, 5, 6, 7, 164, 132, 16, 17, 18, 19, 20, 21, 22, 23, 178, 116, 32, 33, 34, 35, 36, 37, 38, 39, 179, 180, 48, 49, 50, 51, 52, 53, 112, 113, 114, 115, 64, 65, 66, 67, 68, 176, 160, 161, 162, 163, 80, 81, 82, 83, 84, 177, 128, 129, 130, 131, 96, 97, 98, 99, 100, 101, 144, 145, 146, 147, 148, 149],
    [0, 1, 2, 3, 4, 5, 6, 7, 176, 132, 16, 17, 18, 19, 20, 21, 22, 23, 117, 116, 32, 33, 34, 35, 36, 37, 38, 39, 165, 180, 48, 49, 50, 51, 52, 164, 112, 113, 114, 115, 64, 65, 66, 67, 68, 69, 160, 161, 162, 163, 80, 81, 82, 83, 84, 177, 128, 129, 130, 131, 96, 97, 98, 99, 100, 178, 144, 145, 146, 147, 148, 179],
    [0, 1, 2, 3, 4, 5, 6, 7, 177, 132, 16, 17, 18, 19, 20, 21, 22, 23, 133, 116, 32, 33, 34, 35, 36, 37, 38, 39, 181, 180, 48, 49, 50, 51, 52, 164, 112, 113, 114, 115, 64, 65, 66, 67, 68, 176, 160, 161, 162, 163, 80, 81, 82, 83, 84, 85, 128, 129, 130, 131, 96, 97, 98, 99, 100, 178, 144, 145, 146, 147, 148, 179],
    [0, 1, 2, 3, 4, 5, 164, 176, 177, 132, 16, 17, 18, 19, 20, 21, 117, 133, 178, 116, 32, 33, 34, 35, 36, 37, 165, 179, 181, 180, 48, 49, 50, 51, 52, 53, 112, 113, 114, 115, 64, 65, 66, 67, 68, 69, 160, 161, 162, 163, 80, 81, 82, 83, 84, 85, 128, 129, 130, 131, 96, 97, 98, 99, 100, 101, 144, 145, 146, 147, 148, 149],
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 64, 65, 66, 67, 68, 69, 70, 71, 72, 73, 80, 81, 82, 83, 84, 85, 86, 87, 88, 89],
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 48, 49, 50, 51, 52, 53, 54, 55, 56, 10, 64, 65, 66, 67, 68, 69, 70, 71, 72, 26, 80, 81, 82, 83, 84, 85, 86, 87, 88, 42],
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 48, 49, 50, 51, 52, 53, 54, 55, 11, 10, 64, 65, 66, 67, 68, 69, 70, 71, 27, 26, 80, 81, 82, 83, 84, 85, 86, 87, 43, 42],
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 48, 49, 50, 51, 15, 14, 13, 12, 11, 10, 64, 65, 66, 67, 31, 30, 29, 28, 27, 26, 80, 81, 82, 83, 47, 46, 45, 44, 43, 42]
]

func signExtend(v: Int64, bits: Int64) -> Int64 {
    let m = v & ((1 << bits) - 1);
    if ((m >> (bits - 1)) & 1) == 1 { return m - (1 << bits); }
    m
}

func bc6Unquantize(v: Int64, bits: Int64, signed: Bool) -> Int64 {
    if not signed {
        if bits >= 15 { return v; }
        if v == 0 { return 0; }
        if v == (1 << bits) - 1 { return 65535; }
        return ((v << 16) + 32768) >> bits;
    }
    if bits >= 16 { return v; }
    var magnitude = v;
    let negative = v < 0;
    if negative { magnitude = 0 - v; }
    var result: Int64 = 0;
    if magnitude == 0 { result = 0; }
    else if magnitude >= (1 << (bits - 1)) - 1 { result = 32767; }
    else { result = ((magnitude << 15) + 16384) >> (bits - 1); }
    if negative { return 0 - result; }
    result
}

/// The interpolated value as half bits (scaled by 31/64, or 31/32 with sign).
func bc6Finish(v: Int64, signed: Bool) -> Int64 {
    if not signed { return (v * 31) >> 6; }
    if v < 0 { return 32768 | (((0 - v) * 31) >> 5); }
    (v * 31) >> 5
}

/// Writes RGB Float32 bits.
func bc6Block(data: Array[UInt8], at: Int64, signed: Bool, mutating out: BlockPixels) {
    var mode = byteAt(data, at) & 31;
    var bit: Int64 = 5;
    var endpointBits: Int64 = 75;
    var indexBits: Int64 = 3;
    if (mode & 3) == 0 or (mode & 3) == 1 {
        mode = mode & 3;
        bit = 2;
    } else if (mode & 3) == 2 {
        mode = 2 + (mode >> 2);
        endpointBits = 72;
    } else {
        mode = 10 + (mode >> 2);
        endpointBits = 60;
        indexBits = 4;
    }
    if mode >= 14 {
        // Reserved modes decode to black.
        for i in 0..<16 {
            for c in 0..<3 { out.values(i * 4 + c) = 0; }
        }
        return;
    }
    let m = mode * 7;
    let subsets = bc6Modes(m);
    let transformed = bc6Modes(m + 1) == 1;
    let precision = bc6Modes(m + 3);
    var e = Array[Int64](repeating: 0, count: 12);
    let packing = bc6Packings(mode);
    for i in 0..<endpointBits {
        let target = packing(i);
        e(target >> 4) = e(target >> 4) | (blockBits(data, at, bit + i, 1) << (target & 15));
    }
    bit = bit + endpointBits;
    let partition = blockBits(data, at, bit, bc6Modes(m + 2));
    bit = bit + bc6Modes(m + 2);
    var count: Int64 = 6;
    if subsets == 2 { count = 12; }
    if signed {
        for c in 0..<3 { e(c) = signExtend(e(c), precision); }
    }
    if signed or transformed {
        var i: Int64 = 3;
        while i < count {
            for c in 0..<3 { e(i + c) = signExtend(e(i + c), bc6Modes(m + 4 + c)); }
            i = i + 3;
        }
    }
    if transformed {
        var i: Int64 = 3;
        while i < count {
            for c in 0..<3 {
                e(i + c) = (e(i + c) + e(c)) & ((1 << precision) - 1);
                if signed { e(i + c) = signExtend(e(i + c), precision); }
            }
            i = i + 3;
        }
    }
    for i in 0..<count { e(i) = bc6Unquantize(e(i), precision, signed); }
    for i in 0..<16 {
        let s = subsetOf(subsets, partition, i) * 6;
        var bits = indexBits;
        if i == 0 or (subsets == 2 and i == anchors2(partition)) { bits = bits - 1; }
        let index = blockBits(data, at, bit, bits);
        bit = bit + bits;
        let w = weightFor(indexBits, index);
        for c in 0..<3 {
            let v = (e(s + c) * (64 - w) + e(s + 3 + c) * w + 32) >> 6;
            let half = UInt16(truncating: bc6Finish(v, signed));
            out.values(i * 4 + c) = float32Bits(halfToFloat(half));
        }
    }
}
