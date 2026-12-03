#!/bin/bash
# Render the trimmed hero clips, with the card changing at the wardrobe cut.
# render.sh --plan prints the frame plan without reading media or encoding.
# render.sh <masters-dir> <out-dir> writes clips under out-dir/snap/ and the
# measurement report in out-dir. The still and avatar recipes are unchanged.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
COMP=$HERE/composite.mjs
PLAN=$(node - "$HERE/../../src/data/hero-clips.json" <<'JS'
const {fps, clips} = require(process.argv[2]);
console.log(fps);
for (const [name, {master, open, change}] of Object.entries(clips)) {
  console.log([name, master, open, change, change - open].join(" "));
}
JS
)
FPS=${PLAN%%$'\n'*}
ROWS=${PLAN#*$'\n'}
echo "fps=$FPS | clip master open change flip"
printf '%s\n' "$ROWS"
[[ ${1:-} != --plan ]] || exit 0
MASTERS=${1:?usage: render.sh <masters-dir> <out-dir>}
OUT=${2:?usage: render.sh <masters-dir> <out-dir>}
CRF_H264=${CRF_H264:-24}
CRF_VP9=${CRF_VP9:-36}
mkdir -p "$OUT/snap"

# Card gradients as effective sRGB stops, top-right colour then bottom-left colour. Dark is Figma
# 23015:145 composited exactly (#0c0e12 under 40% #85888e → #61656c); tokens.css rounds it to hex.
DARK="60.4 62.8 67.6 46 48.8 54"
LIGHT="217 224 232 170 182 197"
# The 420:479 card, cut from the full source width, 24px below the source top.
CROP="crop=1080:1232:0:24"
TAG="-color_primaries bt709 -color_trc bt709 -colorspace bt709"

# RGBA frames of the card crop → composite.mjs → RGB24. `libvpx-vp9` as the DECODER is load-bearing:
# ffmpeg's native vp9 decoder drops the alpha plane without a word.
composite() { # master-file gradient... (extra ffmpeg input options via $SEEK)
  local src=$1; shift
  local sync=()
  [[ -z ${TRIM:-} ]] || sync=(-fps_mode passthrough)
  ffmpeg -nostdin -v error ${SEEK:-} -c:v libvpx-vp9 -i "$src" -vf "${TRIM:-}$CROP,format=rgba" "${sync[@]}" -f rawvideo - \
    | node "$COMP" 1080 1232 "$@"
}
raw_in="-f rawvideo -pix_fmt rgb24 -s 1080x1232 -framerate $FPS -i -"
ssim() { ffmpeg -nostdin -v info -i "$1" -i "$2" -lavfi "[0:v][1:v]ssim" -f null - 2>&1 | /usr/bin/grep -o 'All:[0-9.]*' | tail -1 | cut -d: -f2; }
echo '{"fps":'"$FPS"',"clips":{' > "$OUT/report.json.tmp"
first=1
while read -r name master open change flip; do
  case $name in to-dark-*) origin=$LIGHT; target=$DARK ;; *) origin=$DARK; target=$LIGHT ;; esac
  ref="$OUT/$name.ref.mkv"
  mp4="$OUT/snap/$name.mp4"
  webm="$OUT/snap/$name.webm"
  TRIM="trim=start_frame=$open,setpts=PTS-STARTPTS," composite "$MASTERS/$master.alpha.webm" $origin $target "$flip" \
    | ffmpeg -nostdin -v error -y $raw_in \
        -vf "scale=840:958:flags=lanczos:out_color_matrix=bt709:out_range=tv,format=yuv420p" -an \
        -c:v libx264 -qp 0 -preset veryfast $TAG "$ref"
  ffmpeg -nostdin -v error -y -i "$ref" -an -c:v libx264 -profile:v high -pix_fmt yuv420p \
    -crf "$CRF_H264" -preset slow $TAG -movflags +faststart "$mp4"
  for pass in 1 2; do
    dest=/dev/null; fmt="-f null"; [ $pass -eq 2 ] && dest="$webm" && fmt=""
    ffmpeg -nostdin -v error -y -i "$ref" -an -c:v libvpx-vp9 -pix_fmt yuv420p -profile:v 0 \
      -crf "$CRF_VP9" -b:v 0 -row-mt 1 -deadline good -cpu-used 2 $TAG \
      -pass $pass -passlogfile "$OUT/$name.vp9" $fmt "$dest"
  done
  [ $first -eq 1 ] || echo ',' >> "$OUT/report.json.tmp"; first=0
  mp4_stats=$(node "$HERE/measure.mjs" "$mp4" "$FPS" "$flip" "$(ssim "$mp4" "$ref")")
  webm_stats=$(node "$HERE/measure.mjs" "$webm" "$FPS" "$flip" "$(ssim "$webm" "$ref")")
  printf '"%s":{"mp4":%s,"webm":%s}' "$name" "$mp4_stats" "$webm_stats" >> "$OUT/report.json.tmp"
done <<< "$ROWS"
echo '}}' >> "$OUT/report.json.tmp"
mv "$OUT/report.json.tmp" "$OUT/report.json"

# Stills straight from RGBA (no 4:2:0 round trip before WebP), then the /card crops of them.
for theme in dark light; do
  case $theme in dark) master=white-to-black-smile_1; G=$DARK ;; *) master=black-to-white-smile_1; G=$LIGHT ;; esac
  SEEK="-sseof -0.5" composite "$MASTERS/$master.alpha.webm" $G \
    | ffmpeg -nostdin -v error -y $raw_in -vf "scale=840:958:flags=lanczos" -update 1 "$OUT/still-$theme.png"
  ffmpeg -nostdin -v error -y -i "$OUT/still-$theme.png" -c:v libwebp -quality 82 -preset picture "$OUT/portrait-$theme.webp"
  ffmpeg -nostdin -v error -y -i "$OUT/still-$theme.png" -vf scale=420:479:flags=lanczos \
    -c:v libwebp -quality 82 -preset picture "$OUT/portrait-$theme-420.webp"
  ffmpeg -nostdin -v error -y -i "$OUT/still-$theme.png" -vf "crop=720:720:60:40,scale=384:384:flags=lanczos" \
    -c:v libwebp -quality 82 -preset picture "$OUT/avatar-$theme.webp"
done
echo "done — $OUT/report.json"
