[![BloodPkg](https://bloodpkg.org/badge/fayazara/bloodstream.svg)](https://bloodpkg.org/pkg/fayazara/bloodstream/)

<p align="center"><img src="assets/icon.png" width="180" alt="A glossy red mouse pointer, dripping"></p>
<h1 align="center">Bloodstream</h1>

See and control your Mac from any browser on your home network. No account, no cloud, nothing to install on
the other device. Written in [Blood](https://github.com/anomalyco/blood), with an Objective-C layer for the
macOS parts.

- Hardware H.264 at up to 60 fps, usually under 10 Mbit/s
- Reconnects by itself when Wi-Fi drops, without reloading the page
- Mouse, keyboard, trackpad, touch gestures and copy-paste of text

It is new and has been used on one Mac so far. No sound, no file transfer, one viewer at a time.

## Install

Needs an Apple silicon Mac with macOS 15 or later. Download the zip from
[Releases](../../releases), unzip it, and run this in the unzipped folder:

    ./install.sh

It prints the address and your access code. Then turn Bloodstream on in System Settings, Privacy & Security,
under both **Screen Recording** and **Accessibility**.

The app is signed with a Developer ID and notarized by Apple. To build it yourself instead, install Blood 0.0.28,
clone this repository and run `scripts/install.sh`.

    bloodstream code        show the access code
    bloodstream new-code    replace it

`bloodstream` is `~/Applications/Bloodstream.app/Contents/MacOS/bloodstream`. The log is
`~/Library/Logs/Bloodstream.log`, and `uninstall.sh` removes everything.

On a phone: tap to click, hold to right-click, hold and move to drag, swipe to scroll, pinch to zoom.

## How it stays connected

- The screen goes out as H.264 from the Mac's hardware encoder and is played through Media Source, which
  works on a plain http page. A browser that cannot play it gets JPEG tiles of what changed instead.
- A frame is made only when there is room for it, so a slow link gets newer frames, not a queue. The bit
  rate follows how long frames take to arrive. A still picture is sent a few more times to sharpen it.
- The page starts a second connection if the first is slow, treats 4.5 s of silence as a dead link, and
  reconnects without reloading. The last picture stays up meanwhile.
- The newest viewer always gets in, so a dead session cannot block a live one.
- Capture keeps running for 60 s after a viewer leaves, and is restarted if it hangs or stops.
- Held keys and buttons are released when a viewer goes away.

## Security

Only addresses on the Mac's own networks are accepted. Login is a one-time HMAC challenge, so the code is
never sent, and wrong codes slow down the address that sent them. **The session itself is plain HTTP**:
someone already on your Wi-Fi with the right tools could watch it. Use it at home, not on shared networks,
and do not forward its port to the internet.

## Files

`native/bloodstream.m` capture, video and JPEG encoding, input, clipboard · `server.blood` event loop · `web.blood` HTTP and
WebSocket · `auth.blood` login · `rate.blood` quality control · `web/index.html` the page

The icon is ray-marched by `assets/icon-source.html`; open it in a browser.

Before finishing a change: `blood test && blood check && blood lint`.

`BLOODSTREAM_NOTARY=<notarytool keychain profile> scripts/release.sh` makes the notarized zip. It needs a
Developer ID Application certificate.

## License

MIT
