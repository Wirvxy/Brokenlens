# Brokenlens

A free camera app for iPhones with a broken main (1×) lens. It skips the damaged camera
and drives the working ones directly, so the camera never goes black or gets stuck.

## Native iOS app (`ios/`)

Swift + AVFoundation (Apple's own camera stack), laid out like Apple's iOS 26 Camera with
Liquid Glass controls (frosted glass on iOS 17-18).

- Modes: **Time-lapse, Slo-mo, Cinematic, Video, Photo, Portrait, Pano** (swipe on the
  viewfinder or the mode strip, or tap a mode)
- .5× / 1× / 3× zoom buttons with smooth animated zoom between lenses, pinch zoom up to 15×.
  When iOS hides the main lens, 1×–3× are made by the Ultra Wide in its full-sensor mode
- Flash Auto / On / Off, video light, HEVC photos
- Video: HD or 4K, 24 / 30 / 60 fps, HDR (HLG), standard or enhanced stabilization, sound,
  still photos while filming
- Slo-mo 120 / 240 fps, Time-lapse (15× faster), Pano (stitched while you move the phone)
- Portrait and Cinematic blur the background behind people (Vision person segmentation;
  Cinematic adds the blur right after you stop filming)
- Aspect ratio 4:3 / 1:1 / 16:9, exposure ±2, self-timer 3 s / 10 s, grid
- Tap to focus, long-press for AE/AF lock, volume buttons as shutter (iOS 17.2+)
- Lens Lab (in Settings): tests every lens and mode and remembers what works

Not possible in third-party apps: Night mode, Photographic Styles, Apple's depth-based
Portrait/Cinematic (they need the main lens) and seamless lens switching.

### Install

Every push to `ios/` builds an unsigned `BrokenLens.ipa` with GitHub Actions and attaches it
to a release. Install it with [SideStore](https://sidestore.io) (or AltStore). Requires iOS 17.

## Web version

The original PWA (`index.html`) still works in Safari and can be added to the Home Screen.
