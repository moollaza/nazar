#!/usr/bin/env python3
"""Join two takes of a film into one before/after video, scene by scene.

Usage: compose.py <before>.mp4 <after>.mp4 <out>.mp4

Reads the .log film.sh wrote beside each take. A scene lasts as long as its longer
side; the other side holds its last frame. Captions and crops come from the after take.
Needs ffmpeg and the Inter fonts (apt: ffmpeg fonts-inter).
"""
import re
import subprocess
import sys
import tempfile
from pathlib import Path

FPS, SCALE = 30, 2
PANE_W, PANE_H, MARGIN, HEADER, FOOTER = 920, 1140, 40, 84, 110
WIDTH, HEIGHT = 2 * PANE_W + 3 * MARGIN, HEADER + PANE_H + FOOTER
COLOURS = {  # background, text, quiet text
    "light": ("0xf2f2f7", "0x1c1c1e", "0x5b5b60"),
    "dark": ("0x1c1c1e", "0xffffff", "0xaeaeb2"),
}


def scenes(take):
    """[(start, end, crop, caption, speed)], in seconds from the start of the recording."""
    log = take.with_suffix(".log").read_text()
    zero = float(re.search(r"^START ([\d.]+)", log, re.M)[1])
    found = []
    for line in log.splitlines():
        kind, *rest = line.split("\t")
        if kind == "SCENE":
            start, crop, caption, speed = rest
        elif kind == "END":
            found.append((float(start) - zero, float(rest[0]) - zero, [int(n) for n in crop.split(",")], caption, float(speed)))
    return found


def font(weight):
    path = subprocess.run(["fc-match", "-f", "%{file}", f"Inter:style={weight}"], capture_output=True, text=True, check=True).stdout
    if "Inter" not in path:
        sys.exit(f"Inter {weight} is not installed")
    return path


def render(before, after, shot_before, shot_after, look, folder, name):
    background, text, quiet = COLOURS[look]
    x, y, w, h = (SCALE * n for n in shot_after[2])
    speed = shot_after[4]
    seconds = max(end - start for start, end, *_ in (shot_before, shot_after)) / speed
    graph = []
    for i, (start, end, *_) in enumerate((shot_before, shot_after)):
        graph.append(
            f"[{i}:v]fps=60,tpad=stop_mode=clone:stop_duration=120,trim=start={start}:end={end},"
            f"setpts=(PTS-STARTPTS)/{speed},crop={w}:{h}:{x}:{y},"
            f"scale={PANE_W}:{PANE_H}:force_original_aspect_ratio=decrease:flags=lanczos,"
            f"pad={PANE_W}:{PANE_H}:(ow-iw)/2:0:{background},"
            f"fps={FPS},tpad=stop_mode=clone:stop_duration=120,trim=duration={seconds}[side{i}]")

    def words(slot, value, weight, size, colour, left, top):
        file = folder / f"{name}-{slot}.txt"  # A file, so a caption needs no escaping.
        file.write_text(value)
        return f"drawtext=fontfile={font(weight)}:textfile={file}:expansion=none:x={left}:y={top}:fontsize={size}:fontcolor={colour}"

    right = 2 * MARGIN + PANE_W
    labels = [
        words("before", "Before", "SemiBold", 34, quiet, MARGIN, 26),
        words("after", "After", "SemiBold", 34, text, right, 26),
        words("caption", shot_after[3], "Medium", 36, text, "(w-tw)/2", HEADER + PANE_H + 34),
    ]
    graph.append(
        f"color={background}:s={WIDTH}x{HEIGHT}:r={FPS}:d={seconds}[page];[page][side0]overlay={MARGIN}:{HEADER}[half];"
        f"[half][side1]overlay={right}:{HEADER}:shortest=1,{','.join(labels)},format=yuv420p[out]")
    out = folder / f"{name}.mp4"
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-i", before, "-i", after, "-filter_complex", ";".join(graph),
                    "-map", "[out]", "-t", str(seconds), "-c:v", "libx264", "-crf", "21", out], check=True)
    return out


def main():
    before, after, out = (Path(p).resolve() for p in sys.argv[1:4])
    look = after.stem.rsplit("-", 1)[1]
    pairs = list(zip(scenes(before), scenes(after), strict=True))
    if not pairs:
        sys.exit(f"no scenes in {after.with_suffix('.log')}")
    with tempfile.TemporaryDirectory() as folder:
        folder = Path(folder)
        parts = [render(before, after, *pair, look, folder, f"{i:02d}") for i, pair in enumerate(pairs)]
        (folder / "list.txt").write_text("".join(f"file '{p}'\n" for p in parts))
        subprocess.run(["ffmpeg", "-v", "error", "-y", "-f", "concat", "-safe", "0", "-i", folder / "list.txt",
                        "-c", "copy", "-movflags", "+faststart", out], check=True)
    print(f"{out.name}: {len(parts)} scenes, {out.stat().st_size / 1e6:.1f} MB")


if __name__ == "__main__":
    main()
