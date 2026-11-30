#!/bin/sh
# Builds the Rust DSP core for iPhone and the Apple Silicon simulator and
# packages it as Frameworks/MaxAudioDSP.xcframework.
#
# Run this once after cloning, and again whenever anything under dsp/ changes.
# One-time setup: rustup target add aarch64-apple-ios aarch64-apple-ios-sim
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CRATE="$ROOT/dsp"
OUT="$ROOT/Frameworks/MaxAudioDSP.xcframework"
LIB="libmaxaudio_dsp.a"

# Match the app's deployment target so the linker does not warn about
# object files built for a different OS version.
export IPHONEOS_DEPLOYMENT_TARGET=27.0

cd "$CRATE"
cargo build --release --target aarch64-apple-ios
cargo build --release --target aarch64-apple-ios-sim

rm -rf "$OUT"
mkdir -p "$ROOT/Frameworks"
xcodebuild -create-xcframework \
    -library "$CRATE/target/aarch64-apple-ios/release/$LIB" -headers "$CRATE/include" \
    -library "$CRATE/target/aarch64-apple-ios-sim/release/$LIB" -headers "$CRATE/include" \
    -output "$OUT"

echo "Built $OUT"
