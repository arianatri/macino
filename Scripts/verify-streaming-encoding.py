#!/usr/bin/env python3
"""Exercise the app's FFmpeg arguments with generated video and audio. No TV required."""
import json
import os
import pathlib
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
os.chdir(ROOT)
os.environ.setdefault('DEVELOPER_DIR', '/Applications/Xcode.app/Contents/Developer')


def run(args):
    return subprocess.run(args, check=True, capture_output=True, timeout=90)


with tempfile.TemporaryDirectory(prefix='macino-encoding-') as directory:
    work = pathlib.Path(directory)
    run(['swiftc', 'Sources/macino/Profiles.swift', 'Tests/StreamingCleanup/GenerateEncodingCases.swift', '-o', str(work/'cases')])
    run([str(work/'cases'), directory])
    run(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=size=1280x720:rate=60',
         '-frames:v', '60', '-pix_fmt', 'bgra', '-f', 'rawvideo', str(work/'source.bgra')])
    run(['ffmpeg', '-v', 'error', '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000:duration=1',
         '-ac', '2', '-f', 's16le', str(work/'audio.pcm')])
    with (work/'source.bgra').open('rb') as source:
        frames = source.read()
    for case in json.loads((work/'cases.json').read_text()):
        fps = case['fps']
        (work/'video.bgra').write_bytes(frames[:1280 * 720 * 4 * fps])
        result = run(['ffmpeg'] + case['args'])
        output = work/'output.stream'
        output.write_bytes(result.stdout)
        streams = json.loads(run(['ffprobe', '-v', 'error', '-show_streams', '-of', 'json', str(output)]).stdout)['streams']
        video = next(s for s in streams if s['codec_type'] == 'video')
        audio = next(s for s in streams if s['codec_type'] == 'audio')
        numerator, denominator = map(int, video['r_frame_rate'].split('/'))
        assert numerator / denominator == fps, (case['profile'], fps, video['r_frame_rate'])
        assert audio['sample_rate'] == '48000' and audio['channels'] == 2, audio
        print(f"PASS {case['profile']} {fps} fps {video['codec_name']} + {audio['codec_name']}")
