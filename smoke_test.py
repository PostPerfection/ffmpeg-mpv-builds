import ctypes
import sys
from pathlib import Path

EXPECTED_FFMPEG_LICENCE = "LGPL version 2.1 or later"
FORBIDDEN_FFMPEG_FLAGS = ["--enable-gpl", "--enable-nonfree", "--enable-version3"]
LIBRARY_PATTERNS = {
    "linux": ("lib/libavcodec.so.[0-9][0-9]", "lib/libavutil.so.[0-9][0-9]"),
    "darwin": ("lib/libavcodec.[0-9][0-9].dylib", "lib/libavutil.[0-9][0-9].dylib"),
    "win32": ("bin/avcodec-[0-9][0-9].dll", "bin/avutil-[0-9][0-9].dll"),
}


def find_one(archive, pattern):
    matches = list(archive.glob(pattern))
    if len(matches) != 1:
        raise SystemExit(f"smoke test: expected one {pattern} in {archive}, found {matches}")
    return matches[0]


def check_ffmpeg(path):
    avcodec = ctypes.CDLL(str(path))
    avcodec.avcodec_license.restype = ctypes.c_char_p
    avcodec.avcodec_configuration.restype = ctypes.c_char_p
    licence = avcodec.avcodec_license().decode()
    configuration = avcodec.avcodec_configuration().decode()
    print(f"avcodec_license(): {licence}")
    print(f"avcodec_configuration(): {configuration}")
    assert licence == EXPECTED_FFMPEG_LICENCE, licence
    present = [flag for flag in FORBIDDEN_FFMPEG_FLAGS if flag in configuration.split()]
    assert not present, f"forbidden FFmpeg flags {present}"


def ffmpeg_version(path):
    avutil = ctypes.CDLL(str(path))
    avutil.av_version_info.restype = ctypes.c_char_p
    return avutil.av_version_info().decode()


def main():
    archive, expected_version = Path(sys.argv[1]).resolve(), sys.argv[2]
    avcodec_pattern, avutil_pattern = LIBRARY_PATTERNS[sys.platform]
    avcodec_path = find_one(archive, avcodec_pattern)
    avutil_path = find_one(archive, avutil_pattern)
    print(f"libavcodec: {avcodec_path}")
    print(f"libavutil: {avutil_path}")
    check_ffmpeg(avcodec_path)
    version = ffmpeg_version(avutil_path)
    print(f"av_version_info(): {version}")
    assert version == expected_version, version
    print("smoke test: passed")


main()
