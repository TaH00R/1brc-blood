#!/bin/sh
# Builds every version into build/. Usage: ./build.sh [LANGUAGE...]
# Compilers that are not installed system-wide are expected in toolchains/ (see MEASUREMENTS.md).
set -e
cd "$(dirname "$0")"
root=$PWD out=$PWD/build tools=$PWD/toolchains
mkdir -p "$out"

script() { # NAME COMMAND: a launcher, for languages that do not produce an executable
    printf '#!/bin/sh\n%s "$@"\n' "$2" > "$out/bloodline_$1"
    chmod +x "$out/bloodline_$1"
}

build() {
    case $1 in
    blood) (cd blood && ~/.blood/bin/blood build bloodline.main --release -o "$out/bloodline_blood") ;;
    c) clang -O3 -march=x86-64-v3 -pthread c/main.c -o "$out/bloodline_c" ;;
    cpp) clang++ -std=c++23 -O3 -march=x86-64-v3 -Wno-ignored-attributes -pthread cpp/main.cpp -o "$out/bloodline_cpp" ;;
    rust) rustc --edition 2024 -O -C target-cpu=x86-64-v3 rust/main.rs -o "$out/bloodline_rust" ;;
    zig) "$tools/zig/zig" build-exe zig/main.zig -O ReleaseFast -mcpu x86_64_v3 -fstrip --cache-dir "$out/zig-cache" \
        --global-cache-dir "$out/zig-global" -femit-bin="$out/bloodline_zig" ;;
    d) "$tools/ldc/bin/ldc2" -O3 -release -mcpu=x86-64-v3 d/main.d -od="$out/d-obj" -of="$out/bloodline_d" ;;
    odin) "$tools/odin/odin" build odin -o:speed -microarch:x86-64-v3 -out:"$out/bloodline_odin" ;;
    swift) LD_LIBRARY_PATH="$tools/lib" "$tools/swift/usr/bin/swiftc" -O -wmo -parse-as-library -swift-version 6 \
        -I swift/Intrinsics -Xcc -march=haswell swift/Bloodline.swift -o "$out/bloodline_swift" ;;
    go) (cd go && GOEXPERIMENT=simd GOAMD64=v3 go build -o "$out/bloodline_go" .) ;;
    csharp)
        export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 DOTNET_GENERATE_ASPNET_CERTIFICATE=false
        export DOTNET_CLI_HOME="$tools/dotnet-home" NUGET_PACKAGES="$tools/nuget"
        "$tools/dotnet/dotnet" publish csharp -c Release -r linux-x64 -v quiet -p:BaseIntermediateOutputPath="$out/cs-obj/" \
            -p:BaseOutputPath="$out/cs-bin/" -o "$out/cs"
        ln -sf cs/bloodline "$out/bloodline_csharp" ;;
    java)
        "$tools/jdk/bin/javac" -Xlint:-incubating --add-modules jdk.incubator.vector -d "$out/java" java/Bloodline.java
        script java "exec '$tools/jdk/bin/java' -XX:+UseSerialGC -Xms256m -XX:-UsePerfData --add-modules jdk.incubator.vector -cp '$out/java' Bloodline" ;;
    julia)
        script julia "export OPENBLAS_NUM_THREADS=1 JULIA_LOAD_PATH=@:@stdlib JULIA_DEPOT_PATH='$tools/julia-depot:'
exec '$tools/julia/bin/julia' --startup-file=no --project='$root/julia' -C haswell -O3 -t auto --gcthreads=1 -m Bloodline"
        "$out/bloodline_julia" /dev/null > /dev/null ;; # compiles and caches the package
    javascript) script javascript "exec node '$root/javascript/main.mjs'" ;;
    python) script python "exec python3 '$root/python/main.py'" ;;
    *) echo "unknown language: $1" >&2; exit 1 ;;
    esac
}

[ $# -gt 0 ] || set -- blood c cpp rust zig d odin swift go csharp java julia javascript python
for language; do build "$language"; done
