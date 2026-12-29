module crypto.aead

import std.memory.(Pointer, RawPointer)

// AES-GCM with the CPU's instructions for it: AES rounds, and carry-less
// multiplication for GHASH. They are constant-time by design, and more than a
// hundred times as fast as `AES`. A build has them if the compiler could use
// the CPU it ran on and optimized for it (`-O 1` and up); otherwise the
// portable code does the same work.

/// Whether this build uses the instructions. A constant, so the branch not
/// taken costs nothing.
var hasAESInstructions: Bool { if lang.aes_instructions() { true } else { false } }

/// Encrypts the `count` blocks at `blocks` in place. `schedule` points to
/// the round keys, 16 bytes each. The blocks go through each round together,
/// because the CPU works on several rounds at once if they don't wait for
/// each other.
unsafe func encryptBlocks(blocks: RawPointer, count: Int64, schedule: RawPointer, rounds: Int64) {
    let first: Pointer[UInt64] = schedule.cast();
    let words: Pointer[UInt64] = blocks.cast();
    let k0 = unsafe first.read();
    let k1 = unsafe first.offset(by: 1).read();
    for i in 0..<count {
        let low = words.offset(by: 2 * i);
        let high = words.offset(by: 2 * i + 1);
        unsafe low.write(low.read() ^ k0);
        unsafe high.write(high.read() ^ k1);
    }
    for round in 1..<rounds {
        let key = schedule.offset(by: 16 * round);
        for i in 0..<count { unsafe lang.aes_round(blocks.offset(by: 16 * i).raw, key.raw); }
    }
    let key = schedule.offset(by: 16 * rounds);
    for i in 0..<count { unsafe lang.aes_last_round(blocks.offset(by: 16 * i).raw, key.raw); }
}

/// The S-box applied to four bytes. The last round with a zero key is
/// ShiftRows and SubBytes, and with four equal columns ShiftRows does
/// nothing.
func substitutedByInstruction(bytes: Array[UInt8]) -> Array[UInt8] {
    var block: [UInt8] = [];
    for _ in 0..<4 { block.append(contentsOf: bytes); }
    var key = Array[UInt8](repeating: 0, count: 16);
    unsafe lang.aes_last_round(block.asUnsafeSlice().pointer.asRaw().raw, key.asUnsafeSlice().pointer.asRaw().raw);
    block(0..<4).toOwned()
}

/// Counter mode, eight blocks at a time. `counter` is the first one to use.
func counterModeByInstruction(input: &Slice[UInt8], schedule: Array[UInt8], nonce: Array[UInt8], counter: UInt32) -> Array[UInt8] {
    var out = input.toOwned();
    if out.isEmpty { return out; }
    let rounds = schedule.count / 16 - 1;
    let keys = schedule.asUnsafeSlice().pointer.asRaw();
    var stream = Array[UInt64](repeating: 0, count: 16);
    let blocks = stream.asUnsafeSlice().pointer;
    let start = nonce.asUnsafeSlice().pointer.asRaw();
    let nonceLow: UInt64 = unsafe start.cast[UInt64]().read();
    let nonceHigh = UInt64(from: unsafe start.offset(by: 8).cast[UInt32]().read());
    let target = out.asUnsafeSlice().pointer.asRaw();
    let count = out.count;
    var next = counter;
    var offset: Int64 = 0;
    while offset < count {
        for i in 0..<8 {
            // Little-endian words of nonce ‖ big-endian counter.
            unsafe blocks.offset(by: 2 * i).write(nonceLow);
            unsafe blocks.offset(by: 2 * i + 1).write(nonceHigh | (UInt64(from: next.byteSwapped) << 32));
            next = next.addWrapping(1);
        }
        unsafe encryptBlocks(blocks.asRaw(), 8, keys, rounds);
        if count - offset >= 128 {
            let words: Pointer[UInt64] = target.offset(by: offset).cast();
            for i in 0..<16 { unsafe words.offset(by: i).write(words.offset(by: i).read() ^ blocks.offset(by: i).read()); }
        } else {
            let bytes: Pointer[UInt8] = blocks.asRaw().cast();
            let rest: Pointer[UInt8] = target.offset(by: offset).cast();
            for i in 0..<(count - offset) { unsafe rest.offset(by: i).write(rest.offset(by: i).read() ^ bytes.offset(by: i).read()); }
        }
        offset += 128;
    }
    out
}

