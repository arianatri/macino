import Foundation

@main struct GenerateEncodingCases {
static func main() throws {
let cases: [[String: Any]] = MirrorProfile.all.flatMap { profile in
    profile.frameRates.map { rate in
        ["profile": profile.id, "fps": rate.rawValue,
         "args": profile.ffmpegArguments(videoFIFOPath: CommandLine.arguments[1] + "/video.bgra",
                                          audioFIFOPath: CommandLine.arguments[1] + "/audio.pcm", frameRate: rate)]
    }
}
let data = try JSONSerialization.data(withJSONObject: cases)
try data.write(to: URL(fileURLWithPath: CommandLine.arguments[1] + "/cases.json"))
}
}
