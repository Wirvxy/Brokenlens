# Brokenlens

A free camera app for iPhones with a broken main (1×) lens. It skips the damaged camera
and drives the working ones directly, so the camera never goes black or gets stuck.

## Native iOS app (`ios/`)

Swift + AVFoundation (Apple's own camera stack), laid out like Apple's Camera.

- **Photo** and **Video** modes (swipe on the viewfinder or tap the mode name)
- .5× / 1× / 3× zoom buttons and pinch zoom up to 15×. When iOS hides the main lens,
  1×–3× are made by the Ultra Wide in its full-sensor mode so they stay sharp
- Flash Auto / On / Off, video light, HEVC photos
- Video: HD or 4K, 24 / 30 / 60 fps, HDR (HLG), stabilization, sound, still photos while filming
- Aspect ratio 4:3 / 1:1 / 16:9, exposure ±2, self-timer 3 s / 10 s, grid
- Tap to focus, long-press for AE/AF lock, volume buttons as shutter (iOS 17.2+)
- Lens Lab (in Settings): tests every lens and mode and remembers what works

Not possible in third-party apps: Night mode, Photographic Styles, Apple's Portrait
and Cinematic modes, and seamless lens switching (Apple keeps that for its own app).

### Install

Every push to `ios/` builds an unsigned `BrokenLens.ipa` with GitHub Actions and attaches it
to a release. Install it with [SideStore](https://sidestore.io) (or AltStore). Requires iOS 17.

## Web version

The original PWA (`index.html`) still works in Safari and can be added to the Home Screen.
