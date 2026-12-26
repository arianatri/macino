//
//  Profiles.swift — encoder/container profiles for different TV generations.
//
//  Older DLNA TVs are extremely picky about what they accept from a *live*
//  source. The defaults here were reverse-engineered on a Philips 43PFS5301
//  (2016, non-Android) and cross-checked against the renderer profiles of
//  Universal Media Server and Serviio.
//
//  MirrorCast for macOS · Powered by Greenstein.Design
//

import Foundation

struct MirrorProfile: Equatable {
    let id: String
    let title: String
    let detail: String
    let mime: String
    let dlnaPN: String
    let fileExtension: String
    let videoArgs: [String]
    let audioArgs: [String]
    let muxArgs: [String]

    var dlnaFlags: String {
        if id == "m2ts-h264" {
            return dlnaPN + "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=ED100000000000000000000000000000"
        }
        return dlnaPN + "DLNA.ORG_OP=01;DLNA.ORG_CI=0;" +
        "DLNA.ORG_FLAGS=01500000000000000000000000000000"
    }

    static let all: [MirrorProfile] = [
        MirrorProfile(
            id: "ps",
            title: "MPEG-2 / AC3 (Recommended)",
            detail: "Standard definition. A good first choice for older TVs.",
            mime: "video/mpeg",
            dlnaPN: "DLNA.ORG_PN=MPEG_PS_PAL;",
            fileExtension: "mpg",
            videoArgs: ["-vf", "scale=720:576,setdar=16/9,format=yuv420p", "-r", "25",
                        "-c:v", "mpeg2video", "-b:v", "4500k", "-minrate", "4500k",
                        "-maxrate", "4500k", "-bufsize", "1600k", "-g", "15"],
            audioArgs: ["-c:a", "ac3", "-b:a", "192k", "-ar", "48000", "-ac", "2"],
            muxArgs: ["-max_interleave_delta", "500000", "-flush_packets", "1",
                      "-muxrate", "8000000", "-f", "vob"]),

        MirrorProfile(
            id: "ps-mp2",
            title: "MPEG-2 / MP2",
            detail: "Try this if your TV has no sound with AC3.",
            mime: "video/mpeg",
            dlnaPN: "DLNA.ORG_PN=MPEG_PS_PAL;",
            fileExtension: "mpg",
            videoArgs: ["-vf", "scale=720:576,setdar=16/9,format=yuv420p", "-r", "25",
                        "-c:v", "mpeg2video", "-b:v", "4500k", "-minrate", "4500k",
                        "-maxrate", "4500k", "-bufsize", "1600k", "-g", "15"],
            audioArgs: ["-c:a", "mp2", "-b:a", "192k", "-ar", "48000", "-ac", "2"],
            muxArgs: ["-max_interleave_delta", "500000", "-flush_packets", "1",
                      "-muxrate", "8000000", "-f", "vob"]),

        MirrorProfile(
            id: "m2ts",
            title: "M2TS / MPEG-2",
            detail: "Standard definition transport stream.",
            mime: "video/vnd.dlna.mpeg-tts",
            dlnaPN: "DLNA.ORG_PN=MPEG_TS_SD_EU_T;",
            fileExtension: "m2ts",
            videoArgs: ["-vf", "scale=720:576,setdar=16/9,format=yuv420p", "-r", "25",
                        "-c:v", "mpeg2video", "-b:v", "4500k", "-maxrate", "5M",
                        "-bufsize", "1800k", "-g", "15"],
            audioArgs: ["-c:a", "ac3", "-b:a", "192k", "-ar", "48000", "-ac", "2"],
            muxArgs: ["-max_interleave_delta", "500000", "-flush_packets", "1",
                      "-mpegts_m2ts_mode", "1", "-f", "mpegts"]),

        MirrorProfile(
            id: "mkv-h264",
            title: "H.264 / MKV (HD)",
            detail: "720p HD for TVs that support H.264 in MKV.",
            mime: "video/x-matroska",
            dlnaPN: "",
            fileExtension: "mkv",
            videoArgs: ["-vf", "scale=-2:720,format=yuv420p", "-r", "25",
                        "-c:v", "libx264", "-profile:v", "high", "-level", "4.0",
                        "-preset", "ultrafast", "-tune", "zerolatency",
                        "-b:v", "3500k", "-maxrate", "4M", "-bufsize", "6M", "-g", "50"],
            audioArgs: ["-c:a", "ac3", "-b:a", "192k", "-ar", "48000", "-ac", "2"],
            muxArgs: ["-max_interleave_delta", "500000", "-flush_packets", "1",
                      "-f", "matroska"]),

        MirrorProfile(
            id: "m2ts-h264",
            title: "H.264 / MPEG-TS (HD)",
            detail: "720p HD with AC3 audio in a standard transport stream.",
            mime: "video/mpeg",
            dlnaPN: "DLNA.ORG_PN=AVC_TS_MP_HD_AC3_ISO;",
            fileExtension: "ts",
            videoArgs: ["-vf", "scale=-2:720,format=yuv420p", "-r", "25",
                        "-c:v", "libx264", "-profile:v", "main", "-level", "3.1",
                        "-preset", "ultrafast", "-tune", "zerolatency",
                        "-b:v", "3500k", "-maxrate", "4M", "-bufsize", "6M", "-g", "50"],
            audioArgs: ["-c:a", "ac3", "-b:a", "192k", "-ar", "48000", "-ac", "2"],
            muxArgs: ["-max_interleave_delta", "500000", "-flush_packets", "1",
                      "-f", "mpegts"]),
    ]

    static func by(id: String) -> MirrorProfile {
        all.first { $0.id == id } ?? all[0]
    }

    func ffmpegArguments(videoFIFOPath: String, audioFIFOPath: String?) -> [String] {
        var args = ["-hide_banner", "-loglevel", "warning", "-probesize", "32", "-analyzeduration", "0",
                    "-f", "rawvideo", "-pixel_format", "bgra", "-video_size", "1280x720",
                    "-framerate", "25", "-i", videoFIFOPath]
        if let audioFIFOPath {
            args += ["-probesize", "32", "-analyzeduration", "0", "-f", "s16le", "-ar", "48000", "-ac", "2", "-i", audioFIFOPath,
                     "-map", "0:v:0", "-map", "1:a:0"]
        }
        args += videoArgs
        args += (audioFIFOPath != nil ? audioArgs : ["-an"])
        args += muxArgs
        args.append("pipe:1")
        return args
    }
}
