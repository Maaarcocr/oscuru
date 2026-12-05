#!/bin/sh
# The masters, from the rendered frames (build/frames, 16-bit PNG) and the mix (build/audio/mix.wav):
#
#   build/Oscuru-30-ProRes422HQ.mov   1920x1080 23.976p, ProRes 422 HQ 10-bit, BT.709, PCM 24-bit 48 kHz
#   build/Oscuru-30.mp4               the same in H.264 (High, 4:2:0) and AAC, at high quality, for the web
#   build/Oscuru-30-review.mp4        a lighter H.264 (about 15 Mbit/s), to pass around for review
#
# The sound is brought to -24 LKFS integrated with true peaks under -2 dBTP (ATSC A/85): measured,
# gained, limited, and measured again.
set -e
cd "$(dirname "$0")/.."
B=build

measure() {  # integrated loudness (LUFS) and true peak (dBTP) of a WAV
  ffmpeg -hide_banner -nostats -i "$1" -af ebur128=peak=true -f null - 2>&1 |
    awk '/Integrated loudness/{f=1} f&&/I:/{i=$2} /True peak/{p=1} p&&/Peak:/{t=$2} END{print i, t}'
}

set -- $(measure $B/audio/mix.wav)
gain=$(awk -v i="$1" 'BEGIN{printf "%.2f", -24 - i}')
echo "mix: $1 LUFS, $2 dBTP; gain $gain dB"
ffmpeg -hide_banner -loglevel error -y -i $B/audio/mix.wav \
  -af "volume=${gain}dB,alimiter=limit=0.70:attack=1:release=60:level=disabled" -c:a pcm_s24le -ar 48000 $B/audio/master.wav
set -- $(measure $B/audio/master.wav)
trim=$(awk -v i="$1" 'BEGIN{printf "%.2f", -24 - i}')
ffmpeg -hide_banner -loglevel error -y -i $B/audio/master.wav -af "volume=${trim}dB" -c:a pcm_s24le -ar 48000 $B/audio/master-24.wav
mv $B/audio/master-24.wav $B/audio/master.wav
set -- $(measure $B/audio/master.wav)
echo "master: $1 LUFS, $2 dBTP"

ffmpeg -hide_banner -loglevel error -stats -y -framerate 24000/1001 -i $B/frames/%03d.png -i $B/audio/master.wav \
  -vf "scale=out_color_matrix=bt709:out_range=tv:flags=accurate_rnd+full_chroma_int,format=yuv422p10le" \
  -c:v prores_ks -profile:v 3 -vendor apl0 -bits_per_mb 8000 \
  -color_primaries bt709 -color_trc bt709 -colorspace bt709 -color_range tv \
  -c:a pcm_s24le -ar 48000 -shortest -metadata title="Oscuru :30" $B/Oscuru-30-ProRes422HQ.mov

ffmpeg -hide_banner -loglevel error -stats -y -framerate 24000/1001 -i $B/frames/%03d.png -i $B/audio/master.wav \
  -vf "scale=out_color_matrix=bt709:out_range=tv:flags=accurate_rnd+full_chroma_int,format=yuv420p" \
  -c:v libx264 -preset slow -crf 14 -profile:v high -level 4.1 -tune film \
  -x264-params "colorprim=bt709:transfer=bt709:colormatrix=bt709:range=tv" \
  -c:a aac -b:a 320k -ar 48000 -shortest -movflags +faststart -metadata title="Oscuru :30" $B/Oscuru-30.mp4

ffmpeg -hide_banner -loglevel error -stats -y -i $B/Oscuru-30.mp4 \
  -c:v libx264 -preset slow -crf 20 -maxrate 16M -bufsize 32M -profile:v high -level 4.1 -tune film \
  -x264-params "colorprim=bt709:transfer=bt709:colormatrix=bt709:range=tv" \
  -c:a copy -movflags +faststart -metadata title="Oscuru :30" $B/Oscuru-30-review.mp4

ls -l $B/Oscuru-30-ProRes422HQ.mov $B/Oscuru-30.mp4 $B/Oscuru-30-review.mp4
