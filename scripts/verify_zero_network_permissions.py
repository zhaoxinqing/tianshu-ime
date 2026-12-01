#!/usr/bin/env python3
"""Verify Android source or merged manifests without an Android SDK."""

import argparse
from pathlib import Path
import sys
import xml.etree.ElementTree as ET


ANDROID_NAME = '{http://schemas.android.com/apk/res/android}name'
TOOLS_NODE = '{http://schemas.android.com/tools}node'
NETWORK = {'android.permission.INTERNET', 'android.permission.ACCESS_NETWORK_STATE'}
PERMISSION_TAGS = {'uses-permission', 'uses-permission-sdk-23', 'uses-permission-sdk-m'}


def verify(path, merged):
    root = ET.parse(path).getroot()
    if root.tag != 'manifest':
        raise ValueError(f'{path}: expected a manifest root')
    for element in root.iter():
        if element.tag not in PERMISSION_TAGS:
            continue
        name = element.get(ANDROID_NAME)
        if name in NETWORK and (merged or element.get(TOOLS_NODE) != 'remove'):
            raise ValueError(f'{path}: {element.tag} declares {name}')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('root', nargs='?', type=Path, default=Path('platforms/android'))
    parser.add_argument('--merged', action='store_true')
    args = parser.parse_args()
    if args.root.is_file():
        manifests = [args.root]
    else:
        manifests = sorted(args.root.rglob('AndroidManifest.xml'))
    if not manifests:
        parser.error(f'no manifests found under {args.root}')
    try:
        for path in manifests:
            verify(path, args.merged)
    except (ET.ParseError, OSError, ValueError) as error:
        sys.exit(str(error))
    print(f'Zero network permissions verified across {len(manifests)} manifests')


if __name__ == '__main__':
    main()
