import Foundation

func verifyFrameRates() {
    for rate in MirrorFrameRate.allCases {
        precondition(rate.audioFramesPerTick * Int64(rate.rawValue) == 48_000)
        let args = MirrorProfile.by(id: "m2ts-h264").ffmpegArguments(
            videoFIFOPath: "/video", audioFIFOPath: "/audio", frameRate: rate)
        for flag in ["-framerate", "-r"] {
            let index = args.firstIndex(of: flag)!
            precondition(args[index + 1] == String(rate.rawValue))
        }
    }
    precondition(MirrorProfile.by(id: "ps").frameRates == [.fps25])
}
