"""Repack aapt2's base.apk into an installable APK.

aapt2 link produces an unsigned, unaligned APK with no native libs.
Android 30+ additionally demands `resources.arsc` be stored (not
deflated) and 4-byte aligned, which zipalign does not do for us --
so both the .so files and resources.arsc are written with
compress_type=STORED and let `zipalign -p -f 4` fix the padding.

usage: python pack.py <base.apk> <lib-root> <out.apk> <resources.arsc>
       lib-root layout: build/lib/<abi>/libtraktor_mix_player.so
"""
import os
import sys
import zipfile

base, lib_root, out, arsc_path = sys.argv[1:5]

STORED = {"resources.arsc"}
LIB_NAME = "libtraktor_mix_player.so"
DATE = (2026, 11, 28, 0, 0, 0)

abis = sorted(
    name
    for name in os.listdir(lib_root)
    if os.path.isfile(os.path.join(lib_root, name, LIB_NAME))
)
if not abis:
    sys.exit(f"no {LIB_NAME} under {lib_root}/<abi>/")

with zipfile.ZipFile(base) as src, zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as dst:
    for item in src.infolist():
        if item.filename in STORED:
            continue
        dst.writestr(item, src.read(item.filename))

    for abi in abis:
        with open(os.path.join(lib_root, abi, LIB_NAME), "rb") as fh:
            data = fh.read()
        info = zipfile.ZipInfo(f"lib/{abi}/{LIB_NAME}", date_time=DATE)
        info.compress_type = zipfile.ZIP_STORED
        info.external_attr = 0o644 << 16
        dst.writestr(info, data)

    with open(arsc_path, "rb") as fh:
        arsc = fh.read()
    info = zipfile.ZipInfo("resources.arsc", date_time=DATE)
    info.compress_type = zipfile.ZIP_STORED
    info.external_attr = 0o644 << 16
    dst.writestr(info, arsc)

print(f"ok {out} abis={','.join(abis)} arsc={len(arsc)}")
