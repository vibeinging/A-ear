import Foundation

/// Decides where a recording is split into chunks. A chunk ends once it is long enough *and*
/// the room has been quiet for a moment, so a sentence is not cut in two at the 5-minute
/// mark; when nobody stops talking, it ends anyway after a grace period.
///
/// Quiet means close to the noise floor, which is tracked from the levels themselves: it
/// follows the level straight down and creeps up slowly, so steady background noise becomes
/// the floor while speech never does.
public struct ChunkCutPolicy: Sendable, Equatable {
    public var targetFrames: Int64
    /// The longest a chunk waits past `targetFrames` for a pause.
    public var graceFrames: Int64
    /// How long it must have been quiet before a cut.
    public var quietFrames: Int64
    /// A buffer within this many dB of the floor is quiet.
    public var quietRiseDB: Float
    /// How fast the floor may rise, in dB per second of audio.
    public var floorRisePerSecond: Float
    /// A level this far below recent speech is quiet too, however far above the floor it is:
    /// with a digitally silent floor, room echo after a sentence never gets within a few dB of it.
    public var maximumDepthDB: Float
    /// How fast the remembered speech level fades, in dB per second.
    public var peakDecayPerSecond: Float
    public var sampleRate: Double

    public private(set) var floorDB: Float?
    public private(set) var peakDB: Float?
    public private(set) var quietRun: Int64 = 0

    public init(
        targetFrames: Int64, graceFrames: Int64, quietFrames: Int64, sampleRate: Double,
        quietRiseDB: Float = 6, floorRisePerSecond: Float = 2, maximumDepthDB: Float = 35, peakDecayPerSecond: Float = 1
    ) {
        self.targetFrames = max(1, targetFrames)
        self.graceFrames = max(0, graceFrames)
        self.quietFrames = max(1, quietFrames)
        self.sampleRate = sampleRate
        self.quietRiseDB = quietRiseDB
        self.floorRisePerSecond = floorRisePerSecond
        self.maximumDepthDB = maximumDepthDB
        self.peakDecayPerSecond = peakDecayPerSecond
    }

    /// Levels at or below this are quiet.
    public var quietThresholdDB: Float? {
        guard let floorDB else { return nil }
        let nearFloor = floorDB + quietRiseDB
        guard let peakDB else { return nearFloor }
        return max(nearFloor, min(peakDB - maximumDepthDB, peakDB - 10))
    }

    /// Feeds the level of the next `frames` frames.
    public mutating func observe(levelDB raw: Float, frames: Int64) {
        guard frames > 0 else { return }
        let level = max(raw.isFinite ? raw : -120, -120)
        let seconds = Float(Double(frames) / sampleRate)
        if let floor = floorDB {
            floorDB = level < floor ? level : min(level, floor + floorRisePerSecond * seconds)
        } else {
            floorDB = level
        }
        if let peak = peakDB {
            peakDB = max(level, peak - peakDecayPerSecond * seconds)
        } else {
            peakDB = level
        }
        if level <= quietThresholdDB ?? level {
            quietRun += frames
        } else {
            quietRun = 0
        }
    }

    /// Whether the chunk holding `framesWritten` frames should end before the next buffer.
    public func shouldCut(framesWritten: Int64) -> Bool {
        guard framesWritten >= targetFrames else { return false }
        return quietRun >= quietFrames || framesWritten >= targetFrames + graceFrames
    }
}
