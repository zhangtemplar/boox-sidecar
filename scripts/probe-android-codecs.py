#!/usr/bin/env python3
"""Read Android hardware properties and published codec XML through authorized ADB.

Does not install an app, capture content, or change tablet settings. XML limits
are firmware declarations; MediaCodecInfo and an actual decode are still needed
to verify native-resolution hardware support.
"""
import argparse
import json
import re
import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET


def run(adb, arguments):
    result = subprocess.run([adb, *arguments], capture_output=True, text=True, timeout=15)
    if result.returncode:
        raise RuntimeError(result.stderr.strip() or "ADB command failed.")
    return result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--serial", help="Select one already authorized device.")
    args = parser.parse_args()
    adb = shutil.which("adb")
    if not adb:
        raise RuntimeError("adb is not on PATH.")
    devices = [line.split()[0] for line in run(adb, ["devices"]).splitlines()
               if len(line.split()) >= 2 and line.split()[1] == "device"]
    if args.serial:
        if args.serial not in devices:
            raise RuntimeError("The selected device is not connected and authorized.")
        serial = args.serial
    elif len(devices) == 1:
        serial = devices[0]
    else:
        raise RuntimeError("Connect one authorized tablet, or select it with --serial.")

    prefix = ["-s", serial, "shell"]
    property_names = (
        "ro.product.manufacturer", "ro.product.model", "ro.soc.manufacturer",
        "ro.soc.model", "ro.board.platform", "ro.hardware",
        "ro.build.version.release", "ro.build.version.sdk", "ro.build.display.id",
    )
    properties = {name: run(adb, [*prefix, "getprop", name]).strip() for name in property_names}
    # Fixed, narrow firmware directories; no filesystem traversal or device mutation.
    command = "ls -1 /vendor/etc/media_codecs*.xml /odm/etc/media_codecs*.xml " \
              "/system/etc/media_codecs*.xml /product/etc/media_codecs*.xml " \
              "/system_ext/etc/media_codecs*.xml 2>/dev/null"
    listing = subprocess.run([adb, *prefix, command], capture_output=True, text=True, timeout=15)
    paths = sorted(set(line.strip() for line in listing.stdout.splitlines()
                       if re.fullmatch(r"/(?:vendor|odm|system|product|system_ext)/etc/[\w.-]+\.xml", line.strip())))
    codecs = []
    unreadable = []
    for path in paths:
        try:
            text = run(adb, [*prefix, "cat", path])
            if len(text) > 1_000_000:
                raise RuntimeError("Codec XML exceeds the probe size limit.")
            root = ET.fromstring(text)
            for codec in root.findall(".//Decoders/MediaCodec"):
                types = codec.findall("Type") or [codec]
                for kind in types:
                    mime = kind.get("name") if kind.tag == "Type" else codec.get("type")
                    if mime not in {"video/avc", "video/hevc", "video/av01", "video/x-vnd.on2.vp9"}:
                        continue
                    codecs.append({
                        "name": codec.get("name"), "mime": mime, "source": path,
                        "attributes": dict(codec.attrib),
                        "limits": [dict(limit.attrib) for limit in kind.findall("Limit")],
                        "features": [dict(feature.attrib) for feature in kind.findall("Feature")],
                    })
        except (RuntimeError, ET.ParseError) as error:
            unreadable.append({"path": path, "error": str(error)})
    print(json.dumps({
        "properties": properties, "decoder_declarations": codecs,
        "codec_xml_files": paths, "unreadable_files": unreadable,
        "runtime_validation_required": True,
        "note": "XML declarations do not prove hardware execution, native size/rate support, or low-latency behavior. "
                "Verify MediaCodecInfo.isHardwareAccelerated(), VideoCapabilities.areSizeAndRateSupported(), "
                "and actual decoding at 3200x2400 and 2400x3200.",
    }, indent=2))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, OSError, subprocess.SubprocessError) as error:
        print("Codec probe failed: " + str(error), file=sys.stderr)
        sys.exit(1)
