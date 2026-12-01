#!/bin/bash

# Generate self-signed certificate for DoT/DoH/DoH3 with proper Subject Alternative Names.
# dns.google is needed because Android only speaks DoH3 to known providers: the emulator
# uses it as Private DNS hostname and is redirected to CoreDNS, which presents this cert.
openssl req -x509 -newkey rsa:4096 -keyout key.pem -out cert.pem -days 3650 -nodes \
    -subj "/C=US/ST=State/L=City/O=Organization/CN=coredns.local" \
    -addext "subjectAltName = DNS:coredns.local,DNS:dns.local,DNS:dns.google,IP:172.20.0.2,IP:8.8.8.8,IP:8.8.4.4"

# Make certificates readable by all (necessary for CoreDNS container)
chmod 644 cert.pem key.pem

echo "Certificates generated: cert.pem and key.pem"
echo "Certificate valid for:"
echo "  - coredns.local"
echo "  - dns.local"
echo "  - dns.google (8.8.8.8, 8.8.4.4)"
echo "  - 172.20.0.2"
echo "Permissions set to 644 for container access"