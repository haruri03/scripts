#!/usr/bin/env python3
"""Send a YouTube video to an Android TV using ADB over network."""
import argparse
import re
import subprocess
import sys
from urllib.parse import parse_qs, urlparse

VIDEO_ID = re.compile(r"^[A-Za-z0-9_-]{11}$")
YOUTUBE_HOSTS = {"youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtu.be", "www.youtu.be", "youtube-nocookie.com", "www.youtube-nocookie.com"}

def extract_video_id(value):
    value = value.strip()
    if VIDEO_ID.fullmatch(value):
        return value
    parsed = urlparse(value if "://" in value else "https://" + value)
    host = (parsed.hostname or "").lower()
    if host not in YOUTUBE_HOSTS:
        raise ValueError("Not a recognized YouTube URL or 11-character video ID.")
    path = parsed.path.strip("/").split("/")
    if host.endswith("youtu.be"):
        candidate = path[0] if path else ""
    elif path and path[0] in ("shorts", "live", "embed", "v") and len(path) > 1:
        candidate = path[1]
    elif path and path[0] == "watch":
        candidate = parse_qs(parsed.query).get("v", [""])[0]
    else:
        candidate = ""
    if not VIDEO_ID.fullmatch(candidate):
        raise ValueError("Could not extract a valid YouTube video ID from the URL.")
    return candidate

def online_devices():
    result = subprocess.run(["adb", "devices"], capture_output=True, text=True, check=True)
    return [line.split()[0] for line in result.stdout.splitlines()[1:]
            if len(line.split()) >= 2 and line.split()[1] == "device"]

def main():
    parser = argparse.ArgumentParser(description="Open a YouTube video on an ADB-connected Android TV.")
    parser.add_argument("video", help="YouTube watch/shorts/live/youtu.be URL or video ID")
    parser.add_argument("-s", "--device", help="ADB device serial, e.g. 192.168.x.x:5555")
    parser.add_argument("--dry-run", action="store_true", help="Show action without launching YouTube")
    args = parser.parse_args()
    try:
        video_id = extract_video_id(args.video)
        devices = online_devices()
        if args.device:
            if args.device not in devices:
                raise RuntimeError(f"Device {args.device!r} is not online. Online: {', '.join(devices) or '(none)'}")
            serial = args.device
        elif len(devices) == 1:
            serial = devices[0]
        else:
            raise RuntimeError(f"Expected one online ADB device; found {len(devices)}. Use -s DEVICE.")
        url = f"https://www.youtube.com/watch?v={video_id}"
        command = ["adb", "-s", serial, "shell", "am", "start",
                   "-a", "android.intent.action.VIEW", "-d", url,
                   "-p", "com.google.android.youtube.tv"]
        print(f"Target: {serial}\nVideo:  {url}", flush=True)
        if args.dry_run:
            print("Dry run: no video launched.")
            return 0
        result = subprocess.run(command, check=False)
        if result.returncode:
            raise RuntimeError(f"ADB exited with status {result.returncode}.")
        print("Intent sent; video playback must be confirmed on the TV.")
        return 0
    except (ValueError, RuntimeError, FileNotFoundError, subprocess.CalledProcessError) as exc:
        print(f"switchtube: {exc}", file=sys.stderr)
        return 1

if __name__ == "__main__":
    sys.exit(main())
