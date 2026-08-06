#!/usr/bin/env bash
#
# claude-desktop-to-rpm.sh — download, verify and convert the Claude Desktop
# .deb into an RPM, then install or upgrade it on Fedora/RHEL.
#
# Anthropic ships Claude Desktop for Debian/Ubuntu only. Their own "install from
# a downloaded file" instructions point at the pool of the signed apt repository,
# so that repository is the single source of truth here too: the script walks the
# full chain of trust before a single byte is unpacked —
#
#   pinned fingerprint -> key.asc -> InRelease (OpenPGP signature + Valid-Until)
#     -> SHA256 of Packages -> SHA256 + size of the .deb
#
# Why plain `alien -r` is not enough: alien claims every parent directory of the
# tree in %files (/, /usr, /usr/bin, /usr/lib, ...). On Fedora those belong to
# the `filesystem` package, and /usr/bin and /usr/lib ship as mode 0555
# (immutable /usr) while alien declares them 0755, so the install aborts with
#   file /usr/bin ... conflicts with file from package filesystem-...
# This script rewrites the spec so the package owns no directory that already
# belongs to another installed package, fixes ownership (alien's buildroot is
# owned by your uid, not root:root), and keeps the setuid bit on chrome-sandbox,
# without which the Chromium sandbox refuses to start.
#
# Everything happens in a temp directory that is removed on exit, including on
# failure. The only thing left behind on purpose is the verified signing key,
# cached under $XDG_DATA_HOME so later runs need not re-fetch it; with -b or -o
# the built .rpm is kept too, otherwise it is deleted once dnf has taken it.
#
# NOTE: the .deb carries postinst/postrm that alien discards, and rightly so:
# they install an AppArmor profile (irrelevant under SELinux) and register
# Anthropic's apt repository. Consequence: this RPM does not self-update. Re-run
# the script to pick up a new release; it exits early when already up to date.

set -euo pipefail

# --- constants ---------------------------------------------------------------

REPO_URL=https://downloads.claude.ai/claude-desktop/apt/stable
KEY_URL=https://downloads.claude.ai/claude-desktop/key.asc
SUITE=stable
COMPONENT=main
PKG=claude-desktop

# Trust anchor. Published at code.claude.com/docs/en/desktop-linux and embedded
# in the .deb's own postinst — two independent sources. A key fetched over TLS
# alone is trust-on-first-use; pinning here is what makes the download verifiable
# instead of merely encrypted. Update it only against those published sources.
KEY_FPR=31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE

KEYRING_DIR=${XDG_DATA_HOME:-$HOME/.local/share}/claude-desktop-to-rpm
KEYRING=$KEYRING_DIR/anthropic-release.gpg

CURL=(curl -fsSL --proto '=https' --tlsv1.2)

die() { printf '\033[1;31m!!\033[0m  %s: %s\n' "${0##*/}" "$*" >&2; exit 1; }
info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok() { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !!\033[0m %s\n' "$*" >&2; }

usage() {
  cat <<'EOF'
Usage: claude-desktop-to-rpm.sh [-o OUTDIR] [-u URL] [-b] [-k] [-f] [PACKAGE.deb]

Downloads the newest Claude Desktop .deb from Anthropic's signed apt repository,
verifies it end to end, converts it to an RPM and installs or upgrades it.
Exits early, before downloading anything, when the newest release is already
installed.

  PACKAGE.deb  convert this local file instead of downloading
  -u URL       download the .deb from URL instead of the apt pool. Anthropic's
               releases/ channel (downloads.claude.ai/releases/linux/...) is
               often ahead of the apt repository but publishes no signature and
               no manifest, so packages fetched that way cannot be authenticated
               and -f is required.
  -o DIR       keep the built .rpm in DIR (default: build in a temp directory
               and delete it after a successful install)
  -b           build only, do not install (keeps the .rpm in DIR or $PWD)
  -k           keep the temporary work directory (for debugging)
  -f           proceed anyway when the .deb's SHA256 is absent from the signed
               index, when the newest version is already installed, or when
               installing would downgrade
  -h           this help

The .deb is always checked against the signed index. Without -f, a package that
is not in it is refused rather than converted.
EOF
}

# --- arguments ---------------------------------------------------------------

outdir="" ; url="" ; keep=0 ; do_install=1 ; force=0
while getopts ':o:u:bkfh' opt; do
  case "$opt" in
    o) outdir=$OPTARG ;;
    u) url=$OPTARG ;;
    b) do_install=0 ;;
    k) keep=1 ;;
    f) force=1 ;;
    h) usage; exit 0 ;;
    :) die "option -$OPTARG requires an argument" ;;
    ?) die "unknown option: -$OPTARG (see -h)" ;;
  esac
