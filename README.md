# Brokenlens

A free camera app for iPhones with a broken main (1×) lens. It skips the damaged camera
and drives the working ones directly, so the camera never goes black or gets stuck.

## Native iOS app (`ios/`)

Swift + AVFoundation (Apple's own camera stack), laid out like Apple's iOS 26 Camera with
Liquid Glass controls (frosted glass on iOS 17-18).

- **Photo** and **Video** (swipe the viewfinder or the mode switch)
- .5× / 1× / 3× zoom with smooth animated zoom between lenses, pinch zoom up to 15×.
  When iOS hides the main lens, 1×–3× are made by the Ultra Wide in its full-sensor mode
- Controls card (⋯): flash, Live Photo, aspect 4:3 / 1:1 / 16:9, timer, exposure, grid,
  photo quality (Maximum / Balanced / Fastest), format (HEIF / JPEG / Apple ProRAW)
- Fast shutter: zero shutter lag, responsive capture, prepared captures, "Prioritize Faster Shooting"
- Sharper Zoom: at 1×–3× (made by the Ultra Wide) a quick burst is lined up and merged into one
  cleaner, sharper photo; moving things are kept from the first frame so they don't ghost
- Auto Macro: at 3×, when you're too close for the telephoto, the Ultra Wide takes over (flower button
  to turn it off)
- QuickTake: hold the shutter in Photo mode to film, slide right to lock, slide left for a burst
- Lens Correction for the Ultra Wide's edges
- Video: HD or 4K and 24 / 30 / 60 fps as two separate one-tap buttons, HDR (HLG),
  standard or enhanced stabilization, sound,
  still photos while filming
- Location on photos and videos, like Apple's Camera (Settings → Save Location)
- Level: a line in the middle of the picture that turns yellow when the phone is straight
- QR codes: point at one and a yellow button opens the link (or copies the text / Wi-Fi password)
- Built-in viewer laid out like iOS 26's: tap the thumbnail to see your photos and videos without
  leaving the app. Filmstrip, swipe, pinch/double-tap zoom, play, share, favorite, delete,
  Live Photos (LIVE badge, touch and hold to play),
  ⓘ panel like Photos (swipe up: date with Adjust, file name, device and format, lens, size,
  ISO · mm · ev · ƒ · shutter, map, add or change the location), edit (Adjust: exposure, highlights, shadows, contrast,
  brightness, saturation, warmth, tint, sharpness, vignette, auto · Filters: Vivid, Dramatic (warm/cool),
  Mono, Silvertone, Noir with strength · Crop: straighten, auto-straighten, rotate, flip, aspect presets;
  saved as a Photos edit you can revert) and a ⋯ menu (copy, duplicate, hide, add to album, adjust date & time).
  The camera stays live behind it, and the photos on each side are loaded in advance
- Heat guard: when the phone gets hot, 60 fps drops to 30 so the picture stays smooth
- Tap to focus like Apple's Camera: a yellow square with a sun; slide up or down to make the
  picture brighter or darker (real sensor exposure). Long-press for AE/AF lock,
  volume buttons as shutter (iOS 17.2+)
- Lens Lab (in Settings): tests every lens and mode and remembers what works

Not possible in third-party apps: Night mode, Photographic Styles and seamless lens switching.

### Install

Every push to `ios/` builds an unsigned `BrokenLens.ipa` with GitHub Actions and attaches it
to a release. Install it with [SideStore](https://sidestore.io) (or AltStore). Requires iOS 17.

## Web version

The original PWA (`index.html`) still works in Safari and can be added to the Home Screen.
