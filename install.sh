#!/usr/bin/env bash
# DEP-CON Diagnostic v0.2.1 public installer.
# The release public key is embedded. A missing /etc/dcd/release-public.pem is created automatically.
set -euo pipefail

if [[ ${EUID} -ne 0 ]]; then
  echo 'Run as root (sudo bash install.sh).' >&2
  exit 1
fi
for cmd in curl openssl tar python3 systemctl useradd install; do
  command -v "$cmd" >/dev/null || { echo "Missing command: $cmd" >&2; exit 1; }
done
KEY=/etc/dcd/release-public.pem
if [[ ! -e "$KEY" && ! -L "$KEY" ]]; then
  install -d -m 755 -o root -g root /etc/dcd
  KEY_TMP=$(mktemp)
  cat > "$KEY_TMP" <<'PEM'
-----BEGIN PUBLIC KEY-----
MIIBojANBgkqhkiG9w0BAQEFAAOCAY8AMIIBigKCAYEAvjQV/k29Ykp+wN7cLpD9
k+8A593DEqisbYjetIrStbLvIDu5i5Umz0OPZeElapBONBF+vOFd9nXnRAzvHdbR
THOaFmI8MZwAHC9F92NlRBM1KKy9UAs8nmswTt0ARuDRMDM91biT1sSv5pkm06DS
cWigQVYdD+ugF2UcSIKmoI9+N6wJSidG6LVSI7DblpKs6ipIul66MVkH0kNuzHxL
brjzD9M2LF+NKhpVLXlyJC/xRYpd0ePaPsgTNQLMNYueN8eVWv5oljfo55LYryAl
znyCsoDItApO/FqDFWrREtRXgQHL1nqhT+5Cp3HGmHx237hK1+nbnHFngMC1XzXN
4/9eOs9TwKeROuJt67Oj2RKCETdjjXh1kCJSZc91VNgIo7HQwjsbAa9bG7NYQE+W
zu4hO29p59RmY3BAHtBSd51Wp/Tsd8zqXbCHYknq5NwCTta1dm/vcczpZAr66EON
qhvY3QRoWoy2nIWWMwBfmP4rDMtz1LxDchqsKbVg3/hXAgMBAAE=
-----END PUBLIC KEY-----
PEM
  install -m 644 -o root -g root "$KEY_TMP" "$KEY"
  rm -f "$KEY_TMP"
