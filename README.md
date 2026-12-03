<p align="center"><b>🛡️ Kaser VPN</b></p>

<p align="center">
تطبيق VPN عائلي بسيط وآمن — زر واحد ويتصل. بدون إعلانات، بدون تتبع، بدون حسابات.
</p>

<p align="center">
A simple, private family VPN app — one tap to connect. No ads, no analytics, no accounts.
</p>

## About

Kaser VPN is a fork of the excellent [Hiddify app](https://github.com/hiddify/hiddify-app), built on [sing-box](https://github.com/SagerNet/sing-box). It supports VLESS, VMess, Trojan, Shadowsocks, Hysteria2, TUIC, WireGuard, SSH, AnyTLS and every common subscription format, with automatic server testing and best-server selection.

Releases (Android split APKs and Windows) are published from this repository's GitHub Actions.

## Changes from upstream

- Rebranded to Kaser VPN: name, package id (`com.kaser.vpn`), icons, splash and green-on-dark theme.
- Telemetry endpoints removed from branding constants (upstream already ships analytics disabled unless a Sentry DSN secret is configured).
- Added `panel/`: a tiny Cloudflare Worker + KV subscription panel (Arabic admin page) for handing out per-user subscription links. Self-hosted; nothing in the app talks to it unless you paste your own subscription link.
- Added `.github/workflows/kaser-release.yml`: unsigned Windows packaging + signed Android release (signing secrets live in GitHub repo secrets only).

## License

GPLv3 with the upstream additional terms — see [LICENSE.md](LICENSE.md). This fork satisfies those terms: it is a real fork released through GitHub Actions, credits Hiddify prominently here, does not use the Hiddify name or branding, and is non-commercial.
