#!/bin/bash

# Make preview.gif, the animated preview on the plugin's marketplace page,
# from preview.png and the README screenshots.
#
#   scripts/preview-gif.sh
#
# The marketplace plays preview.gif on the plugin's page and keeps preview.png
# under its Screenshot tab. It shrinks an animated preview to fit 960x960, so
# the GIF is made smaller than that and is shown pixel for pixel.
# All the pictures are taken at the same scale, so the panel is the same size
# in every frame.
# Needs ImageMagick 7.

set -euo pipefail
cd "$(dirname "$0")/.."

background="#16141a"
margin=32
fade_frames=3   # frames to fade a panel out, and as many to fade the next in
fade_delay=4    # hundredths of a second per fading frame

# file, scale, time on screen (hundredths of a second)
frames=(
  "preview.png                    100% 400"
  "screenshots/battery-saver.png  100% 300"
  "screenshots/power-plan.png     100% 350"
  "screenshots/plan-dropdown.png  100% 300"
  "screenshots/battery-rules.png  100% 350"
)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

width=0
height=0
for i in "${!frames[@]}"; do
  read -r file scale _ <<<"${frames[$i]}"
  magick "$file" -filter Lanczos -resize "$scale" "$work/panel$i.png"
  read -r w h < <(magick identify -format '%w %h\n' "$work/panel$i.png")
  (( w > width )) && width=$w
  (( h > height )) && height=$h
done
width=$((width + 2 * margin))
height=$((height + 2 * margin))

magick -size "${width}x${height}" "xc:$background" "$work/blank.png"
for i in "${!frames[@]}"; do
  magick "$work/blank.png" "$work/panel$i.png" -gravity center -composite \
    -alpha off "$work/frame$i.png"
done

sequence=()
count=${#frames[@]}
for i in "${!frames[@]}"; do
  read -r _ _ hold <<<"${frames[$i]}"
  next=$(( (i + 1) % count ))
  # Fade through the background: two panels crossfading mix their text.
  magick "$work/frame$i.png" "$work/blank.png" -morph "$fade_frames" -delete 0,-1 "$work/out$i-%02d.png"
  magick "$work/blank.png" "$work/frame$next.png" -morph "$fade_frames" -delete 0,-1 "$work/in$i-%02d.png"
  sequence+=(-delay "$hold" "$work/frame$i.png"
    -delay "$fade_delay" "$work"/out"$i"-*.png "$work/blank.png" "$work"/in"$i"-*.png)
done

magick -dispose none "${sequence[@]}" -loop 0 -dither None -layers Optimize preview.gif
echo "preview.gif: ${width}x${height}, $(magick identify preview.gif | wc -l) frames, $(du -h preview.gif | cut -f1)"
