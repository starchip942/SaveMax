#!/bin/bash
# After the tests: what's really in the simulator's Photos library, in the order Photos shows it, and which
# metadata the files still have. Usage: check_photos.sh <simulator id>
set -euo pipefail
media="$HOME/Library/Developer/CoreSimulator/Devices/$1/data/Media"
db="$media/PhotoData/Photos.sqlite"
echo "== Newest items in Photos, in order (date, saved, kind, size, seconds, file)"
sqlite3 "$db" "SELECT datetime(ZDATECREATED+978307200,'unixepoch'), datetime(ZADDEDDATE+978307200,'unixepoch'),
  CASE ZKIND WHEN 0 THEN 'photo' ELSE 'video' END, ZWIDTH||'x'||ZHEIGHT, round(ZDURATION,1), ZDIRECTORY||'/'||ZFILENAME
  FROM ZASSET ORDER BY ZDATECREATED DESC LIMIT 90;"
echo "== Saved, but not placed by the moment of saving (should be 0)"
sqlite3 "$db" "SELECT count(*) FROM ZASSET WHERE ZADDEDDATE > (SELECT max(ZADDEDDATE) FROM ZASSET) - 7200 AND abs(ZDATECREATED-ZADDEDDATE) > 30 AND ZDATECREATED > 0 AND ZADDEDDATE > strftime('%s','now')-978307200-7200;"
echo "== Metadata left in the files"
find "$media/DCIM" -type f -mmin -90 | sort | while read -r f; do
  echo "-- $(basename "$f")"
  case "$f" in
    *.MP4|*.mp4|*.MOV|*.mov)
      ffprobe -v error -show_entries stream=codec_name,width,height,r_frame_rate:format=duration:format_tags -of compact "$f" ;;
  esac
  exiftool -s -G1 -time:all -gps:all -Comment -Software -Artist -Description -Title -Copyright -Make -Model -Orientation -FileType -ImageSize \
    -XMP:all -IPTC:all --System:all "$f" || true
done
