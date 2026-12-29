// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-exit: 0

// The payload's type is only known after monomorphization, where it turns
// out to be move-only, so no arm may be taken for one that moves nothing.

module Test

struct Ticket: not Copyable {
    var id: Int64
    var log: Pointer[Int64]
    deinit { unsafe { self.log.write(self.log.read() * 10 + self.id); } }
}

protocol Source {
    type Item: not Copyable
    func make() -> Item
}

struct Tickets: Source {
    var log: Pointer[Int64]
    type Item = Ticket
    func make() -> Ticket { Ticket(id: 1, log: self.log) }
}

enum Slot[S]: not Copyable where S: Source {
    case Full(S.Item)
    case Empty
}

func drain[S](source: S) -> Int64 where S: Source {
    var slot = Slot[S].Full(source.make());
    var full: Int64 = 0;
    for _ in 0..<2 {
        match slot {
            .Full(item) => { full += 1; },
            .Empty => { full += 10; }
        };
        slot = .Empty;
    }
    full
}

@main
func main() -> Int64 {
    var drops: Int64 = 0;
    let log = Pointer(to: drops);
    let full = drain(Tickets(log: log));
    if full != 11 { return 1; }
    let count = unsafe log.read();
    if count != 1 { return 2; }     // dropped exactly once
    0
}
