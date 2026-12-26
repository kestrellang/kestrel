/// Shell completion scripts generated from a command definition, so a
/// tool's completions can't drift from its real subcommands and flags.
///
/// ```text
/// flock completions bash > /etc/bash_completion.d/flock
/// flock completions zsh  > "${fpath[1]}/_flock"
/// flock completions fish > ~/.config/fish/completions/flock.fish
/// ```

module clutch.command

import clutch.argument.(Argument)

/// One command in the tree with the subcommand words that lead to it.
struct CompletionNode: Cloneable {
    /// Subcommand words from the root, space-separated (`"store add"`);
    /// empty for the root.
    var path: String
    /// The leaf subcommand name; the program name for the root.
    var name: String
    var subcommands: Array[(String, String)]
    var arguments: Array[Argument]

    func clone() -> CompletionNode {
        CompletionNode(path: self.path.clone(), name: self.name.clone(), subcommands: self.subcommands.clone(), arguments: self.arguments.clone())
    }
}

extend Command {
    /// A completion script for `shell` (`"bash"`, `"zsh"` or `"fish"`), or
    /// null for a shell it doesn't know.
    ///
    /// # Examples
    ///
    /// ```
    /// match cmd.completionScript(for: "bash") {
    ///     some script => print(script),
    ///     null => eprintln("unknown shell")
    /// };
    /// ```
    public func completionScript(for shell: String) -> String? {
        var nodes = Array[CompletionNode]();
        self.collectNodes("", into: nodes);
        if shell == "bash" { return .Some(bashScript(self.name, nodes)) }
        if shell == "zsh" { return .Some("#compdef \(self.name)\nautoload -U +X bashcompinit && bashcompinit\n\(bashScript(self.name, nodes))") }
        if shell == "fish" { return .Some(fishScript(self.name, nodes)) }
        null
    }

    /// Appends this command and every descendant, parents first.
    func collectNodes(path: String, mutating into nodes: Array[CompletionNode]) {
        var subs = Array[(String, String)]();
        for sub in self.subcommands {
            subs.append((sub.name.clone(), sub._about.clone() ?? ""));
        }
        nodes.append(CompletionNode(path: path.clone(), name: self.name.clone(), subcommands: subs, arguments: self.arguments.clone()));
        for sub in self.subcommands {
            let childPath = if path.isEmpty { sub.name.clone() } else { "\(path) \(sub.name)" };
            sub.collectNodes(childPath, into: nodes);
        }
    }
}

/// The words offered at `node`: its subcommands, then its long and short flags.
func completionWords(node: &CompletionNode) -> String {
    var words = Array[String]();
    for (name, _) in node.subcommands { words.append(name.clone()); }
    for arg in node.arguments {
        if let some long = arg.longFlag { words.append("--\(long)"); }
        if let some short = arg.shortFlag { words.append("-\(short)"); }
    }
    words.append("--help");
    words.joined(by: " ")
}

/// A bash function that finds the deepest subcommand path among the words
/// typed so far and offers that command's words. zsh runs it through
/// bashcompinit.
func bashScript(program: String, nodes: Array[CompletionNode]) -> String {
    let fn = "_\(program.replaced("-", with: "_"))";
    var out = "\(fn)() {\n";
    out.append("    local cur=\"${COMP_WORDS[COMP_CWORD]}\" path=\"\" w i\n");
    out.append("    for ((i = 1; i < COMP_CWORD; i++)); do\n");
    out.append("        w=\"${COMP_WORDS[i]}\"\n");
    out.append("        case \"$w\" in -*) ;; *) path=\"${path:+$path }$w\" ;; esac\n");
    out.append("    done\n");
    out.append("    local words=\"\"\n");
    out.append("    case \"$path\" in\n");
    // Deepest paths first, so `store add x` matches `store add` before `store`.
    var depth: Int64 = 0;
    for node in nodes {
        let d = node.path.split(by: " ").iter().count();
        if d > depth { depth = d; }
    }
    while depth > 0 {
        for node in nodes {
            if node.path.isEmpty { continue }
            if node.path.split(by: " ").iter().count() != depth { continue }
            out.append("        \"\(node.path)\"|\"\(node.path) \"*) words=\"\(completionWords(node))\" ;;\n");
        }
        depth = depth - 1
    }
    out.append("        *) words=\"\(completionWords(nodes(0)))\" ;;\n");
    out.append("    esac\n");
    out.append("    COMPREPLY=($(compgen -W \"$words\" -- \"$cur\"))\n");
    out.append("}\n");
    out.append("complete -o default -F \(fn) \(program)\n");
    out
}

/// fish `complete` lines: subcommands offered once their parent is the last
/// subcommand seen, and flags with their help text.
func fishScript(program: String, nodes: Array[CompletionNode]) -> String {
    var out = "complete -c \(program) -f\n";
    for node in nodes {
        // The condition that `node` is the command being completed.
        let condition = if node.path.isEmpty {
            "__fish_use_subcommand"
        } else {
            "__fish_seen_subcommand_from \(node.name)"
        };
        for (name, about) in node.subcommands {
            out.append("complete -c \(program) -n '\(condition)' -a \(name) -d '\(fishQuote(about))'\n");
        }
        for arg in node.arguments {
            guard let some long = arg.longFlag else { continue }
            var line = "complete -c \(program) -n '\(condition)' -l \(long)";
            if let some short = arg.shortFlag { line.append(" -s \(short)"); }
            if not arg.isFlag { line.append(" -r"); }
            if let some about = arg.helpText { line.append(" -d '\(fishQuote(about))'"); }
            out.append("\(line)\n");
        }
    }
    out
}

/// `text` safe inside fish single quotes.
func fishQuote(text: String) -> String {
    text.replaced("\\", with: "\\\\").replaced("'", with: "\\'")
}
