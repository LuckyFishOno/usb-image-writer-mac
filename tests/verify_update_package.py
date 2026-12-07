#!/usr/bin/env python3
"""Verify a generated Sparkle feed/ZIP using only the app's public key.

Run from the project root after `bash package.sh`; no Keychain access is needed.
"""
import argparse
import pathlib
import plistlib
import re
import subprocess
import tempfile
import urllib.parse
import xml.etree.ElementTree as ET
import zipfile


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=pathlib.Path, default=pathlib.Path('USB Image Writer.app'))
    parser.add_argument('--archive', type=pathlib.Path, default=pathlib.Path('dist/USB-Image-Writer-for-Mac-1.1.zip'))
    parser.add_argument('--feed', type=pathlib.Path, default=pathlib.Path('dist/appcast.xml'))
    args = parser.parse_args()
    info = plistlib.loads((args.app / 'Contents/Info.plist').read_bytes())
    public_key = info['SUPublicEDKey']
    namespace = {'sparkle': 'http://www.andymatuschak.org/xml-namespaces/sparkle'}
    feed = args.feed.read_bytes()
    items = ET.fromstring(feed).findall('./channel/item')
    item = next(i for i in items if i.findtext('sparkle:version', namespaces=namespace) == info['CFBundleVersion'])
    require(item.findtext('sparkle:shortVersionString', namespaces=namespace) == info['CFBundleShortVersionString'], 'Release version does not match the app.')
    enclosure = item.find('enclosure')
    require(enclosure is not None, 'Update enclosure missing.')
    require(int(enclosure.attrib['length']) == args.archive.stat().st_size, 'Archive length does not match the feed.')
    url = urllib.parse.urlsplit(enclosure.attrib['url'])
    require(url.scheme == 'https', 'Update download requires HTTPS.')
    require(pathlib.PurePosixPath(urllib.parse.unquote(url.path)).name == args.archive.name, 'Download URL names a different archive.')
    signature = enclosure.attrib['{' + namespace['sparkle'] + '}edSignature']
    with zipfile.ZipFile(args.archive) as archive:
        root = args.app.name + '/'
        require(all(name.startswith(root) for name in archive.namelist()), 'ZIP contains items outside the app.')
        bundled_info = plistlib.loads(archive.read(root + 'Contents/Info.plist'))
        require(bundled_info == info, 'The ZIP metadata differs from the app being packaged.')
        framework = root + 'Contents/Frameworks/Sparkle.framework/'
        require(framework + 'Versions/B/Sparkle' in archive.namelist(), 'Sparkle framework missing from ZIP.')
        require((archive.getinfo(framework + 'Versions/Current').external_attr >> 16) & 0o170000 == 0o120000, 'Sparkle framework symlink missing from ZIP.')
        require(root + 'Contents/Resources/LICENSE.sparkle' in archive.namelist(), 'Sparkle license missing from ZIP.')

    footer = re.search(rb'<!-- sparkle-signatures:\s+edSignature: (\S+)\s+length: (\d+)\s+-->\s*$', feed)
    require(footer is not None, 'Signed feed footer missing.')
    length = int(footer.group(2))
    require(length == footer.start(), 'Feed signature length is inconsistent.')
    verifier = pathlib.Path(__file__).resolve().parents[1] / 'tools/verify-update.swift'

    def verify(path, value, expected=True, key=public_key):
        result = subprocess.run(['/usr/bin/xcrun', 'swift', str(verifier), key, str(path), value], capture_output=True, text=True)
        require((result.returncode == 0) == expected, f"Unexpected verification result for {path.name}: {result.stdout}{result.stderr}")

    verify(args.archive, signature)
    with tempfile.TemporaryDirectory(prefix='verify-sparkle-') as folder:
        payload = pathlib.Path(folder) / 'feed-payload'
        payload.write_bytes(feed[:length])
        verify(payload, footer.group(1).decode())
        payload.write_bytes(bytes([feed[0] ^ 1]) + feed[1:length])
        verify(payload, footer.group(1).decode(), expected=False)
        damaged_archive = pathlib.Path(folder) / 'damaged.zip'
        data = bytearray(args.archive.read_bytes())
        data[-1] ^= 1
        damaged_archive.write_bytes(data)
        verify(damaged_archive, signature, expected=False)
        verify(args.archive, signature, expected=False, key='AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=')
    print('PASS: feed/archive signatures, bundled version/key/framework, HTTPS URL/length, tampered feed/archive and wrong key rejected')


if __name__ == '__main__':
    main()