fi
KEY_MODE=$(stat -c '%a' "$KEY" 2>/dev/null || echo 777)
if [[ ! -f "$KEY" || -L "$KEY" ]] || [[ $(stat -c '%u' "$KEY" 2>/dev/null || echo 1) != 0 ]] || (( (8#$KEY_MODE & 8#022) != 0 )); then
  echo "Trusted root-owned release verification key missing or untrusted: $KEY" >&2
  echo 'An existing release verification key must be owned by root and not writable by other users.' >&2
  exit 1
fi
if [[ -e /opt/dcd || -e /etc/systemd/system/dcd.service || -e /usr/local/bin/dcd ]] || id dcd >/dev/null 2>&1; then
  echo 'DCD or a conflicting installation exists. Refusing to overwrite it.' >&2
  exit 1
fi
VERSION=0.2.1
BASE="https://github.com/ejmixmaster/depcon-diagnostic-releases/releases/download/v${VERSION}"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
curl --proto '=https' --tlsv1.2 --fail --location --retry 2 --max-time 90 --output "$TMP/release.tar.gz" "$BASE/dcd-${VERSION}.tar.gz"
curl --proto '=https' --tlsv1.2 --fail --location --retry 2 --max-time 90 --output "$TMP/release.sig" "$BASE/dcd-${VERSION}.tar.gz.sig"
openssl dgst -sha256 -verify "$KEY" -signature "$TMP/release.sig" "$TMP/release.tar.gz" || {
  echo 'Signature verification FAILED. No DCD files installed.' >&2
  exit 1
}
python3 - "$TMP/release.tar.gz" "$TMP/stage" "$VERSION" <<'PY'
import pathlib, re, sys, tarfile
archive, target, expected = sys.argv[1], pathlib.Path(sys.argv[2]), sys.argv[3]
required = {'VERSION', 'src/agent.py', 'src/registration.py', 'src/connection.py',
            'src/diagnostics.py', 'src/advanced.py', 'src/cli.py',
            'src/log_analysis.py', 'src/release_update.py',
            'src/update_verify.py', 'src/update_client.py'}
if pathlib.Path(archive).stat().st_size > 16 * 1024 * 1024:
    raise SystemExit('Release exceeds maximum archive size')
target.mkdir()
with tarfile.open(archive, 'r:gz') as files:
    seen = set()
    total = 0
    for member in files:
        if (not member.isfile() or not re.fullmatch(r'VERSION|src/[A-Za-z_][A-Za-z_0-9]*\.py', member.name)
                or member.name in seen or member.size > 16 * 1024 * 1024):
            raise SystemExit('Unsafe or duplicate archive entry')
        seen.add(member.name)
        total += member.size
        if total > 16 * 1024 * 1024 or len(seen) > 100:
            raise SystemExit('Release exceeds extraction limits')
        destination = target / member.name
        destination.parent.mkdir(parents=True, exist_ok=True)
        with files.extractfile(member) as source, destination.open('xb') as output:
            output.write(source.read())
if not required.issubset(seen) or (target / 'VERSION').read_text().strip() != expected:
    raise SystemExit('Release version or required files invalid')
for module in (target / 'src').glob('*.py'):
    compile(module.read_bytes(), str(module), 'exec')
PY

useradd --system --user-group --no-create-home --shell /usr/sbin/nologin dcd
install -d -m 755 /opt/dcd/src
install -d -m 700 -o dcd -g dcd /var/lib/dcd
install -m 644 "$TMP"/stage/src/*.py /opt/dcd/src/
install -m 644 "$TMP/stage/VERSION" /opt/dcd/VERSION
install -m 644 /dev/null /opt/dcd/.depcon-diagnostic
cat > /etc/systemd/system/dcd.service <<'UNIT'
[Unit]
Description=DEP-CON Diagnostic Agent
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=dcd
Group=dcd
ExecStart=/usr/bin/python3 /opt/dcd/src/agent.py
StateDirectory=dcd
StateDirectoryMode=0700
Restart=on-failure
RestartSec=15
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
[Install]
WantedBy=multi-user.target
UNIT
cat > /usr/local/bin/dcd <<'DCD'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-help}" in
  start)
    if ! sudo test -f /var/lib/dcd/credentials.json; then
      sudo -u dcd python3 /opt/dcd/src/cli.py pair
    fi
    sudo systemctl enable --now dcd ;;
  stop) sudo systemctl disable --now dcd ;;
  restart) sudo systemctl restart dcd ;;
  pair)
    sudo -u dcd python3 /opt/dcd/src/cli.py pair
    if systemctl is-active --quiet dcd; then sudo systemctl restart dcd; fi ;;
  update)
    case "${2:-}" in
      check) python3 /opt/dcd/src/cli.py update check ;;
      '') sudo python3 /opt/dcd/src/update_client.py install ;;
      rollback) sudo python3 /opt/dcd/src/update_client.py rollback ;;
      *) echo 'Usage: dcd update [check|rollback]' >&2; exit 2 ;;
    esac ;;
  ip) sudo -u dcd python3 /opt/dcd/src/cli.py ip ;;
  *) python3 /opt/dcd/src/cli.py "$@" ;;
esac
DCD
chmod 755 /usr/local/bin/dcd
systemctl daemon-reload
echo "DCD v${VERSION} installed. Run: dcd start"
echo
/usr/local/bin/dcd help
