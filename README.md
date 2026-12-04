# ShazamX 0.5.0

ShazamX restores song recognition, previews, and sharing in Shazam 5.5.1 on iOS 6 and Shazam 7.2.0 on iOS 7.

## Install

1. Install the Shazam version for your device.
2. Install or upgrade ShazamX from the [Cydia repo](https://mrnik12.github.io/repo/).
3. Open Shazam and tap the dial. Use **Settings → ShazamX** to turn the tweak on or off.

Recognition uses Render. You can tag songs offline. ShazamX retries queued recordings when Shazam is open and back online. Previews and sharing work from new matches and saved tags.

## Build

Follow the [0.5.0 build instructions](tweak/previews/README.md). The build compiles the preview and sharing module and reuses the recognition and offline-tagging binary from the public 0.4.1 package, as the shipped 0.5.0 DEB does.

## License

The ShazamX tweak source is available under the [MIT license](LICENSE). Install Shazam separately.
