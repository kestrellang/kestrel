// test: diagnostics
// stdlib: false

module Test
            protocol Equatable { }
            struct NotEquatable { }
            protocol Container {
                type Item: Equatable;
            }
            struct BadContainer: Container { // ERROR(E457): type 'NotEquatable' does not satisfy bound 'Equatable' on associated type 'Item'
                type Item = NotEquatable;
            }
