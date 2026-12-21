module bignum

// Arithmetic between `BigInt`/`Decimal` and `Int64`, so a loop counter or
// quantity mixes in without a `from:` conversion: `n *= i`, `price * qty`.
// `Int64` goes on the right only: conforming `Int64` itself to
// `Addable[BigInt]` would make std's own explicit `x.add(1)` calls
// ambiguous.

extend BigInt: Addable[Int64] {
    type Output = BigInt
    public consuming func add(consuming other: Int64) -> BigInt { self.adding(BigInt(from: other)) }
}

extend BigInt: Subtractable[Int64] {
    type Output = BigInt
    public consuming func subtract(consuming other: Int64) -> BigInt { self.subtracting(BigInt(from: other)) }
}

extend BigInt: Multipliable[Int64] {
    type Output = BigInt
    public consuming func multiply(consuming other: Int64) -> BigInt { self.multiplied(by: BigInt(from: other)) }
}

extend BigInt: Divisible[Int64] {
    type Output = BigInt
    public consuming func divide(consuming other: Int64) -> BigInt { self.divided(by: BigInt(from: other)) }
}

extend BigInt: Remainder[Int64] {
    type Output = BigInt
    public consuming func remainder(consuming other: Int64) -> BigInt { self.remainder(dividingBy: BigInt(from: other)) }
}

extend BigInt: AddAssign[Int64], SubtractAssign[Int64], MultiplyAssign[Int64], DivideAssign[Int64], RemainderAssign[Int64] {
    public mutating func addAssign(other: Int64) { self = self.adding(BigInt(from: other)); }
    public mutating func subtractAssign(other: Int64) { self = self.subtracting(BigInt(from: other)); }
    public mutating func multiplyAssign(other: Int64) { self = self.multiplied(by: BigInt(from: other)); }
    public mutating func divideAssign(other: Int64) { self = self.divided(by: BigInt(from: other)); }
    public mutating func remainderAssign(other: Int64) { self = self.remainder(dividingBy: BigInt(from: other)); }
}

extend Decimal: Addable[Int64] {
    type Output = Decimal
    public consuming func add(consuming other: Int64) -> Decimal { self.adding(Decimal(from: other)) }
}

extend Decimal: Subtractable[Int64] {
    type Output = Decimal
    public consuming func subtract(consuming other: Int64) -> Decimal { self.subtracting(Decimal(from: other)) }
}

extend Decimal: Multipliable[Int64] {
    type Output = Decimal
    public consuming func multiply(consuming other: Int64) -> Decimal { self.multiplied(by: Decimal(from: other)) }
}

extend Decimal: Divisible[Int64] {
    type Output = Decimal
    public consuming func divide(consuming other: Int64) -> Decimal { self.divided(by: Decimal(from: other)) }
}

extend Decimal: Remainder[Int64] {
    type Output = Decimal
    public consuming func remainder(consuming other: Int64) -> Decimal { self.remainder(dividingBy: Decimal(from: other)) }
}

extend Decimal: AddAssign[Int64], SubtractAssign[Int64], MultiplyAssign[Int64], DivideAssign[Int64], RemainderAssign[Int64] {
    public mutating func addAssign(other: Int64) { self = self.adding(Decimal(from: other)); }
    public mutating func subtractAssign(other: Int64) { self = self.subtracting(Decimal(from: other)); }
    public mutating func multiplyAssign(other: Int64) { self = self.multiplied(by: Decimal(from: other)); }
    public mutating func divideAssign(other: Int64) { self = self.divided(by: Decimal(from: other)); }
    public mutating func remainderAssign(other: Int64) { self = self.remainder(dividingBy: Decimal(from: other)); }
}
