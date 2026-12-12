#!/bin/zsh
# Makes a throwaway certificate authority and one server certificate for the made-up sites in
# scripts/store-site/sites (their folder names), in <dir>: ca.pem (added to the claimed set's
# simulator as a trusted root), cert.pem and key.pem (for server.py). Valid 30 days; never
# installed anywhere but that set simulator, where it stays in the device's data until the next
# reset wipes it.
set -euo pipefail
dir=$1
mkdir -p $dir
sites=(${0:A:h}/sites/*(/:t))
san=$(print -r -- ${(j:,:)${sites/#/DNS:}})
openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj "/CN=Plain store shots CA" \
  -keyout $dir/ca.key -out $dir/ca.pem \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=${sites[1]}" -keyout $dir/key.pem -out $dir/req.csr 2>/dev/null
cat > $dir/ext.cnf <<CNF
basicConstraints=CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=$san
CNF
openssl x509 -req -in $dir/req.csr -CA $dir/ca.pem -CAkey $dir/ca.key -CAcreateserial -days 30 \
  -extfile $dir/ext.cnf -out $dir/cert.pem 2>/dev/null
rm -f $dir/req.csr $dir/ext.cnf $dir/ca.key $dir/ca.srl
