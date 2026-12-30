module Aerie

import wgpu.(PresentMode)

/// What the environment asks of a run, read once at startup:
/// `AERIE_VIEW` (view distance in chunks), `AERIE_TIME` (time of day, 0 to
/// 1), `AERIE_PLAY=1` (skip the title), `AERIE_SAVE` (a save path, or
/// `none`), `AERIE_FRAMES` (quit after n frames), `AERIE_VSYNC=0` (draw as fast
/// as possible, to measure frame rate), `AERIE_TOUR=n` (fly straight
/// east at n blocks a second, to measure loading while moving),
/// `AERIE_QUALITY` (`low`, `medium` or `high`, the default) and `AERIE_BENCH` (time generation
/// and meshing over n runs instead of playing).
struct Settings {
    /// How many chunk columns around the player are loaded and drawn.
    var viewRadius: Int64
    var startTime: Float32?
    var skipTitle: Bool
    var savePath: String?
    /// 0 for no limit.
    var maxFrames: Int64
    /// Wait for the display's refresh before showing each frame.
    var vsync: Bool
    var quality: Quality
    /// Blocks per second to fly east on its own, or 0 to play normally.
    var tourSpeed: Float32
    var benchRuns: Int64?

    static func fromEnvironment() -> Settings {
        let view = Int64(parsing: Environment.variable("AERIE_VIEW") ?? "") ?? defaultViewRadius;
        let save = Environment.variable("AERIE_SAVE") ?? defaultSavePath();
        Settings(
            viewRadius: view.clamp(minViewRadius, maxViewRadius),
            startTime: Float32(parsing: Environment.variable("AERIE_TIME") ?? ""),
            skipTitle: Environment.variable("AERIE_PLAY").isSome,
            savePath: if save == "none" { .None } else { .Some(save) },
            maxFrames: Int64(parsing: Environment.variable("AERIE_FRAMES") ?? "") ?? 0,
            vsync: (Environment.variable("AERIE_VSYNC") ?? "1") != "0",
            quality: Quality.named(Environment.variable("AERIE_QUALITY") ?? "") ?? .High,
            tourSpeed: Float32(parsing: Environment.variable("AERIE_TOUR") ?? "") ?? 0.0,
            benchRuns: match Environment.variable("AERIE_BENCH") {
                .Some(runs) => .Some(Int64(parsing: runs) ?? 10),
                .None => .None
            }
        )
    }

    /// How far chunks are drawn, in blocks.
    var viewDistance: Float32 { Float32(rounding: self.viewRadius * chunkSize) }

    /// How the renderer should look and show frames.
    var graphics: Graphics {
        Graphics(presentMode: if self.vsync { .Fifo } else { .Immediate }, quality: self.quality)
    }
}
