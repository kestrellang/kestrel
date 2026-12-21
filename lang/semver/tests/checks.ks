// Behavior checks for semver: SemVer 2.0.0 parsing and precedence (the
// spec's own examples), and VersionReq matching for every operator.

module semver_tests

import semver.(Version, VersionReq, SemverError)

func check(name: String, got: String, want: String) {
    if got == want { print("PASS \(name)\n"); } else { print("FAIL \(name)\n  got  \(got)\n  want \(want)\n"); }
}

func checkBool(name: String, got: Bool, want: Bool) {
    check(name, "\(got)", "\(want)")
}

/// Parses `text` and prints it back, or the error message.
func roundTrip(text: String) -> String {
    match Version.parse(text) {
        .Ok(v) => "\(v)",
        .Err(e) => "\(e)"
    }
}

func version(text: String) -> Version {
    Version.parse(text) ?? Version(major: 999, minor: 999, patch: 999)
}

func isValid(text: String) -> Bool {
    match Version.parse(text) {
        .Ok(_) => true,
        .Err(_) => false
    }
}

/// True when `req` parses and matches `text`.
func reqMatches(req: String, text: String) -> Bool {
    match VersionReq.parse(req) {
        .Ok(r) => r.matches(version(text)),
        .Err(e) => {
            print("FAIL requirement \(req) did not parse: \(e)\n");
            false
        }
    }
}

func reqValid(req: String) -> Bool {
    match VersionReq.parse(req) {
        .Ok(_) => true,
        .Err(_) => false
    }
}

func reqString(req: String) -> String {
    match VersionReq.parse(req) {
        .Ok(r) => "\(r)",
        .Err(e) => "\(e)"
    }
}

func expectMatch(req: String, yes: Array[String], no: Array[String]) {
    for v in yes {
        checkBool("\(req) matches \(v)", reqMatches(req, v), true)
    }
    for v in no {
        checkBool("\(req) rejects \(v)", reqMatches(req, v), false)
    }
}

