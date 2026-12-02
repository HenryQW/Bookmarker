#!/usr/bin/env python3
"""Write a one-item Sparkle appcast from sign_update output and release notes."""
import datetime
import email.utils
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

if len(sys.argv) != 6:
    sys.exit("usage: appcast.py <version> <short version> <url> <sign_update output> <notes>")
version, short_version, url, signed, notes = sys.argv[1:]
match = re.fullmatch(r'\s*sparkle:edSignature="([A-Za-z0-9+/=]+)"\s+length="([0-9]+)"\s*', signed)
if not match:
    sys.exit("invalid sign_update output")
ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", ns)
rss = ET.Element("rss", version="2.0")
channel = ET.SubElement(rss, "channel")
ET.SubElement(channel, "title").text = "Bookmarker"
item = ET.SubElement(channel, "item")
ET.SubElement(item, "title").text = f"Bookmarker {short_version}"
ET.SubElement(item, "pubDate").text = email.utils.format_datetime(datetime.datetime.now(datetime.timezone.utc))
ET.SubElement(item, f"{{{ns}}}version").text = version
ET.SubElement(item, f"{{{ns}}}shortVersionString").text = short_version
ET.SubElement(item, f"{{{ns}}}hardwareRequirements").text = "arm64"
ET.SubElement(item, f"{{{ns}}}minimumSystemVersion").text = "13.0"
ET.SubElement(item, "description", {f"{{{ns}}}format": "markdown"}).text = Path(notes).read_text()
ET.SubElement(item, "enclosure", {"url": url, f"{{{ns}}}edSignature": match[1], "length": match[2], "type": "application/octet-stream"})
ET.ElementTree(rss).write(sys.stdout.buffer, encoding="utf-8", xml_declaration=True)
