// test: execution
// stdlib: true
// backends: cranelift,llvm
// expect-exit: 0

// A match that moves nothing leaves the scrutinee where it is. A mutating
// parameter and a captured local belong to someone else, so dropping them
// after the match would drop them twice.

module Test

struct Ticket: not Copyable {
    var log: Pointer[Int64]
    deinit { unsafe { self.log.write(self.log.read() + 1); } }
}

enum Slot: not Copyable {
    case Full(Ticket)
    case Empty
}

func count(log: Pointer[Int64]) -> Int64 { unsafe log.read() }

func isFull(mutating slot: Slot) -> Bool { match slot { .Empty => false, _ => true } }

func viaParameter(log: Pointer[Int64]) -> Int64 {
    var slot = Slot.Full(Ticket(log: log));
    if not isFull(slot) or not isFull(slot) { return 1; }
    if count(log) != 0 { return 2; }
    0
}

func viaCapture(log: Pointer[Int64]) -> Int64 {
    let slot = Slot.Full(Ticket(log: log));
    let check = { () in match slot { .Empty => false, _ => true } };
    if not check() or not check() { return 3; }
    if count(log) != 1 { return 4; }     // only the parameter's so far
    0
}

@main
func main() -> Int64 {
    var drops: Int64 = 0;
    let log = Pointer(to: drops);
    let first = viaParameter(log);
    if first != 0 { return first; }
    if count(log) != 1 { return 5; }
    let second = viaCapture(log);
    if second != 0 { return second; }
    if count(log) != 2 { return 6; }
    0
}
