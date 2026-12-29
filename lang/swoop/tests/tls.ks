// Checks which servers swoop trusts over HTTPS. Arguments: the ports of two
// local servers whose certificates both come from a trusted authority. The
// first server's is for localhost and 127.0.0.1, the second's for another
// name.

module swoop.tests.tls

import swoop.swoop.(Swoop)

func check(name: String, got: String, want: String) {
    if got == want { println("PASS \(name)"); } else { println("FAIL \(name): got \(got), want \(want)"); }
}
func outcome(url: String) -> String {
    match Swoop().timeout(.seconds(5)).fetch(url) { .Ok(response) => "\(response.status.code)", .Err(_) => "refused" }
}

@main
func main() {
    let ports = Process.arguments();
    check("certificate for the host name", outcome("https://localhost:\(ports(1))/"), "200");
    check("certificate for the address", outcome("https://127.0.0.1:\(ports(1))/"), "200");
    check("certificate for another host name", outcome("https://localhost:\(ports(2))/"), "refused");
    check("certificate for another address", outcome("https://127.0.0.1:\(ports(2))/"), "refused");
}
