#!/usr/bin/env python3
"""Turns a still and its video (an iPhone Live Photo: HEIC or JPEG plus MOV) into one Android motion photo,
the kind the Xiaomi gallery and the 小红书 Android app treat as 实况: a JPEG with an H.264 MP4 appended, marked
in XMP with Motion Photo 1.0 laid out exactly as the Android camera writes it.

usage: python3 -I motion-photo.py <still.jpg|.heic> <video.mov|.mp4> <out.jpg> [--still-us N]
  --still-us  when the still was taken, in microseconds from the start of the video
              (default: the middle, which is where an iPhone puts it)

Needs ffmpeg and ffprobe (Homebrew). HDR video is turned into SDR by macOS's avconvert first.
Location and other metadata in the video are dropped; the still's EXIF is kept as it is.
"""
import json, os, shutil, struct, subprocess, sys, tempfile

BREW = "/opt/homebrew/bin"
FFMPEG = shutil.which("ffmpeg", path=BREW + os.pathsep + os.environ.get("PATH", "")) or "ffmpeg"
FFPROBE = shutil.which("ffprobe", path=BREW + os.pathsep + os.environ.get("PATH", "")) or "ffprobe"
XMP_NS = b"http://ns.adobe.com/xap/1.0/\x00"


def run(*cmd):
    subprocess.run(cmd, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)


def probe(path):
    out = subprocess.run([FFPROBE, "-v", "error", "-print_format", "json", "-show_format", "-show_streams", path],
                         check=True, capture_output=True).stdout
    return json.loads(out)


def still_jpeg(src, tmp):
    with open(src, "rb") as f:
        if f.read(2) == b"\xff\xd8":
            return src
    out = os.path.join(tmp, "still.jpg")
    run("/usr/bin/sips", "-s", "format", "jpeg", "-s", "formatOptions", "92", src, "--out", out)
    return out


def video_mp4(src, tmp):
    """H.264 + AAC, upright, SDR, no metadata, moov first."""
    info = probe(src)
    v = next(s for s in info["streams"] if s.get("codec_type") == "video")
    if v.get("color_transfer") in ("arib-std-b67", "smpte2084"):
        sdr = os.path.join(tmp, "sdr.mp4")
        run("/usr/bin/avconvert", "--source", src, "--output", sdr, "--preset", "Preset1920x1080", "--replace")
        src = sdr
    out = os.path.join(tmp, "motion.mp4")
    run(FFMPEG, "-y", "-v", "error", "-i", src, "-map", "0:v:0", "-map", "0:a:0?", "-map_metadata", "-1",
        "-c:v", "libx264", "-preset", "medium", "-crf", "20", "-pix_fmt", "yuv420p",
        "-c:a", "aac", "-b:a", "128k", "-movflags", "+faststart", out)
    return out, float(probe(out)["format"]["duration"])


def xmp(video_len, still_us):
    return f"""<x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="PubFlow">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about=""
    xmlns:GCamera="http://ns.google.com/photos/1.0/camera/"
    xmlns:Container="http://ns.google.com/photos/1.0/container/"
    xmlns:Item="http://ns.google.com/photos/1.0/container/item/"
    GCamera:MotionPhoto="1"
    GCamera:MotionPhotoVersion="1"
    GCamera:MotionPhotoPresentationTimestampUs="{still_us}">
   <Container:Directory>
    <rdf:Seq>
     <rdf:li rdf:parseType="Resource">
      <Container:Item Item:Mime="image/jpeg" Item:Semantic="Primary"/>
     </rdf:li>
     <rdf:li rdf:parseType="Resource">
      <Container:Item Item:Mime="video/mp4" Item:Semantic="MotionPhoto" Item:Length="{video_len}" Item:Padding="0"/>
     </rdf:li>
    </rdf:Seq>
   </Container:Directory>
  </rdf:Description>
 </rdf:RDF>
</x:xmpmeta>""".encode()


def with_xmp(jpeg, packet):
    """The JPEG with any XMP segment replaced by ours, placed after the APP0/APP1 (EXIF) header segments."""
    assert jpeg[:2] == b"\xff\xd8", "not a JPEG"
    i, head, rest = 2, [], None
    while i + 4 <= len(jpeg) and jpeg[i] == 0xFF:
        marker = jpeg[i + 1]
        if marker in (0xD8, 0x01) or 0xD0 <= marker <= 0xD7:
            i += 2
            continue
        size = struct.unpack(">H", jpeg[i + 2:i + 4])[0]
        seg = jpeg[i:i + 2 + size]
        if marker == 0xE1 and seg[4:4 + len(XMP_NS)] == XMP_NS:
            i += 2 + size  # drop the old XMP
            continue
        if marker in (0xE0, 0xE1):
            head.append(seg)
            i += 2 + size
            continue
        rest = jpeg[i:]
        break
    assert rest is not None, "no image data after the header segments"
    body = XMP_NS + packet
    assert len(body) + 2 < 65536, "XMP too large for one segment"
    ours = b"\xff\xe1" + struct.pack(">H", len(body) + 2) + body
    return b"\xff\xd8" + b"".join(head) + ours + rest


def end_of_image(jpeg):
    """Bytes up to and including EOI, found by walking the markers (FF D9 also turns up inside an appended
    video, so searching for it is not enough). Anything after it, such as an old motion video, is dropped."""
    n, i = len(jpeg), 2
    while i + 1 < n:
        if jpeg[i] != 0xFF:
            raise ValueError("broken JPEG marker at %d" % i)
        m = jpeg[i + 1]
        if m == 0xFF:  # fill byte
            i += 1
            continue
        if m == 0xD9:
            return jpeg[:i + 2]
        if m == 0x01 or 0xD0 <= m <= 0xD7:
            i += 2
            continue
        i += 2 + struct.unpack(">H", jpeg[i + 2:i + 4])[0]
        if m == 0xDA:  # entropy-coded data runs to the next marker that is not stuffing or a restart
            while True:
                j = jpeg.find(b"\xff", i)
                if j < 0 or j + 1 >= n:
                    raise ValueError("no end-of-image marker")
                if jpeg[j + 1] in (0x00, 0xFF) or 0xD0 <= jpeg[j + 1] <= 0xD7:
                    i = j + 1
                    continue
                i = j
                break
    raise ValueError("no end-of-image marker")


def main(argv):
    if len(argv) < 3:
        sys.exit(__doc__)
    still, video, out = argv[:3]
    still_us = None
    if "--still-us" in argv:
        still_us = int(argv[argv.index("--still-us") + 1])
    with tempfile.TemporaryDirectory() as tmp:
        jpeg = end_of_image(open(still_jpeg(still, tmp), "rb").read())
        mp4_path, seconds = video_mp4(video, tmp)
        mp4 = open(mp4_path, "rb").read()
    if still_us is None:
        still_us = int(seconds * 1e6 / 2)
    data = with_xmp(jpeg, xmp(len(mp4), still_us)) + mp4
    with open(out + ".part", "wb") as f:
        f.write(data)
    os.replace(out + ".part", out)
    print(json.dumps({"out": out, "bytes": len(data), "video_bytes": len(mp4), "seconds": round(seconds, 2),
                      "still_us": still_us}))


if __name__ == "__main__":
    main(sys.argv[1:])
