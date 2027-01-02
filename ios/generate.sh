#!/bin/bash
# Makes SaveMax.xcodeproj with a pinned XcodeGen, which is quicker than Homebrew. Run it from ios/.
set -euo pipefail
sum=a2e905fb68446e9bb4008cdfe2e13e3f176d0cbcca828b71770f8e53fca91b73
dir="$(mktemp -d)"
curl -fsSL -o "$dir/x.zip" https://github.com/yonaskolb/XcodeGen/releases/download/2.44.1/xcodegen.zip
echo "$sum  $dir/x.zip" | shasum -a 256 -c -
unzip -q "$dir/x.zip" -d "$dir"
"$dir/xcodegen/bin/xcodegen" generate