done
shift $((OPTIND - 1))

deb=${1:-}
[[ -z $deb || -z $url ]] || die "give either a local .deb or -u URL, not both"
if [[ -n $deb ]]; then
  [[ -f $deb ]] || die "no such file: $deb"
  deb=$(readlink -f -- "$deb")
fi
[[ -z $url || $url == https://* ]] || die "-u must be an https:// URL"

[[ $EUID -ne 0 ]] || die "do not run as root: alien would execute Debian's \
postinst (which registers the apt repo) and the buildroot would escape your \
control. The install step calls sudo on its own."

# --- dependencies ------------------------------------------------------------

TOOLS=(alien rpmbuild fakeroot dpkg-deb rpm curl gpg gpgv sha256sum)

# Ask dnf for the /usr/bin/<tool> path rather than a package name: dnf resolves
# file provides natively, so there is no name table to drift. It would have
# drifted already — on Fedora 44 gpgv comes from gnupg2-verify, not gnupg2.
missing_tools=() ; missing_paths=()
for tool in "${TOOLS[@]}"; do
  command -v "$tool" >/dev/null 2>&1 && continue
  missing_tools+=("$tool")
  missing_paths+=("/usr/bin/$tool")
done

if ((${#missing_tools[@]})); then
  command -v dnf >/dev/null 2>&1 \
    || die "missing tools: ${missing_tools[*]} — and no dnf to install them with"
  info "installing build dependencies: ${missing_tools[*]}"
  sudo dnf install "${missing_paths[@]}" || die "could not install: ${missing_tools[*]}"
  for tool in "${missing_tools[@]}"; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is still not on PATH after install"
  done
  ok "dependencies ready"
fi

case $(uname -m) in
  x86_64)  debarch=amd64 ;;
  aarch64) debarch=arm64 ;;
  *) die "unsupported architecture: $(uname -m) (the repository publishes amd64 and arm64 only)" ;;
esac

# Single temp directory for absolutely everything, wiped on any exit path.
work=$(mktemp -d -t claude-deb2rpm.XXXXXXXX)
cleanup() {
  if ((keep)); then info "work directory kept: $work"; return; fi
  rm -rf -- "$work"
}
trap cleanup EXIT INT TERM

installed=$(rpm -q --qf '%{VERSION}' "$PKG" 2>/dev/null) || installed=""

# newest_of A B -> prints the higher of two version strings
newest_of() { printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1; }

# --- 1. trust anchor ---------------------------------------------------------

# All primary-key fingerprints in a keyring, one per line. A published bundle
# may legitimately carry more than one during a rotation overlap, so this must
# not stop at the first.
fingerprints_of() {
  gpg --no-default-keyring --keyring "$1" --with-colons --fingerprint 2>/dev/null \
    | awk -F: '$1 == "pub" { want = 1; next } $1 == "fpr" && want { print $10; want = 0 }'
}
git -C /home/dexperiments/PycharmProjects/claude-desktop-fedora-installer log --oneline -5 && git -C /home/dexperiments/PycharmProjects/claude-desktop-fedora-installer status --short
info "checking the signing key"
# The published key is re-fetched every run and compared against the pin. Trusting
# the cache alone would hide a rotation until gpgv failed with an opaque "no public
# key"; and accepting whatever the URL serves would make the pin decorative — a new
# key must be a human decision, not something a TLS connection can grant itself.bbbfe94 First commit
if "${CURL[@]}" -o "$work/key.asc" -- "$KEY_URL" 2>/dev/null &&
   gpg --dearmor <"$work/key.asc" >"$work/key.gpg" 2>/dev/null; then
  published=$(fingerprints_of "$work/key.gpg")
  [[ -n $published ]] || die "$KEY_URL returned no usable OpenPGP key"

  if ! grep -qxF "$KEY_FPR" <<<"$published"; then
    die "the key published at $KEY_URL no longer contains the pinned fingerprint.
       This is what a key rotation looks like — and also what a compromised or
       hijacked download endpoint looks like. REFUSING TO CONTINUE.
         pinned:    $KEY_FPR
         published: $(tr '\n' ' ' <<<"$published")
       Confirm the new fingerprint against code.claude.com/docs/en/desktop-linux
       before changing KEY_FPR at the top of this script."
  fi

  extra=$(grep -vxF "$KEY_FPR" <<<"$published" || true)
  [[ -z $extra ]] || warn "the published bundle also carries: $(tr '\n' ' ' <<<"$extra")
       — a rotation may be under way; only the pinned key is accepted below"

  if [[ -f $KEYRING ]] && cmp -s "$work/key.gpg" "$KEYRING"; then
    ok "published key unchanged, matches the pin ($KEY_FPR)"
  else
    mkdir -p -- "$KEYRING_DIR"
    install -m 0644 -- "$work/key.gpg" "$KEYRING"
    ok "key fetched and verified against the pin ($KEY_FPR)"
  fi
else
  # Offline or the endpoint is down: the cached copy is still pinned material,
  # so it is usable — but say so, because the rotation check did not run.
  [[ -f $KEYRING ]] || die "could not download the signing key from $KEY_URL and no cached copy exists"
  grep -qxF "$KEY_FPR" <<<"$(fingerprints_of "$KEYRING")" \
    || die "cached keyring does not contain the pinned fingerprint $KEY_FPR — delete $KEYRING and retry"
  warn "could not reach $KEY_URL; using the cached key without a rotation check"
fi

# --- 2. signed repository index ----------------------------------------------

info "fetching the repository index"
"${CURL[@]}" -o "$work/InRelease" -- "$REPO_URL/dists/$SUITE/InRelease" \
  || die "could not download InRelease"

gpgv --status-fd 3 --keyring "$KEYRING" "$work/InRelease" 3>"$work/gpgv.status" >"$work/gpgv.log" 2>&1 \
  || { cat "$work/gpgv.log" >&2; die "InRelease signature is NOT valid — aborting"; }

# A bare "gpgv exited 0" only proves SOME key in the keyring signed it. Assert
# which one: VALIDSIG reports the signing key and, in its last field, that key's
# primary. Either must be the pinned fingerprint, otherwise the pin is decorative.
signer=$(awk '$2 == "VALIDSIG" { print $3; exit }' "$work/gpgv.status")
signer_primary=$(awk '$2 == "VALIDSIG" { print $NF; exit }' "$work/gpgv.status")
[[ $signer == "$KEY_FPR" || $signer_primary == "$KEY_FPR" ]] \
  || die "InRelease is signed by $signer, not by the pinned key $KEY_FPR — aborting"
ok "InRelease carries a good signature from $KEY_FPR"

# Valid-Until turns a stale-but-once-valid index into an error, which is what
# stops a mirror or MITM from freezing you on an old, vulnerable release.
valid_until=$(awk -F': ' '/^Valid-Until: / { print $2; exit }' "$work/InRelease")
if [[ -n $valid_until ]]; then
  (( $(date -d "$valid_until" +%s) >= $(date +%s) )) \
    || die "the repository index expired on $valid_until — refusing to trust it"
  ok "index valid until $valid_until"
else
  warn "the index declares no Valid-Until; a freeze attack would go unnoticed"
fi

index_rel=$COMPONENT/binary-$debarch/Packages
index_sha=$(awk -v want="$index_rel" '
  /^SHA256:/ { in_sha = 1; next }
  /^[A-Za-z]/ { in_sha = 0 }
  in_sha && $3 == want { print $1; exit }
' "$work/InRelease")
[[ -n $index_sha ]] || die "InRelease lists no SHA256 for $index_rel"

"${CURL[@]}" -o "$work/Packages" -- "$REPO_URL/dists/$SUITE/$index_rel" \
  || die "could not download $index_rel"
got=$(sha256sum "$work/Packages" | cut -d' ' -f1)
[[ $got == "$index_sha" ]] || die "$index_rel failed its SHA256 check — aborting
       expected: $index_sha
       got:      $got"
ok "$index_rel matches the signed digest"

# Flatten the index to "version <TAB> filename <TAB> sha256 <TAB> size".
awk -v RS='' -v pkg="$PKG" '$0 ~ "(^|\n)Package: " pkg "(\n|$)" {
  v = ""; f = ""; s = ""; z = ""
  n = split($0, L, "\n")
  for (i = 1; i <= n; i++) {
    if (sub(/^Version: /,  "", L[i])) { v = L[i]; continue }
    if (sub(/^Filename: /, "", L[i])) { f = L[i]; continue }
    if (sub(/^SHA256: /,   "", L[i])) { s = L[i]; continue }
    if (sub(/^Size: /,     "", L[i])) { z = L[i]; continue }
  }
  if (v && f && s) print v "\t" f "\t" s "\t" z
}' "$work/Packages" | sort -V >"$work/index.tsv"
[[ -s $work/index.tsv ]] || die "no $PKG package found for $debarch in the index"

IFS=$'\t' read -r newest_ver newest_path _ _ < <(tail -n1 "$work/index.tsv")
ok "newest signed release: $newest_ver"

# --- 3. is there anything to do? ---------------------------------------------

# Answered before downloading ~170 MB, whenever the candidate version is known
# up front — i.e. for the repository and for a local file, but not for -u, whose
# version only becomes readable once the file is here.
candidate=""
[[ -n $deb ]] && candidate=$(dpkg-deb -f "$deb" Version 2>/dev/null || echo "")
[[ -z $deb && -z $url ]] && candidate=$newest_ver

if [[ -n $installed ]]; then
  info "installed: $PKG $installed"
  if [[ -n $candidate ]]; then
    if [[ $candidate == "$installed" ]]; then
      ((force)) || { ok "already up to date — nothing to do (use -f to reinstall)"; exit 0; }
      warn "version $installed already installed; reinstalling because -f was given"
    elif [[ $(newest_of "$installed" "$candidate") == "$installed" ]]; then
      ((force)) || die "installed version $installed is NEWER than the candidate $candidate.
       Re-run with -f to downgrade anyway, or with -b to only build the RPM."
      warn "downgrading $installed -> $candidate because -f was given"
    else
      info "upgrade available: $installed -> $candidate"
    fi
  fi
fi

# --- 4. obtain the .deb ------------------------------------------------------

if [[ -z $deb ]]; then
  deb=$work/deb.deb
  if [[ -n $url ]]; then
    info "downloading from $url"
    warn "this URL is outside the signed repository: its authenticity cannot be verified"
    curl -fL --proto '=https' --tlsv1.2 --progress-bar -o "$deb" -- "$url" \
      || die "download failed"
  else
    info "downloading $PKG $newest_ver ($debarch)"
    curl -fL --proto '=https' --tlsv1.2 --progress-bar -o "$deb" -- "$REPO_URL/$newest_path" \
      || die "download failed"
  fi
fi

# --- 5. verify the .deb against the signed index -----------------------------

info "verifying the package"
deb_sha=$(sha256sum "$deb" | cut -d' ' -f1)
entry=$(awk -F'\t' -v s="$deb_sha" '$3 == s { print; exit }' "$work/index.tsv")

if [[ -n $entry ]]; then
  IFS=$'\t' read -r deb_ver _ _ want_size <<<"$entry"
  got_size=$(stat -c '%s' -- "$deb")
  [[ -z $want_size || $got_size == "$want_size" ]] \
    || die "size mismatch: index says $want_size bytes, file is $got_size"
  ok "SHA256 $deb_sha matches the signed entry for version $deb_ver"
else
  deb_ver=$(dpkg-deb -f "$deb" Version 2>/dev/null || echo '?')
  msg="this .deb (version $deb_ver, sha256 $deb_sha) is NOT in the signed
       repository index, whose newest release is $newest_ver. Either the file
       was modified, or it comes from a channel that publishes no signature —
       either way its authenticity cannot be established here."
  ((force)) || die "$msg
       Re-run with -f to convert it anyway."
  warn "$msg"
  warn "continuing because -f was given"
fi

deb_pkgarch=$(dpkg-deb -f "$deb" Architecture 2>/dev/null || echo '')
[[ -z $deb_pkgarch || $deb_pkgarch == "$debarch" ]] \
  || die "the .deb targets $deb_pkgarch but this machine is $debarch"

# Re-run the up-to-date check for -u, whose version was unknown until now.
if [[ -n $installed && -z $candidate ]]; then
  if [[ $deb_ver == "$installed" ]]; then
    ((force)) || { ok "already up to date — nothing to do (use -f to reinstall)"; exit 0; }
  elif [[ $(newest_of "$installed" "$deb_ver") == "$installed" ]]; then
    ((force)) || die "installed version $installed is NEWER than $deb_ver.
       Re-run with -f to downgrade anyway, or with -b to only build the RPM."
  else
    info "upgrade available: $installed -> $deb_ver"
  fi
fi

# --- 6. convert --------------------------------------------------------------

info "converting $(basename -- "$deb") with alien"
# -g: generate the tree + spec without building, so the spec can be patched.
# fakeroot: preserves the .deb's modes and ownership (chrome-sandbox setuid).
( cd "$work" && fakeroot alien -r -g -- "$deb" ) >"$work/alien.log" 2>&1 \
  || { cat "$work/alien.log" >&2; die "alien failed"; }

src=$(find "$work" -mindepth 1 -maxdepth 1 -type d -print -quit)
[[ -n $src ]] || die "alien produced no tree under $work"
spec=$(find "$src" -maxdepth 1 -name '*.spec' -print -quit)
[[ -n $spec ]] || die "no .spec found in $src"
pkgname=$(awk '/^Name:/ { print $2; exit }' "$spec")
[[ -n $pkgname ]] || die "the spec declares no Name:"

info "rewriting %files"

# setuid/setgid files. %defattr(-,...) already preserves the buildroot mode, but
# stating it in the spec makes the grant auditable and immune to a hostile umask.
declare -A setuid_mode=()
while IFS= read -r -d '' f; do
  setuid_mode[${f#"$src"}]=$(stat -c '%a' -- "$f")
done < <(find "$src" -type f -perm /6000 -print0)
((${#setuid_mode[@]})) || warn "no setuid binary found (did the .deb change?)"

dropped_dirs=0
tmpspec=$work/spec.new
: >"$tmpspec"
while IFS= read -r line; do
  path=${line#\%dir }
  path=${path%\"}
  path=${path#\"}

  if [[ $line == '%files'* ]]; then
    # Without %defattr, files are packaged with the buildroot's uid — yours.
    printf '%s\n%%defattr(-,root,root,-)\n' "$line" >>"$tmpspec"
    continue
  fi

  # Debian packaging metadata has no business in an RPM.
  if [[ $path == /usr/share/lintian/* ]]; then
    continue
  fi

  if [[ $line == '%dir '* ]]; then
    # Drop any directory already owned by an installed package (filesystem,
    # hicolor-icon-theme, ...): claiming those is what triggers the conflict,
    # and RPM does not need a directory owner to install files into it. Own
    # directories are kept — hence the check against this package's own name,
    # which would otherwise match when an older version is already installed.
    # ${path%/} on "/" yields the empty string and rpm -qf would fail, letting
    # the root directory slip through.
    probe=${path%/}; [[ -n $probe ]] || probe=/
    owner=$(rpm -qf --qf '%{NAME}' -- "$probe" 2>/dev/null) || owner=""
    if [[ -n $owner && $owner != "$pkgname" ]]; then
      dropped_dirs=$((dropped_dirs + 1))
      continue
    fi
  elif [[ $line == '"'* && -n ${setuid_mode[$path]:-} ]]; then
    printf '%%attr(%s,root,root) %s\n' "${setuid_mode[$path]}" "$line" >>"$tmpspec"
    ok "setuid preserved: $path (${setuid_mode[$path]})"
    continue
  fi

  printf '%s\n' "$line" >>"$tmpspec"
done <"$spec"
mv -- "$tmpspec" "$spec"
ok "released $dropped_dirs directory/ies owned by other packages"

info "building the RPM"
( cd "$src" && rpmbuild --buildroot="$src" -bb "$(basename -- "$spec")" ) \
  >"$work/rpmbuild.log" 2>&1 || { tail -40 "$work/rpmbuild.log" >&2; die "rpmbuild failed"; }

rpmfile=$(find "$work" -maxdepth 1 -name '*.rpm' -print -quit)
[[ -n $rpmfile ]] || die "rpmbuild produced no .rpm (see $work/rpmbuild.log)"

# --- 7. verify the RPM -------------------------------------------------------

info "verifying the RPM"

bad_owner=$(rpm -qlvp "$rpmfile" 2>/dev/null | awk '$3!="root" || $4!="root"' || true)
[[ -z $bad_owner ]] || die "these entries are not root:root:
$bad_owner"

collisions=""
while IFS= read -r p; do
  owner=$(rpm -qf --qf '%{NAME}' -- "$p" 2>/dev/null) || continue
  [[ -n $owner && $owner != "$pkgname" ]] && collisions+="  $p  <-  $owner"$'\n'
done < <(rpm -qlp "$rpmfile" 2>/dev/null)
[[ -z $collisions ]] || die "the RPM still collides with installed packages:
$collisions"
ok "root:root throughout, no path collisions"

# Keep the .rpm only where the user asked for it; otherwise it stays in $work
# and dies with the trap once dnf has consumed it.
if [[ -n $outdir ]] || ((!do_install)); then
  [[ -n $outdir ]] || outdir=$PWD
  mkdir -p -- "$outdir"; outdir=$(readlink -f -- "$outdir")
  mv -f -- "$rpmfile" "$outdir/${rpmfile##*/}"
  rpmfile=$outdir/${rpmfile##*/}
  info "built: $rpmfile"
fi

((do_install)) || { echo; echo "  Install with: sudo dnf install \"$rpmfile\""; exit 0; }

# --- 8. install --------------------------------------------------------------

new_ver=$(rpm -qp --qf '%{VERSION}' "$rpmfile" 2>/dev/null)
if [[ -n $installed && $installed == "$new_ver" ]]; then
  info "reinstalling $PKG $new_ver"
  action=(reinstall)
elif [[ -n $installed ]] && [[ $(newest_of "$installed" "$new_ver") == "$installed" ]]; then
  info "downgrading $PKG $installed -> $new_ver"
  action=(downgrade)
elif [[ -n $installed ]]; then
  info "upgrading $PKG $installed -> $new_ver"
  action=(upgrade)
else
  info "installing $PKG $new_ver"
  action=(install)
fi

sudo dnf "${action[@]}" "$rpmfile" || die "dnf ${action[*]} failed"

cat <<EOF

  Done. Launch it from your application menu or run: claude-desktop

  Reminder: without Debian's maintainer scripts this package does not
  self-update. Re-run this script to pick up a new release.
EOF
