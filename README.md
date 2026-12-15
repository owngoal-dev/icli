# icli

On-device iOS 15+ / tvOS 15+ CLI and Swift Package (`Package.swift`). Run `icli --help` for commands.

```sh
make all && make tvos
for s in scripts/test-*.sh; do "./$s"; done
./scripts/check-packages.sh
```

See [Package.swift](Package.swift), [docs/entitlements.md](docs/entitlements.md), [docs/releases/1.1.0.md](docs/releases/1.1.0.md), [LICENSE](LICENSE), and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
