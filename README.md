# Hybrid PQ OpenVPN Installer

An interactive Bash installer and management tool for a dual-stack OpenVPN Community Edition server on Debian and Ubuntu. It prefers the distro-provided OpenSSL when it belongs to an upstream-supported LTS series and supports `X25519MLKEM768`; otherwise it builds the latest OpenSSL LTS release. It uses the distro OpenVPN package when that binary meets the hybrid-PQ checks, with a source build against the selected OpenSSL as a fail-closed fallback.

> **Security scope:** This is hybrid post-quantum **key exchange**, not fully post-quantum authentication. The TLS group combines X25519 with ML-KEM-768 and the configuration disallows other TLS groups, but the CA and client/server certificates use RSA-3072 with SHA-384. Certificate signatures remain classical.

## Contents

- [Highlights](#highlights)
- [Security configuration](#security-configuration)
- [Requirements](#requirements)
- [Install](#install)
- [DNS providers](#dns-providers)
- [Client profiles and full-tunnel routing](#client-profiles-and-full-tunnel-routing)
- [Management menus](#management-menus)
- [Files and services](#files-and-services)
- [Operational and security notes](#operational-and-security-notes)
- [Troubleshooting](#troubleshooting)
- [License](#license)

## Highlights

- Uses distro-provided OpenSSL when it is in an upstream-supported LTS series and exposes `X25519MLKEM768`; otherwise builds the latest upstream OpenSSL LTS release.
- Prefers the distro OpenVPN package when it uses the selected system OpenSSL and accepts the hybrid TLS-group directive; otherwise builds OpenVPN Community Edition from source against the selected OpenSSL.
- Verifies the downloaded OpenSSL and OpenVPN source release assets against their published SHA-256 digests.
- Fails closed if OpenVPN/OpenSSL do not expose `X25519MLKEM768`; no classical TLS-group fallback is configured.
- Requires both a client certificate and a matching username/password.
- Creates a `default` client during initial setup.
- Provides client add, revoke, password reset, listing, and profile re-export actions.
- Creates dual-stack profiles with IPv4 and IPv6 full-tunnel routes and a selectable IPv4/IPv6 DNS resolver pair.
- Configures IPv4 and IPv6 forwarding/NAT, including separate WAN interfaces for each address family.
- Provides server update, restart, status, live-log, and uninstall actions.
- Uses colored terminal styling when available; set `NO_COLOR` to disable it.

## Security configuration

| Area | Configuration |
|---|---|
| TLS minimum | TLS 1.3 |
| Allowed TLS group | `X25519MLKEM768` only |
| TLS 1.3 cipher suite | `TLS_AES_256_GCM_SHA384` |
| VPN data cipher | `AES-256-GCM` |
| Client key authentication | Required RSA-3072 certificates; CRL revocation |
| User authentication | Required username/password; username must match the certificate common name |
| Password verifier | Per-user random salt and PBKDF2-HMAC-SHA-512 with 600,000 iterations |
| Control-channel protection | Per-client `tls-crypt-v2` key |

### Build selection and fallbacks

The installer selects OpenSSL first, then OpenVPN:

1. **OpenSSL:** Keep the distro-provided OpenSSL only if its version belongs to an upstream-supported LTS series and it exposes `X25519MLKEM768`. Otherwise, download and compile the latest upstream OpenSSL LTS release, verifying its published SHA-256 digest. If the selected OpenSSL does not expose the hybrid group, installation stops; no classical TLS-group fallback is used.
2. **OpenVPN:** If the selected OpenSSL is the distro library, install the current `openvpn` package candidate from the configured apt repositories first. Use that binary only if it reports the OpenSSL backend, dynamically links to the same `libssl` and `libcrypto` as the selected system OpenSSL, and accepts a test configuration with `tls-groups X25519MLKEM768`.
3. **OpenVPN source fallback:** If the repo package is unavailable or fails any check, compile the latest OpenVPN Community Edition release against the selected OpenSSL and verify its linkage and `tls-groups` option parsing. If a custom OpenSSL was built in step 1, skip the distro OpenVPN binary and compile OpenVPN from source against that custom library. Source download integrity is verified using the release's published SHA-256 digest; if the source build fails its checks, installation stops.

The package checks confirm the selected OpenSSL exposes the hybrid group and that OpenVPN uses that library and accepts the directive. They do **not** perform a client-server TLS handshake during candidate selection. OpenVPN's `--show-groups` output lists built-in EC curves only, so it is not used as a hybrid-group capability test. On later runs, the manager rechecks the selected binary, its OpenSSL linkage, directive parsing, and the server's TLS settings.

## Requirements

- A supported Debian or Ubuntu system with `apt-get`.
- Git installed to clone the repository (`sudo apt install git` if needed).
- Root access, or a user able to run the script with `sudo`.
- Internet access to install packages and download upstream source releases.
- IPv4 **and IPv6** default routes on the server. The installer refuses a new installation without both.
- `ip6tables` with IPv6 NAT/MASQUERADE support.
- An internet-reachable public IPv4 address or DNS name for clients. For clients that should connect over either address family, use a DNS name with reachable A and AAAA records.
- Endpoint validation may use `ipify.org` over outbound HTTPS to identify the server's public address when it is not assigned directly to a local interface. In that case, `curl` or Python 3 must already be available. This check assumes the outbound public address matches the inbound VPN endpoint, so asymmetric NAT may cause a valid endpoint to fail validation; the installer explains the failure and asks whether to proceed anyway.
- Permission to allow the chosen OpenVPN UDP port (default `1194`) through the host and cloud/network firewalls.

The installer detects the default IPv4 and IPv6 egress interfaces and asks you to confirm them; it supports different interfaces for each family. A default route is necessary but does not prove that the provider or upstream network permits end-to-end IPv6 traffic.

## Install

Clone the repository, enter its directory, make the script executable, and run it. Install Git first if it is not already available:

```bash
git clone https://github.com/rold64/post-quantum-openvpn.git
cd post-quantum-openvpn
chmod +x pq-openvpn.sh
sudo ./pq-openvpn.sh
```

The installer:

1. Collects the public endpoint, UDP port, DNS provider, IPv4/IPv6 WAN interfaces, and initial `default` client password. It checks that the endpoint resolves to an address detected on the server; if validation fails, it clearly asks whether to proceed anyway.
2. Displays a configuration summary and asks for final confirmation before changing the system.
3. Installs build and runtime prerequisites using `apt`.
4. Selects OpenSSL: reuse the distro package only if it belongs to a supported LTS series and exposes `X25519MLKEM768`; otherwise build the latest OpenSSL LTS release from source and verify its digest.
5. Selects OpenVPN: try the apt repository candidate when using distro OpenSSL and verify its backend, library linkage, and `tls-groups` directive parsing. If it is unavailable or fails a check—or if OpenSSL was built separately—build OpenVPN from source against the selected OpenSSL and verify its digest and linkage. See [Build selection and fallbacks](#build-selection-and-fallbacks) for the complete decision flow and check scope.
6. Creates the certificate authority, server identity, authentication helper, firewall rules, and systemd services.
7. Writes the default client's profile under `~/openvpn-client-profiles`, displays a successful-installation message with the profiles folder, and exits. Re-run the script to open the CONTROL PANEL.

The script is interactive; it does not offer a non-interactive configuration mode.

## DNS providers

During setup, select one resolver pair. The selected IPv4 and IPv6 addresses are saved and embedded in generated profiles. The menu includes:

| Option | Resolver | IPv4 | IPv6 |
|---:|---|---|---|
| 1 | Cloudflare | `1.1.1.1` | `2606:4700:4700::1111` |
| 2 | Google Public DNS | `8.8.8.8` | `2001:4860:4860::8888` |
| 3 | Quad9 Secure (malware blocking) | `9.9.9.9` | `2620:fe::fe` |
| 4 | AdGuard DNS (ads and trackers) | `94.140.14.14` | `2a10:50c0::ad1:ff` |
| 5 | AdGuard Family | `94.140.14.15` | `2a10:50c0::bad1:ff` |
| 6 | CleanBrowsing Security | `185.228.168.9` | `2a0d:2a00:1::2` |
| 7 | CleanBrowsing Adult | `185.228.168.10` | `2a0d:2a00:1::1` |
| 8 | CleanBrowsing Family | `185.228.168.168` | `2a0d:2a00:1::` |
| 9 | OpenDNS | `208.67.222.222` | `2620:119:35::35` |
| 10 | OpenDNS FamilyShield | `208.67.222.123` | `2620:119:35::123` |
| 11 | Custom | Enter an IPv4 resolver address | Enter an IPv6 resolver address |

The default selection is Cloudflare. Filtering behavior is controlled by the selected provider. The profile uses standard DNS resolver addresses; it does not configure DNS-over-HTTPS or DNS-over-TLS.

Provider references:

- [Cloudflare 1.1.1.1](https://developers.cloudflare.com/1.1.1.1/ip-addresses/)
- [Google Public DNS](https://developers.google.com/speed/public-dns/docs/using)
- [Quad9 service addresses](https://quad9.net/service/service-addresses-and-features/)
- [AdGuard DNS providers and addresses](https://adguard-dns.io/kb/general/dns-providers/)
- [CleanBrowsing filters](https://cleanbrowsing.org/filters/)
- [OpenDNS setup guide](https://www.opendns.com/setupguide/)

## Client profiles and full-tunnel routing

Each generated `.ovpn` profile:

- Routes IPv4 and IPv6 traffic through the VPN using `redirect-gateway def1 ipv6`.
- Includes the selected IPv4 and IPv6 DNS resolver addresses.
- Embeds the CA certificate, client certificate, private key, and client-specific `tls-crypt-v2` key.
- Supplies the username; the OpenVPN client prompts for the password when connecting.
- Requires a client application/build that supports TLS 1.3, `X25519MLKEM768`, and `tls-crypt-v2`.

The VPN uses `10.8.0.0/24` for IPv4 and `fd42:42:42:42::/64` for its private IPv6 tunnel subnet. The server configures forwarding and NAT for both families. IPv6 router advertisements are allowed on the selected IPv6 WAN interface so enabling forwarding does not inadvertently prevent an RA-provided default route from working.

A client on an IPv4-only **network** can still connect over IPv4; if its operating system supports IPv6, IPv6 traffic is routed through the VPN as well. If IPv6 is disabled or unsupported on the client device, it cannot send IPv6 traffic through any tunnel; IPv4 routing remains configured.

DNS behavior depends on the client application and operating system honoring OpenVPN's DNS options. The full-tunnel routes send traffic to the configured resolvers through the VPN, but this script does not install an OS-independent client DNS kill switch. Windows clients receive the optional `block-outside-dns` setting; other platforms may require their OpenVPN app, NetworkManager, or system resolver integration to apply DNS settings.

## Management menus

After a successful installation, the script exits and tells you to run it again to open the **CONTROL PANEL**. On a later run, if it detects the managed hybrid-PQ installation, it opens the management menus instead of reinstalling.

### Client management

- **Create a client:** asks for a client name/username and a password of at least 14 characters, then creates the certificate and profile.
- **Revoke and remove a client:** revokes the certificate, regenerates the CRL, removes the password entry, and deletes the exported profile and client private keys. The revoked certificate remains in the PKI.
- **Reset a client password:** replaces the password verifier.
- **List clients:** displays registered usernames.
- **Re-export a client profile:** regenerates the profile with the current saved server and DNS settings.

Client names must be 1–32 letters, digits, dots, underscores, or hyphens, and must start with a letter or digit.

### Server control

- Update OpenVPN Community Edition.
- Update Debian/Ubuntu packages, OpenSSL, and OpenVPN.
- Restart the VPN service.
- View service status and the current connection status file.
- Follow live service logs.
- Uninstall the managed server.

Uninstall retains exported client profiles by default. A separate confirmation (`REMOVE`) removes the server PKI, password database, and any source-built OpenVPN binary; it leaves a distro-provided OpenVPN package installed. It removes a custom OpenSSL build only when one was compiled by the installer. It does not uninstall distro OpenSSL or other prerequisite Debian/Ubuntu packages.

## Files and services

| Purpose | Location |
|---|---|
| Installer and manager | `pq-openvpn.sh` |
| Client profiles | `~/openvpn-client-profiles/*.ovpn` (home of the user invoking `sudo`) |
| OpenVPN server config and PKI | `/etc/openvpn/server/` |
| Saved endpoint, DNS, and interface settings | `/etc/openvpn/server/manager.env` |
| Client password hashes | `/var/lib/openvpn-pq/users.json` |
| Authentication helper | `/usr/local/libexec/openvpn-pq-auth` |
| Firewall helper | `/usr/local/sbin/openvpn-pq-firewall` |
| Selected OpenSSL mode and version | `/opt/pq-openvpn/openssl.mode` |
| Selected OpenVPN mode and version | `/opt/pq-openvpn/openvpn.mode` |
| Managed build metadata and optional custom OpenSSL | `/opt/pq-openvpn/` |
| OpenVPN service | `openvpn-pq-server.service` |
| Firewall service | `openvpn-pq-firewall.service` |

Profiles are created with restrictive permissions because they contain private keys and client-specific VPN credentials. Treat them as secrets and distribute them over a secure channel.

## Operational and security notes

- Allow incoming UDP on the selected port for both IPv4 and IPv6 in the cloud firewall/security group and any external firewall. The installer adds forwarding/NAT rules but does **not** open the public UDP port in UFW or a cloud firewall.
- IPv6 full-tunnel egress requires working upstream IPv6 connectivity from the server. If the route exists but IPv6 is filtered or unavailable upstream, clients may connect while IPv6 internet access fails.
- DNS queries use regular DNS to the chosen public resolver. The resolver can observe queries; the tunnel protects traffic between client and VPN server, not DNS traffic beyond the VPN server.
- Full-tunnel routing is configured in the profile, but there is no universal cross-platform kill switch if the VPN disconnects. Use an OS-appropriate firewall kill switch if that behavior is required.
- RSA certificate signatures are classical cryptography. Protect and back up the CA key, server private key, authentication database, and client profiles carefully.
- If you manually change the saved DNS or server endpoint settings, re-export profiles so they pick up those values. Existing copies already distributed to clients are not changed automatically.
- A hostname used as the VPN endpoint is resolved before the tunnel is established. Use a public IP if you want to avoid that initial DNS lookup.
- Local syntax and helper checks do not replace a staged installation and end-to-end client test on the target Debian/Ubuntu host.

## Troubleshooting

| Symptom | Check |
|---|---|
| Installer refuses to start dual-stack setup | Confirm the server has IPv4 and IPv6 default routes and that the selected WAN interfaces match them. |
| Installer reports missing IPv6 NAT support | Confirm the kernel/firewall backend supports `ip6tables` NAT/MASQUERADE. |
| Clients connect but have no IPv6 internet | Verify the server's upstream IPv6 connectivity, IPv6 firewall/security-group rules, and the selected IPv6 WAN interface. |
| Client cannot negotiate the TLS group | Use a compatible OpenVPN client with OpenSSL support for TLS 1.3 and `X25519MLKEM768`. |
| DNS settings appear unchanged on a client | Confirm that the client application applies OpenVPN DNS options; some platforms need a NetworkManager or OS resolver integration. |
| Server service fails | Inspect `systemctl status openvpn-pq-server` and `journalctl -u openvpn-pq-server`. |

## License

This project is distributed under the MIT License. See [LICENSE](LICENSE).
