#!/usr/bin/env bash
# used only for building Lean itself
root=$(dirname $0)
ldflags=(-fuse-ld=lld -flto=thin "-L$root/lib/lean"  -fuse-ld=lld /usr/lib/x86_64-linux-gnu/libgmp.so -L/usr/lib/x86_64-linux-gnu -luv -lpthread -ldl -lrt -lm /usr/lib/x86_64-linux-gnu/libssl.so /usr/lib/x86_64-linux-gnu/libcrypto.so -Wl,--gc-sections -lm -ldl -pthread)
for arg in "$@"; do
    # ccache doesn't like linker flags being passed here
    [[ "$arg" = "-c" ]] && ldflags=()
    [[ "$arg" = "-v" ]] && v=1
done
cmd=(${LEAN_CC:-/scratch/rs/lean4/build/sysroot-cc/clang-21} "-I$root/include"  -fstack-clash-protection -ffp-contract=off -fdata-sections -ffunction-sections -fPIC -fvisibility=hidden -fprofile-use=/scratch/rs/lean4/build/pgo/lean.profdata -mllvm -static-func-full-module-prefix=false -flto=thin "$@" "${ldflags[@]}" -Wno-unused-command-line-argument)
cmd=$(printf '%q ' "${cmd[@]}" | sed "s!ROOT!$root!g")
[[ $v == 1 ]] && echo $cmd
eval $cmd
