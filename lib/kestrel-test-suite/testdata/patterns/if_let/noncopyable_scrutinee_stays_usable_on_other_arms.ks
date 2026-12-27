// test: execution
// stdlib: true
// expect-exit: 0

// An arm moves a non-Copyable scrutinee only if it binds a non-Copyable part
// by value. On every other arm the local stays in place, so it can be matched
// again, also in a loop, and is dropped exactly once.

module Test

struct Resource: not Copyable {
    var id: Int64
    var drops: Pointer[Int64]

    deinit { unsafe self.drops.write(self.drops.read() + 1); }
}

enum Failure { case Bad }

enum Choice: not Copyable {
    case A(Resource)
    case B(Resource)
    case C
}

func make(id: Int64, drops: Pointer[Int64]) -> Resource throws Failure {
    if id < 0 { throw Failure.Bad; }
    Resource(id: id, drops: drops)
}

func twice(id: Int64, drops: Pointer[Int64]) -> Int64 {
    let made = make(id, drops);
    if let .Err(_) = made { return -1; }
    guard let .Ok(resource) = made else { return -2; }
    resource.id
}

func parameter(consuming choice: Choice) -> Int64 {
    if let .A(resource) = choice { return resource.id; }
    if let .B(resource) = choice { return resource.id + 100; }
    7
}

func inLoop(id: Int64, drops: Pointer[Int64]) -> Int64 {
    let made = make(id, drops);
    var rounds: Int64 = 0;
    while rounds < 3 {
        if let .Err(_) = made { return -1; }
        rounds += 1;
    }
    if let .Ok(resource) = made { return resource.id + rounds; }
    return -2;
}

func reassigned(id: Int64, drops: Pointer[Int64]) -> Int64 {
    var made = make(id, drops);
    let first: Int64 = match made { .Err(_) => 1, .Ok(_) => 2 };
    made = make(id + 1, drops);
    let second: Int64 = match made { .Err(_) => 10, _ => 20 };
    first + second
}

@main
func main() -> Int64 {
    var count: Int64 = 0;
    let drops = Pointer(to: count);
    if twice(1, drops) != 1 or unsafe drops.read() != 1 { return 1; }
    if twice(-1, drops) != -1 or unsafe drops.read() != 1 { return 2; }
    if parameter(.A(Resource(id: 2, drops: drops))) != 2 or unsafe drops.read() != 2 { return 3; }
    if parameter(.B(Resource(id: 3, drops: drops))) != 103 or unsafe drops.read() != 3 { return 4; }
    if parameter(.C) != 7 or unsafe drops.read() != 3 { return 5; }
    if inLoop(4, drops) != 7 or unsafe drops.read() != 4 { return 6; }
    if reassigned(5, drops) != 22 or unsafe drops.read() != 6 { return 7; }
    if reassigned(-1, drops) != 21 or unsafe drops.read() != 7 { return 8; }
    0
}
