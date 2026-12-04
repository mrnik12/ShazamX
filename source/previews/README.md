# ShazamX 0.5.0

`Previews.xm` adds song previews, sharing, and Render-only recognition configuration for Shazam 5.5.1 and 7.2.0. The Cydia release compiles this module and uses the existing recognition and offline-tagging binary from the published ShazamX 0.4.1 DEB. The older source under `tweak` is a historical snapshot.

Build with Theos, an armv7-capable clang toolchain, the iOS 6.1 SDK, `dpkg-deb`, curl, and Python 3. Set `THEOS` if Theos is installed outside `/opt/theos`. The script downloads and verifies the public 0.4.1 base package. Run from the repository root.

```sh
bash source/previews/build.sh /tmp/ShazamX_0.5.0_iphoneos-arm.deb
```

Use a separate output path to keep the published DEB and Cydia index checksums intact. Build timestamps and toolchain details can change the archive checksum.
