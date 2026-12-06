# Minimal Standalone Native Plugins (C & Zig)

Self-contained examples implementing Zpi's experimental native tool ABI v1 (`include/zpi_plugin.h`, `include/zpi_plugin_runtime.h`). Neither example depends on Zpi's internal Zig source tree.

## Build & Run — C

```sh
cd c
make
zpi --native-plugin ./libzpi-native-hello.dylib -p "Call native_hello with name Ada"
# On Linux, use ./libzpi-native-hello.so
```

## Build & Run — Zig (0.17.0)

```sh
cd zig
zig build
zpi --native-plugin ./zig-out/lib/libzpi-native-zig-hello.dylib -p "Call native_zig_hello with name Ada"
# On Linux, use ./zig-out/lib/libzpi-native-zig-hello.so
```

See [`docs/spec/native-plugin-abi.md`](../../docs/spec/native-plugin-abi.md) and [`docs/spec/native-plugin-runtime.md`](../../docs/spec/native-plugin-runtime.md) for ownership, polling, cancellation, and stability boundaries.
