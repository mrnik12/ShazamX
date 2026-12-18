## ShazamX

ShazamX restores song recognition, previews, and sharing in older versions of Shazam. You can tag songs offline and let ShazamX retry them when you reopen the app with an internet connection.

Shazam Versions:
5.1.1	 on iOS 5+, 5.5.1 on iOS 6+, 7.2.0	on iOS 6+ (flat design), and iPad in the native fullscreen layout

## Install

1. Install the Shazam version for your device.
2. Install or upgrade ShazamX from the [Cydia repo](https://mrnik12.github.io/repo/) or install latest deb from [latest release](https://github.com/mrnik12/ShazamX/releases/latest).
3. Open Shazam and tap the dial. Use **Settings → ShazamX** to turn the tweak on or off.

## Build

The [0.6.0 tweak source](tweak/compat) builds recognition, offline tagging, previews, and sharing into one ARMv7 dylib. Install Theos with the iPhoneOS 6.1 SDK and use the original 0.5.0 DEB as the packaging base.

```sh
bash tweak/build.sh /path/to/ShazamX_0.5.0_iphoneos-arm.deb
```

The script verifies the base package checksum and writes `ShazamX_0.6.0_iphoneos-arm.deb` to the current directory.

## License

The ShazamX tweak source is available under the [MIT license](LICENSE). Install Shazam separately.
