#!/bin/sh
# Makes "banterd local signing", a self-signed code-signing identity, in your login keychain:
# the command-line version of Keychain Access › Certificate Assistant › Create a Certificate.
# Run it in Terminal at the Mac (the login keychain is locked to SSH sessions). Needs openssl.
set -e
name="banterd local signing"
keychain="$HOME/Library/Keychains/login.keychain-db"
if security find-identity -p codesigning "$keychain" | grep -q "\"$name\""; then
    echo "\"$name\" is already in your login keychain."
    exit 0
fi
openssl=$(command -v openssl || true)
[ -n "$openssl" ] || { echo "needs openssl (brew install openssl)" >&2; exit 1; }
d=$(mktemp -d)
chmod 700 "$d"
trap 'rm -rf "$d"' EXIT
cat > "$d/req.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $name
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
CNF
"$openssl" req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$d/req.cnf" -keyout "$d/key.pem" -out "$d/cert.pem" 2>/dev/null
pass=$("$openssl" rand -hex 16)
# 3DES and SHA-1 MAC: the PKCS#12 flavour `security import` reads.
"$openssl" pkcs12 -export -inkey "$d/key.pem" -in "$d/cert.pem" -name "$name" -out "$d/id.p12" -passout "pass:$pass" \
    -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1
security import "$d/id.p12" -k "$keychain" -P "$pass" -T /usr/bin/codesign -f pkcs12 >/dev/null
security find-identity -p codesigning "$keychain" | grep "\"$name\""
