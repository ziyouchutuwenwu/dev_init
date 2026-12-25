# ipconf

## 步骤

### 依赖

```bash
cargo install cargo-zigbuild

rustup target add aarch64-unknown-linux-musl
rustup target add x86_64-pc-windows-gnu
```

### 编译

```bash
./build.sh
./build.sh aarch64
./build.sh linux
./build.sh win
```
