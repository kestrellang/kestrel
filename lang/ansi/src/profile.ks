// Color profiles: how much of ANSI styling an output can show, and the
// detection rules that pick one from the environment.

module ansi

/// How much styling an output can show, from none to 24-bit color.
///
/// A `Terminal` writer rewrites everything written through it to fit its
/// profile, so styling code can always produce full color.
public enum ColorProfile: Equatable {
    /// No escape sequences at all: output to a file, a pipe or a dumb
    /// terminal.
    case Plain
    /// Text attributes (bold, underline, …) and cursor control, but no
    /// color: a terminal whose user set `NO_COLOR`.
    case NoColor
    /// The 16 named colors.
    case Basic
    /// The 256-color palette.
    case Extended
    /// 24-bit RGB.
    case TrueColor

    /// Equal profiles.
    public func isEqual(to other: ColorProfile) -> Bool {
        self.rank == other.rank
    }

    /// The profile for a stream, from whether it is a terminal and the
    /// conventional environment variables:
    ///
    /// - `NO_COLOR` (non-empty) turns color off but keeps attributes.
    /// - `CLICOLOR_FORCE` or `FORCE_COLOR` (non-empty, not `0`) style
    ///   output even when it isn't a terminal. `FORCE_COLOR=2` and `3`
    ///   ask for 256 and 24-bit color.
    /// - Otherwise output that isn't a terminal, or `TERM=dumb`, is plain.
    /// - `COLORTERM=truecolor` or `24bit` means 24-bit color, a `TERM`
    ///   containing `256color` means 256 colors, and anything else gets
    ///   the 16 named colors.
    ///
    /// # Examples
    ///
    /// ```
    /// let profile = ColorProfile.detect(StandardOutput().isTerminal);
    /// ```
    public static func detect(isTerminal: Bool, environment: TerminalEnvironment = TerminalEnvironment.current()) -> ColorProfile {
        let forced = environment.forcedLevel;
        if not isTerminal and forced == 0 { return .Plain }
        if forced == 0 and environment.term == "dumb" { return .Plain }
        if isSet(environment.noColor) { return .NoColor }
        if forced >= 3 { return .TrueColor }
        if let some colorTerm = environment.colorTerm {
            if colorTerm == "truecolor" or colorTerm == "24bit" { return .TrueColor }
        }
        if forced == 2 { return .Extended }
        if let some term = environment.term {
            if term.contains("256color") { return .Extended }
        }
        .Basic
    }

    /// The profile for standard output.
    public static func forStandardOutput() -> ColorProfile {
        ColorProfile.detect(StandardOutput().isTerminal)
    }

    /// The profile for standard error.
    public static func forStandardError() -> ColorProfile {
        ColorProfile.detect(StandardError().isTerminal)
    }

    /// Whether any escape sequences may be written.
    public var allowsEscapes: Bool { self.rank > 0 }

    /// Whether any color may be written.
    public var allowsColor: Bool { self.rank > 1 }

    /// Orders the profiles from `Plain` (0) to `TrueColor` (4).
    internal var rank: Int64 {
        match self {
            .Plain => 0,
            .NoColor => 1,
            .Basic => 2,
            .Extended => 3,
            .TrueColor => 4
        }
    }
}

/// The environment variables that decide a `ColorProfile`. Build one by
/// hand to test detection without touching the real environment.
public struct TerminalEnvironment {
    /// `NO_COLOR`
    public var noColor: String?
    /// `CLICOLOR_FORCE`
    public var cliColorForce: String?
    /// `FORCE_COLOR`
    public var forceColor: String?
    /// `TERM`
    public var term: String?
    /// `COLORTERM`
    public var colorTerm: String?

    /// @name Empty
    /// No variables set.
    public init() {
        self.noColor = null;
        self.cliColorForce = null;
        self.forceColor = null;
        self.term = null;
        self.colorTerm = null;
    }

    /// The variables of the running process.
    public static func current() -> TerminalEnvironment {
        var env = TerminalEnvironment();
        env.noColor = Environment.variable("NO_COLOR");
        env.cliColorForce = Environment.variable("CLICOLOR_FORCE");
        env.forceColor = Environment.variable("FORCE_COLOR");
        env.term = Environment.variable("TERM");
        env.colorTerm = Environment.variable("COLORTERM");
        env
    }

    /// The level color is forced to: 0 not forced, 1 basic, 2 256-color,
    /// 3 24-bit.
    internal var forcedLevel: Int64 {
        if let some v = self.forceColor {
            if v == "2" { return 2 }
            if v == "3" { return 3 }
            if isSet(self.forceColor) and v != "0" and v != "false" { return 1 }
        }
        if let some v = self.cliColorForce {
            if isSet(self.cliColorForce) and v != "0" { return 1 }
        }
        0
    }
}

/// A variable that is present and non-empty.
func isSet(value: String?) -> Bool {
    if let some v = value { not v.isEmpty } else { false }
}
