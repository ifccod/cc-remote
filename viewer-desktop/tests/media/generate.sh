#!/bin/bash
# 生成回环测试用的 30 帧图案：左上角方块的亮度为 40+帧号×6，其余区域每 5 帧换一次颜色，右半边带纹理。
set -euo pipefail
cd "$(dirname "$0")"
src="color=c=black:s=640x360:r=30:d=1,format=yuv420p,geq=lum='if(lt(X,64)*lt(Y,64),40+N*6,if(gt(X,320),60+mod(X*7+Y*13+X*Y,64),60+mod(floor(N/5),6)*25))':cb='110+mod(floor(N/5),3)*15':cr='146-mod(floor(N/5),3)*15'"
color="-color_primaries bt709 -color_trc bt709 -colorspace bt709 -color_range tv"
ffmpeg -v error -y -f lavfi -i "$src" -frames:v 30 $color -c:v libx264 -profile:v high -preset medium -tune zerolatency -crf 24 -x264-params aud=1:keyint=30:scenecut=0:repeat-headers=1:sliced-threads=0 -f h264 pattern.h264
ffmpeg -v error -y -f lavfi -i "$src" -frames:v 30 $color -c:v libx265 -preset medium -tune zerolatency -crf 24 -x265-params log-level=error:aud=1:keyint=30:scenecut=0:repeat-headers=1:bframes=0 -f hevc pattern.h265
