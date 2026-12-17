#!/bin/bash
# Disposable certificates for the DNS over TLS tests; run inside the test image: make-test-certs.sh <empty dir>.
# Nothing here is a real secret: a throwaway CA, a server certificate for dns.test (the files tls_cert and tls_key as
# an operator would supply them), a key that does not match it, an encrypted copy of the key and an expired certificate.
set -eu
cd "${1:?usage: make-test-certs.sh <dir>}"
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=sniexit-test-ca -keyout ca.key -out ca.crt -days 2 \
  -addext basicConstraints=critical,CA:TRUE -addext keyUsage=keyCertSign 2>/dev/null
openssl req -newkey rsa:2048 -nodes -subj /CN=dns.test -keyout tls_key -out server.csr 2>/dev/null
printf 'subjectAltName=DNS:dns.test\nextendedKeyUsage=serverAuth\n' > ext.cnf
openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -extfile ext.cnf -out tls_cert 2>/dev/null
openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 0 -extfile ext.cnf -out expired.crt 2>/dev/null
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out other.key 2>/dev/null
openssl pkey -in tls_key -aes256 -passout pass:test -out encrypted.key
chmod 644 ca.crt tls_cert expired.crt
chmod 600 tls_key other.key encrypted.key
