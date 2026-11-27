#!/bin/bash
# Host tests for the iOS-only C helpers: release build, then ThreadSanitizer.
set -e
cd "$(dirname "$0")/.."
O=${TMPDIR:-/tmp}/gxmp-test; mkdir -p "$O"
F="-std=c11 -O2 -Wall -Wextra -Werror -Igravix_rtc/Sources/gxns/include"
clang $F tests/test_gx_music_post.c gravix_rtc/Sources/gxns/gx_music_post.c -lm -lpthread -o "$O/t"
"$O/t"
clang $F -fsanitize=thread -g tests/test_gx_music_post.c gravix_rtc/Sources/gxns/gx_music_post.c -lm -lpthread -o "$O/ts"
"$O/ts"
