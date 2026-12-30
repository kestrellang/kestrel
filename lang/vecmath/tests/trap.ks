// Mat4.at(row:column:) with an out-of-range index: run.sh expects this
// program to trap with the message below rather than read row 3.

module vecmath_trap

import vecmath.(Mat4)

@main
func main() {
    let value = Mat4.identity.at(row: 4, column: 0);
    print("no trap: \(value)\n");
}
