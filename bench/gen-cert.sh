#!/bin/sh
# Throwaway test certificate. named_curve matters: LibreSSL otherwise writes explicit EC parameters.
cd "$(dirname "$0")" && mkdir -p certs && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -pkeyopt ec_param_enc:named_curve \
  -nodes -days 30 -subj /CN=localhost -addext 'subjectAltName=DNS:localhost,DNS:kong,DNS:blood' \
  -addext 'basicConstraints=critical,CA:FALSE' -addext 'keyUsage=critical,digitalSignature' -addext 'extendedKeyUsage=serverAuth' \
  -keyout certs/key.pem -out certs/cert.pem 2>/dev/null && chmod 644 certs/*.pem
# A 12 MiB response body, past the 8 MiB default cap of Blood's HTTP client.
mkdir -p data && dd if=/dev/zero of=data/big bs=1048576 count=12 2>/dev/null
