#!/bin/bash

################################
# Setup traffic redirect rules to force ALL emulator traffic through DNS server
# This makes the DNS server container act as a gateway for all traffic
# allowing capture of ALL network traffic at the DNS server's input interface
################################

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Setting up ALL traffic redirect through DNS server"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

CONTAINER_NAME="traffic_capture"
DNS_CONTAINER="dns_server"

# Get the DNS server IP
DNS_IP=$(docker inspect -f '{{range.NetworkSettings.Networks}}{{.IPAddress}}{{end}}' ${DNS_CONTAINER})
echo "DNS Server IP: $DNS_IP"

# Get the emulator container IP
EMU_IP=$(docker inspect -f '{{range.NetworkSettings.Networks}}{{.IPAddress}}{{end}}' ${CONTAINER_NAME})
echo "Emulator Container IP: $EMU_IP"

# Get the network gateway
GATEWAY=$(docker network inspect dev_dns-server_parrot_emulator-network -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}' 2>/dev/null || echo "172.20.0.1")
echo "Network Gateway: $GATEWAY"

echo ""
echo "Step 1: Configuring DNS server as a router/gateway..."

# Setup the DNS server container to act as a router
SETUP_DNS_ROUTER=$(cat <<'EOF'
#!/bin/sh
echo "Enabling IP forwarding..."
echo 1 > /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo "IP forwarding already enabled via sysctl"

echo "Flushing existing iptables rules..."
iptables -F 2>/dev/null || true
iptables -t nat -F 2>/dev/null || true
iptables -t mangle -F 2>/dev/null || true

echo "Setting up NAT for forwarded traffic..."
# Enable masquerading for all forwarded traffic (SNAT)
iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE

# Accept all forwarded traffic
iptables -A FORWARD -i eth0 -j ACCEPT
iptables -A FORWARD -o eth0 -j ACCEPT

# Accept all input traffic (for DNS and other services)
iptables -A INPUT -j ACCEPT

echo "DNS server router configuration complete"
echo ""
echo "Current iptables NAT rules:"
iptables -t nat -L -n -v
echo ""
echo "Current iptables FORWARD rules:"
iptables -L FORWARD -n -v
EOF
)

docker exec ${DNS_CONTAINER} /bin/sh -c "$SETUP_DNS_ROUTER"

echo ""
echo "Step 2: Configuring emulator container to route ALL traffic through DNS server..."

# Setup iptables in the emulator container to route all traffic through DNS server
SETUP_EMU_ROUTING=$(cat <<EOF
#!/bin/bash
echo "Configuring routing in emulator container..."

# Get current default gateway
CURRENT_GW=\$(ip route | grep default | awk '{print \$3}')
echo "Current default gateway: \$CURRENT_GW"

# Flush existing iptables rules
iptables -F 2>/dev/null || true
iptables -t nat -F 2>/dev/null || true
iptables -t mangle -F 2>/dev/null || true

# Delete existing default route and add new one through DNS server
ip route del default 2>/dev/null || true
ip route add default via ${DNS_IP}

echo "New default gateway: ${DNS_IP}"
echo ""
echo "Current routing table:"
ip route

# Verify connectivity through new gateway
echo ""
echo "Testing connectivity through DNS server gateway..."
ping -c 1 ${DNS_IP} > /dev/null 2>&1 && echo "  ✓ Can reach DNS server" || echo "  ✗ Cannot reach DNS server"
ping -c 1 8.8.8.8 > /dev/null 2>&1 && echo "  ✓ Can reach internet (8.8.8.8)" || echo "  ✗ Cannot reach internet"
EOF
)

docker exec --privileged ${CONTAINER_NAME} /bin/bash -c "$SETUP_EMU_ROUTING"

echo ""
echo "Step 3: Verifying traffic redirection..."

# Test that traffic goes through DNS server
echo "Testing traffic flow..."

# Capture a few packets on DNS server to verify traffic is flowing through it
TEST_RESULT=$(docker exec ${DNS_CONTAINER} timeout 3 tcpdump -i eth0 -c 5 host ${EMU_IP} 2>&1 &
sleep 1
docker exec ${CONTAINER_NAME} ping -c 2 8.8.8.8 > /dev/null 2>&1
sleep 2
echo "done")

echo ""
echo "Step 4: Verifying tcpdump is available in DNS server..."

# Verify tcpdump is available
TCPDUMP_CHECK=$(docker exec ${DNS_CONTAINER} which tcpdump 2>/dev/null)
if [ -n "$TCPDUMP_CHECK" ]; then
    echo "  ✓ tcpdump found at: $TCPDUMP_CHECK"
else
    echo "  ✗ tcpdump not found in DNS server container"
    echo "    Please rebuild the container: docker-compose up -d --build"
fi

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Traffic redirect setup complete!"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""
echo "  ALL traffic from the emulator container now routes through:"
echo "    ${DNS_IP} (dns_server container)"
echo ""
echo "  The DNS server container can now capture:"
echo "    • ALL HTTP/HTTPS traffic"
echo "    • ALL DNS queries (port 53 UDP/TCP)"
echo "    • ALL DoT queries (port 853 TCP)"
echo "    • ALL other network traffic"
echo ""
echo "  To manually start a capture on the DNS server:"
echo "    docker exec dns_server tcpdump -i eth0 host ${EMU_IP} -w /captures/all_traffic.pcap"
echo ""
echo "  Next steps:"
echo "    1. Run: ./force-private-dns.sh"
echo "    2. Run: ./installation_and_traffic_capture.sh <app_name>"
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
