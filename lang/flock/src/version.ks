// Version parsing for flock, backed by the semver package.
//
// semver owns the Version and VersionReq types and their rules; this module
// only adapts semver's errors to FlockError so call sites can `try` them.

module flock.version

import flock.error.(FlockError)
import semver.(Version, VersionReq)

/// Parses a SemVer 2.0.0 version like "1.2.3" or "1.0.0-rc.1".
public func parseVersion(s s: String) -> Version throws FlockError {
    match Version.parse(s) {
        .Ok(v) => .Ok(v),
        .Err(e) => throw FlockError.InvalidVersion("\(e)")
    }
}

/// Parses a version requirement like "^1.2.3", "~1.2", ">=1.0, <2", "1.2.3" or "*".
public func parseConstraint(s s: String) -> VersionReq throws FlockError {
    match VersionReq.parse(s) {
        .Ok(r) => .Ok(r),
        .Err(e) => throw FlockError.InvalidVersion("\(e)")
    }
}
