#!/bin/bash
# Verify a standalone Swift client can link without the private C headers.
set -euo pipefail
cd "$(dirname "$0")/.."
bundle="$PWD/dist/ARM64Interpreter.xcframework"
if [[ ! -d "$bundle" ]]; then
    echo 'Build the XCFramework with ./scripts/build-xcframework.sh first.' >&2
    exit 1
fi
scratch=$(mktemp -d "${TMPDIR:-/tmp}/pinecone64.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
cd "$scratch"
cat > main.swift <<'SWIFT'
import ARM64Interpreter

let cpu = try Interpreter(memorySize: 4096)
try cpu.load([0xd280_0520, 0x9100_0400, 0xd440_0000])
let result = try cpu.run(maxInstructions: 100)
precondition(result.steps == 3 && result.reason == .halted && cpu.state[register: 0] == 42)
print(result.steps, result.reason, cpu.state[register: 0])

let machine = try ARM64Machine(coreCount: 2, memorySize: 4096)
try machine.load([0x9100_0400, 0xd440_0000])
let results = try machine.run(maxInstructionsPerCore: 4)
let secondary = try machine.state(for: 1)
precondition(results.map(\.steps) == [2, 2] && secondary.x[0] == 1)
print("Multicore client passed")
SWIFT

build_client() {
    local sdk=$1 target=$2 frameworks="$bundle/$3"
    echo "Linking $target"
    xcrun --sdk "$sdk" swiftc -sdk "$(xcrun --sdk "$sdk" --show-sdk-path)" \
        -target "$target" -F "$frameworks" -framework ARM64Interpreter \
        -Xlinker -rpath -Xlinker "$frameworks" main.swift -o "$target"
}
build_client iphoneos arm64-apple-ios17.0 ios-arm64
for arch in arm64 x86_64; do
    build_client iphonesimulator "$arch-apple-ios17.0-simulator" ios-arm64_x86_64-simulator
    build_client macosx "$arch-apple-macosx13.0" macos-arm64_x86_64
done
"./$(uname -m)-apple-macosx13.0"