@main
func main() {
    // ---- Parsing and formatting ----
    check("plain", roundTrip("1.2.3"), "1.2.3");
    check("zeros", roundTrip("0.0.0"), "0.0.0");
    check("pre and build", roundTrip("1.0.0-alpha.1+build.5"), "1.0.0-alpha.1+build.5");
    check("hyphens in pre", roundTrip("1.0.0-x-y-z.--"), "1.0.0-x-y-z.--");
    check("build leading zeros ok", roundTrip("1.0.0+0001.exp-sha"), "1.0.0+0001.exp-sha");
    check("pre with hyphen in core position", roundTrip("1.0.0-0.3.7"), "1.0.0-0.3.7");
    check("max u64", roundTrip("18446744073709551615.0.0"), "18446744073709551615.0.0");

    let v = version("10.20.30-rc.4+sha.abc");
    check("fields", "\(v.major) \(v.minor) \(v.patch) \(v.preRelease.count) \(v.build.count)", "10 20 30 2 2");
    checkBool("isPreRelease", v.isPreRelease, true);
    checkBool("release not pre", version("1.0.0").isPreRelease, false);

    let invalid = ["", "1", "1.2", "1.2.3.4", "01.2.3", "1.02.3", "1.2.03", "1.2.3-", "1.2.3+",
                   "1.2.3-01", "1.2.3-a..b", "1.2.3+a..b", "v1.2.3", " 1.2.3", "1.2.3 ", "1.2.3-a_b",
                   "1.2.3+a+b", "a.b.c", "-1.2.3", "1.2.-3", "18446744073709551616.0.0", "1..3"];
    for text in invalid {
        checkBool("rejects '\(text)'", isValid(text), false)
    }
    check("error message", roundTrip("01.2.3"), "invalid version \"01.2.3\": leading zero in major version");
    check("error message parts", roundTrip("1.2"), "invalid version \"1.2\": expected MAJOR.MINOR.PATCH");

    // ---- Precedence (SemVer 2.0.0 §11 examples) ----
    let chain = ["1.0.0-alpha", "1.0.0-alpha.1", "1.0.0-alpha.beta", "1.0.0-beta", "1.0.0-beta.2",
                 "1.0.0-beta.11", "1.0.0-rc.1", "1.0.0", "2.0.0", "2.1.0", "2.1.1", "10.0.0"];
    var i: Int64 = 0;
    while i + 1 < chain.count {
        let a = version(chain(i));
        let b = version(chain(i + 1));
        checkBool("\(chain(i)) < \(chain(i + 1))", a < b, true);
        checkBool("\(chain(i + 1)) > \(chain(i))", b > a, true);
        i = i + 1
    }
    checkBool("build ignored by precedence", version("1.0.0+a").comparePrecedence(to: version("1.0.0+b")) == Ordering.Equal, true);
    checkBool("build breaks == ties", version("1.0.0+a") == version("1.0.0+b"), false);
    checkBool("equal versions", version("1.2.3-a.1+b") == version("1.2.3-a.1+b"), true);
    checkBool("numeric ids compare numerically", version("1.0.0-2") < version("1.0.0-10"), true);
    checkBool("numeric before alphanumeric", version("1.0.0-999") < version("1.0.0-a"), true);

    // ---- Bumps ----
    check("nextMajor", "\(version("1.4.2-rc.1+b").nextMajor())", "2.0.0");
    check("nextMinor", "\(version("1.4.2").nextMinor())", "1.5.0");
    check("nextPatch", "\(version("1.4.2").nextPatch())", "1.4.3");
    check("nextPatch of pre", "\(version("1.4.2-rc.1").nextPatch())", "1.4.2");

    // ---- Requirements ----
    expectMatch("*", ["0.0.1", "1.2.3", "99.0.0"], ["1.0.0-alpha"]);
    expectMatch("1.2.3", ["1.2.3", "1.2.3+build"], ["1.2.4", "1.2.2", "1.2.3-alpha"]);
    expectMatch("=1.2.3", ["1.2.3"], ["1.3.0"]);
    expectMatch("1.2", ["1.2.0", "1.2.99"], ["1.3.0", "1.1.9"]);
    expectMatch("1.2.*", ["1.2.0", "1.2.5"], ["1.3.0"]);
    expectMatch("1.x", ["1.0.0", "1.9.9"], ["2.0.0", "0.9.0"]);
    expectMatch("1", ["1.0.0", "1.9.9"], ["2.0.0"]);
    expectMatch(">1.2.3", ["1.2.4", "2.0.0"], ["1.2.3", "1.0.0"]);
    expectMatch(">=1.2.3", ["1.2.3", "1.3.0"], ["1.2.2"]);
    expectMatch("<1.2.3", ["1.2.2", "0.1.0"], ["1.2.3", "1.3.0"]);
    expectMatch("<=1.2.3", ["1.2.3", "1.0.0"], ["1.2.4"]);
    expectMatch(">1.2", ["1.3.0", "2.0.0"], ["1.2.9"]);
    expectMatch("<2", ["1.99.99"], ["2.0.0"]);
    expectMatch("<=1.2", ["1.2.99"], ["1.3.0"]);
    expectMatch("~1.2.3", ["1.2.3", "1.2.9"], ["1.3.0", "1.2.2"]);
    expectMatch("~1.2", ["1.2.0", "1.2.9"], ["1.3.0"]);
    expectMatch("~1", ["1.0.0", "1.9.0"], ["2.0.0"]);
    expectMatch("^1.2.3", ["1.2.3", "1.9.0"], ["2.0.0", "1.2.2"]);
    expectMatch("^1.2", ["1.2.0", "1.9.0"], ["2.0.0", "1.1.0"]);
    expectMatch("^1", ["1.0.0", "1.9.0"], ["2.0.0"]);
    expectMatch("^0.2.3", ["0.2.3", "0.2.9"], ["0.3.0", "0.2.2"]);
    expectMatch("^0.2", ["0.2.0", "0.2.9"], ["0.3.0"]);
    expectMatch("^0.0.3", ["0.0.3"], ["0.0.4", "0.0.2"]);
    expectMatch("^0.0", ["0.0.0", "0.0.9"], ["0.1.0"]);
    expectMatch("^0", ["0.0.1", "0.9.0"], ["1.0.0"]);
    expectMatch(">=1.2.0, <1.5.0", ["1.2.0", "1.4.9"], ["1.5.0", "1.1.0"]);
    expectMatch("  >= 1.2 ,  < 2  ", ["1.5.0"], ["2.0.0"]);

    // Pre-releases are opt-in for their own release line only.
    expectMatch(">=1.2.3-alpha", ["1.2.3-alpha", "1.2.3-beta", "1.2.3", "1.3.0"], ["1.3.0-alpha", "1.2.3-0"]);
    expectMatch("^1.2.3-rc.1", ["1.2.3-rc.1", "1.2.3-rc.2", "1.2.3", "1.5.0"], ["1.2.3-beta", "1.5.0-rc.1"]);
    expectMatch("=1.2.3-rc.1", ["1.2.3-rc.1"], ["1.2.3-rc.2", "1.2.3"]);
    expectMatch("^1.2", [], ["1.3.0-rc.1"]);
    expectMatch("<1.2.3", ["1.2.2"], ["1.2.3-alpha"]);

    // Requirement parsing and formatting.
    check("format any", reqString("*"), "*");
    check("format caret", reqString("^1.2"), "^1.2");
    check("format list", reqString(">=1.2.0,<2"), ">=1.2.0, <2");
    check("format bare", reqString("1.2.3-rc.1"), "=1.2.3-rc.1");
    check("format wildcard", reqString("1.2.x"), "=1.2");
    let badReqs = ["", ",", "1.2.3,", ">=", "^", "1.2.3+build", "1.*.3", "1.2-rc.1", "1.2.3.4",
                   "01.2", "a", "=>1.2.3", "1.2.3 4"];
    for r in badReqs {
        checkBool("rejects req '\(r)'", reqValid(r), false)
    }
    check("req error message", reqString("^1.2.3+b"), "invalid requirement \"^1.2.3+b\": build metadata is not allowed in a requirement");
    checkBool("exactly()", VersionReq.exactly(version("1.2.3-rc.1+b")).matches(version("1.2.3-rc.1")), true);
    checkBool("any", VersionReq.any.matches(version("4.5.6")), true);
}
