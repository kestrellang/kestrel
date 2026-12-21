// Demo from the tui screenshots. Build like examples/browser.ks.

module wizard

import ansi.(Style, standardOutput)
import tui.(Confirm, Select, Input)

@main
func main() -> () throws IoError {
    var out = standardOutput();
    try out.write(line: "\(Style.bold("flock new")) \(Style.dim("· create a Kestrel package"))");
    let name = try Input("Package name").placeholder("my-app").ask() ?? "my-app";
    let kind = try Select("Template", options: [
        "binary      \(Style.dim("a command-line program"))",
        "library     \(Style.dim("a package other code imports"))",
        "tui         \(Style.dim("a terminal app using tui"))",
        "web         \(Style.dim("a sojourn extension"))"
    ]).startingAt(2).ask();
    let token = try Input("Registry token").masked().ask();
    let git = try Confirm("Initialize a git repository?").ask();
    try out.write(line: "");
    try out.write(line: "\(Style.green("✓")) Created \(Style.bold(name)) in ./\(name)");
    try out.write(line: "  \(Style.dim("next:")) cd \(name) && flock run");
    try out.flush();
    .Ok(())
}
