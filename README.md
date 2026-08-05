# Claude Desktop for Fedora — one-command installer (.deb → .rpm)

**Install Claude Desktop on Fedora, RHEL, Rocky Linux, AlmaLinux, CentOS Stream, Nobara or any RPM-based distro.**
Anthropic ships Claude Desktop for Linux as a Debian/Ubuntu `.deb` only. This script downloads the newest release
from Anthropic's **signed apt repository**, verifies the whole chain of trust, converts it to a native **RPM** and
installs or upgrades it with `dnf`.

> Unofficial community project. Not affiliated with, endorsed by or supported by Anthropic.

```bash
git clone https://github.com/serialexperimentslainnnn/claude-desktop-fedora-installer.git
cd claude-desktop-fedora-installer
./claude-desktop-to-rpm.sh
```

That's it. Launch it from your application menu or run `claude-desktop`.

---

## Why this exists

There is no official Claude Desktop RPM for Fedora. The obvious workaround — `alien -r claude-desktop.deb` — produces
a package that **refuses to install**:

```
file /usr/bin from install of claude-desktop conflicts with file from package filesystem-…
```

`alien` claims every parent directory (`/`, `/usr`, `/usr/bin`, `/usr/lib`, …) in `%files`. On Fedora those belong to
the `filesystem` package, and `/usr/bin` and `/usr/lib` ship as mode `0555` (immutable `/usr`) while `alien` declares
them `0755`. On top of that, `alien`'s buildroot is owned by *your* UID rather than `root:root`, and the setuid bit on
`chrome-sandbox` is lost — without which the Chromium sandbox refuses to start and Claude Desktop won't launch.

This script fixes all three, then verifies the result before handing it to `dnf`.

## Security: the full chain of trust

Nothing is unpacked until every link is verified:

```
pinned fingerprint → key.asc → InRelease (OpenPGP signature + Valid-Until)
  → SHA256 of Packages → SHA256 + size of the .deb
```

- **Pinned signing key** — `31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE`, published on Anthropic's docs and embedded in
  the `.deb`'s own `postinst`. A key fetched over TLS alone is trust-on-first-use; the pin is what makes the download
  *verifiable* rather than merely encrypted. Key rotation is a **human decision**, never something a TLS connection
  can grant itself — an unexpected fingerprint aborts the run.
- **Signature attribution** — a bare `gpgv` exit code 0 only proves *some* key in the keyring signed the index. The
  script asserts via `VALIDSIG` that the signer really is the pinned key.
- **Freeze-attack protection** — `Valid-Until` is enforced, so a mirror or MITM cannot pin you to an old, vulnerable
  release.
- **Digest + size** of the `.deb` are checked against the signed index. A package that isn't in it is refused, not
  converted (`-f` overrides, loudly).
- **Never runs as root** — running `alien` as root would execute Debian's `postinst` (which registers Anthropic's apt
  repository on your system) and let the buildroot escape your control. Only the install step calls `sudo`.
- **RPM audit before install** — the built package is re-checked for `root:root` ownership throughout and for any
  remaining path collision with installed packages.

Everything happens in a temp directory wiped on exit, including on failure.

## Requirements

Fedora / RHEL / any `dnf`-based distro on **x86_64** or **aarch64**. Missing build tools
(`alien`, `rpmbuild`, `fakeroot`, `dpkg-deb`, `rpm`, `curl`, `gpg`, `gpgv`, `sha256sum`) are installed for you via
`dnf install /usr/bin/<tool>` — resolving file provides natively so there's no package-name table to drift.

## Usage

```
Usage: claude-desktop-to-rpm.sh [-o OUTDIR] [-u URL] [-b] [-k] [-f] [PACKAGE.deb]

  PACKAGE.deb  convert this local file instead of downloading
  -u URL       download the .deb from URL instead of the apt pool (unverifiable; requires -f)
  -o DIR       keep the built .rpm in DIR
  -b           build only, do not install
  -k           keep the temporary work directory (for debugging)
  -f           force: unsigned source, reinstall, or downgrade
  -h           help
```

Examples:

```bash
./claude-desktop-to-rpm.sh              # download, verify, convert, install/upgrade
./claude-desktop-to-rpm.sh -b -o ~/rpms # just build the RPM, don't install
./claude-desktop-to-rpm.sh claude-desktop_amd64.deb   # convert a local .deb
```

It exits early — **before** downloading ~170 MB — when the newest release is already installed.

## Updating

The RPM does **not** self-update: the `.deb`'s `postinst`/`postrm` are deliberately discarded (they install an
AppArmor profile, irrelevant under SELinux, and register Anthropic's apt repository). Re-run the script to pick up a
new release; it's a no-op when you're current.

## Uninstall

```bash
sudo dnf remove claude-desktop
```

## FAQ

**Is there an official Claude Desktop for Fedora / RHEL?**
No. Anthropic publishes a `.deb` for Debian/Ubuntu. This converts it to a proper RPM.

**Does it work on Nobara, Bazzite, Rocky, AlmaLinux, CentOS Stream, openSUSE?**
Any RPM distro with `dnf` and the listed tools should work; it's developed and tested on Fedora.

**Does Claude Code work here too?**
Different product — Claude Code is a CLI and installs independently of this.

**Why not just use `alien -r`?** See [Why this exists](#why-this-exists).

## License

GPL-3.0. See [LICENSE](LICENSE).

---

<sub>Keywords: claude desktop fedora, claude desktop linux, claude ai desktop rpm, install claude desktop on fedora,
anthropic claude desktop linux installer, claude desktop rhel, deb to rpm converter, alien deb rpm fedora,
claude desktop rocky linux, claude desktop almalinux, claude desktop nobara, claude desktop appimage alternative.</sub>
