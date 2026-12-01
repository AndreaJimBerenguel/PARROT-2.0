#!/bin/bash

echo "=== Deploying Android Emulator with CoreDNS (DNS + DoH) ==="
echo "    Using forked CoreDNS with TLS key logging support"
echo ""

# Android version: accept the Android release (15/16/17) or the API level.
# The SDK publishes Android 17 only as "android-37.0" (there is no "android-37"),
# so a plain 37 would make sdkmanager fail and leave no containers running.
case "${AVD_API_LEVEL:-35}" in
    15|35)        AVD_API_LEVEL=35 ;;
    16|36)        AVD_API_LEVEL=36 ;;
    17|37|37.0)   AVD_API_LEVEL=37.0 ;;
    *) echo "ERROR: unsupported AVD_API_LEVEL='${AVD_API_LEVEL}'. Use 15/35, 16/36 or 17/37.0"; exit 1 ;;
esac
export AVD_API_LEVEL
echo "Android API level: ${AVD_API_LEVEL}"
echo ""

# Step 1: Generate TLS certificates for DoH
echo "Step 1: Generating TLS certificates..."
if [ ! -f cert.pem ] || [ ! -f key.pem ]; then
    chmod +x generate-certs.sh
    ./generate-certs.sh
else
    echo "  Certificates already exist, skipping generation"
fi

# Step 2: Create output directory and TLS keylog file if not exists
echo "Step 2: Preparing output directories..."
mkdir -p output PCAPs
if [ ! -f output/tls-keylog.txt ]; then
    touch output/tls-keylog.txt
    echo "  Created output/tls-keylog.txt for TLS session keys"
else
    echo "  TLS keylog file already exists"
fi

# Step 3: Stop any existing containers
echo "Step 3: Stopping existing containers..."
docker compose down -v

# # Step 4: Build CoreDNS from fork (force rebuild to get latest changes)
# echo "Step 4: Building CoreDNS from forked repository..."
# echo "  Repository: https://github.com/AndreaJimBerenguel/coredns.git"
# echo "  Branch: feature/tls-keylog-support"
# docker compose build coredns --no-cache

# Step 5: Build and start all services
echo "Step 5: Building and starting all services..."
ANDROID_SDK_LOCAL_PATH=./commandlinetools-linux-13114758_latest.zip \
MITMPROXY_LOCAL_PATH=./mitmproxy-12.1.2-linux-x86_64.tar.gz \
ENABLE_MITM=no \
AVD_API_LEVEL=${AVD_API_LEVEL:-35} \
docker compose up --build -d 

# Step 6: Wait for services to be ready
echo "Step 6: Waiting for services to start..."
sleep 10

# Step 7: Check service status
echo "Step 7: Checking service status..."
docker ps

echo ""
echo "=== Deployment Complete ==="
echo ""
echo "DNS Services Available:"
echo "  - Standard DNS (Do53): localhost:5353"
echo "  - DNS-over-TLS (DoT): localhost:8853"
echo "  - Prometheus metrics: http://localhost:9153/metrics"
echo ""
echo "Container Network:"
echo "  - CoreDNS IP: 172.20.0.2 (used by emulator)"
echo ""
echo "TLS Key Logging (for traffic analysis):"
echo "  - Keylog file: ./output/tls-keylog.txt"
echo "  - Use with Wireshark: Edit > Preferences > Protocols > TLS > (Pre)-Master-Secret log filename"
echo ""
echo "View Logs:"
echo "  docker logs -f dns_server"
echo ""
echo "Test Commands:"
echo ""
echo "1. Test Standard DNS (Do53):"
echo "   dig @localhost -p 5354 google.com"
echo "We changed the default DNS port to 5354 to avoid conflicts."
echo ""
echo "2. Test DNS-over-TLS (DoT):"
echo "   kdig -d @localhost -p 8853 +tls-ca +tls-host=dns.example.com google.com"
echo ""
echo "3. Decrypt TLS traffic in Wireshark:"
echo "   - Capture traffic on port 853 (DoT)"
echo "   - Set TLS keylog file: ./output/tls-keylog.txt"
echo "   - Apply filter: tcp.port == 853"
echo ""
