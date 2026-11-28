#!/bin/bash
# 아카콘 팩을 Emoticons/<팩 이름>/ 으로 추가한다.
#
# 1. 브라우저에서 아카콘 페이지(arca.live/e/<번호>)를 열고, 개발자 도구 콘솔에서 실행:
#      copy([...document.querySelectorAll('.emoticons-wrapper .emoticon')].map(e => new URL(e.getAttribute('src') || e.dataset.src, location.href).href).join('\n'))
#    → 파일 주소 목록이 클립보드에 복사됨. 주소의 서명 토큰이 만료되기 전에 바로 2번.
#    (arca.live는 Cloudflare 때문에 curl로 페이지를 직접 못 읽음. 주소 목록만 브라우저에서 가져옴)
# 2. ./scripts/add-arcacon.sh "<팩 이름>" [주소목록.txt]   # 파일을 안 주면 클립보드에서 읽음
# 3. ./build.sh
#
# 움짤(mp4)은 GIF로 바꾼다. mp4는 붙여 넣으면 동영상으로 올라가고 이모티콘 탭에도 안 뜬다.
# 전부 받고 변환한 뒤에만 폴더를 만든다. 중간에 실패하면 Emoticons/에는 아무것도 안 남는다.
set -euo pipefail
cd "$(dirname "$0")/.."

name="${1:?사용법: $0 \"<팩 이름>\" [주소목록.txt]}"
case "$name" in */*|.*) echo "팩 이름에 / 나 맨 앞 . 은 쓸 수 없습니다."; exit 1 ;; esac
dest="Emoticons/$name"
[ ! -e "$dest" ] || { echo "이미 있습니다: $dest (덮어쓰지 않음)"; exit 1; }
command -v ffmpeg >/dev/null || { echo "ffmpeg가 필요합니다: brew install ffmpeg"; exit 1; }

if [ -n "${2:-}" ]; then list=$(cat "$2"); else list=$(pbpaste); fi
urls=$(printf '%s\n' "$list" | grep -E '^(https?|file)://' || true)
[ -n "$urls" ] || { echo "주소 목록이 비었습니다. 1번부터 하세요."; exit 1; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/out"

i=0
while IFS= read -r u; do
  i=$((i + 1))
  n=$(printf %03d "$i")
  path="${u%%\?*}"
  ext=$(printf '%s' "${path##*.}" | tr '[:upper:]' '[:lower:]')
  curl -fsS -A "Mozilla/5.0" -e "https://arca.live/" -o "$tmp/$n.$ext" "$u" \
    || { echo "받기 실패: ${n}번째 ($n.$ext)"; exit 1; }
  case "$ext" in
    mp4|webm)
      ffmpeg -v error -i "$tmp/$n.$ext" \
        -vf "split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=4" \
        -loop 0 "$tmp/out/$n.gif" ;;
    *) mv "$tmp/$n.$ext" "$tmp/out/" ;;
  esac
done <<< "$urls"

mkdir -p Emoticons
mv "$tmp/out" "$dest"
[ -n "${2:-}" ] || pbcopy < /dev/null # 토큰 붙은 주소를 클립보드에 남기지 않음
echo "${i}개 추가 → $dest  (다음: ./build.sh)"
