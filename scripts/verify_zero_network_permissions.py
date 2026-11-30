#!/usr/bin/env python3
import pathlib, sys
root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "platforms/android")
bad=[]
for path in root.rglob("AndroidManifest.xml"):
    text=path.read_text(encoding="utf-8")
    if "android.permission.INTERNET" in text and 'tools:node="remove"' not in text: bad.append(str(path)+": INTERNET")
    if "android.permission.ACCESS_NETWORK_STATE" in text and 'tools:node="remove"' not in text: bad.append(str(path)+": ACCESS_NETWORK_STATE")
if bad: raise SystemExit("network permissions found: " + ", ".join(bad))
print("zero-network manifest guard passed")