/// A sum of carry-less products of two 128-bit values, before reduction. The
/// middle one is Karatsuba's: the product of the sums of the halves.
struct CarrylessSum {
    var low0: UInt64 = 0
    var low1: UInt64 = 0
    var middle0: UInt64 = 0
    var middle1: UInt64 = 0
    var high0: UInt64 = 0
    var high1: UInt64 = 0

    init() {}

    mutating func addProduct(a: Block128, b: Block128) {
        let middleA = a.high ^ a.low;
        let middleB = b.high ^ b.low;
        self.low0 = self.low0 ^ UInt64(raw: lang.i64_clmul_low(a.low.raw, b.low.raw));
        self.low1 = self.low1 ^ UInt64(raw: lang.i64_clmul_high(a.low.raw, b.low.raw));
        self.high0 = self.high0 ^ UInt64(raw: lang.i64_clmul_low(a.high.raw, b.high.raw));
        self.high1 = self.high1 ^ UInt64(raw: lang.i64_clmul_high(a.high.raw, b.high.raw));
        self.middle0 = self.middle0 ^ UInt64(raw: lang.i64_clmul_low(middleA.raw, middleB.raw));
        self.middle1 = self.middle1 ^ UInt64(raw: lang.i64_clmul_high(middleA.raw, middleB.raw));
    }

    /// The sum modulo x¹²⁸ + x⁷ + x² + x + 1. GCM numbers bits from the top,
    /// so the 255-bit product comes out one bit too low, and reduction folds
    /// the lower half into the upper.
    func reduced() -> Block128 {
        let x0 = self.low0;
        let x1 = self.low1 ^ self.middle0 ^ self.low0 ^ self.high0;
        let x2 = self.high0 ^ self.middle1 ^ self.low1 ^ self.high1;
        let x3 = self.high1;
        let w3 = (x3 << 1) | (x2 >> 63);
        let w2 = (x2 << 1) | (x1 >> 63);
        let w1 = (x1 << 1) | (x0 >> 63);
        let w0 = x0 << 1;
        let d = w1 ^ (w0 << 63) ^ (w0 << 62) ^ (w0 << 57);
        Block128(
            high: w3 ^ d ^ (d >> 1) ^ (d >> 2) ^ (d >> 7),
            low: w2 ^ w0 ^ ((w0 >> 1) | (d << 63)) ^ ((w0 >> 2) | (d << 62)) ^ ((w0 >> 7) | (d << 57)))
    }
}

/// GHASH with the hash key's first eight powers, so that eight blocks share
/// one reduction.
struct InstructionGHASH {
    /// H⁸ first, H last.
    private var powers: Array[Block128]
    private var state: Block128

    init(key key: Block128) {
        var powers = Array[Block128](repeating: key, count: 8);
        for i in 1..<8 {
            var product = CarrylessSum();
            product.addProduct(powers(8 - i), key);
            powers(7 - i) = product.reduced();
        }
        self.powers = powers;
        self.state = Block128(high: 0, low: 0);
    }

    /// Absorbs `bytes`, padded with zeros to whole blocks.
    mutating func update(bytes: &Slice[UInt8]) {
        let source = bytes.asUnsafeSlice().pointer.asRaw();
        let powers = self.powers.asUnsafeSlice().pointer;
        let whole = bytes.count / 16;
        var state = self.state;
        var block: Int64 = 0;
        while block < whole {
            let group = if whole - block < 8 { whole - block } else { 8 };
            var sum = CarrylessSum();
            for i in 0..<group {
                let words: Pointer[UInt64] = source.offset(by: 16 * (block + i)).cast();
                var value = Block128(high: unsafe words.read().byteSwapped, low: unsafe words.offset(by: 1).read().byteSwapped);
                if i == 0 { value = value.added(to: state); }
                sum.addProduct(value, unsafe powers.offset(by: 8 - group + i).read());
            }
            state = sum.reduced();
            block += group;
        }
        self.state = state;
        if bytes.count % 16 != 0 { self.absorb(Block128.loading(bytes, 16 * whole)); }
    }

    mutating func absorb(block: Block128) {
        var product = CarrylessSum();
        product.addProduct(self.state.added(to: block), self.powers(7));
        self.state = product.reduced();
    }

    func value() -> Block128 { self.state }
}
