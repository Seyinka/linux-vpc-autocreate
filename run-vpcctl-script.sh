#!/bin/bash

echo "=========================================="
echo "  VPC Project - Complete Demo"
echo "=========================================="
echo ""

# Cleanup first
echo "Step 0: Cleaning up any existing resources..."
sudo ./vpcctl.sh cleanup
sleep 2
echo ""

# ========================================
# Part 1: Create VPC Infrastructure
# ========================================
echo "=========================================="
echo "Part 1: VPC Infrastructure Setup"
echo "=========================================="
echo ""

echo "Creating VPC1 (10.0.0.0/16)..."
sudo ./vpcctl.sh create_vpc vpc1 10.0.0.0/16
sleep 1

echo "Adding public subnet to VPC1..."
sudo ./vpcctl.sh add_subnet vpc1 public 10.0.1.0/24 public
sleep 1

echo "Adding private subnet to VPC1..."
sudo ./vpcctl.sh add_subnet vpc1 private 10.0.2.0/24 private
sleep 1

echo ""
echo "Creating VPC2 (172.16.0.0/16)..."
sudo ./vpcctl.sh create_vpc vpc2 172.16.0.0/16
sleep 1

echo "Adding public subnet to VPC2..."
sudo ./vpcctl.sh add_subnet vpc2 public 172.16.1.0/24 public
sleep 1

echo "Adding private subnet to VPC2..."
sudo ./vpcctl.sh add_subnet vpc2 private 172.16.2.0/24 private
sleep 1

# ========================================
# Part 2: Deploy Applications
# ========================================
echo ""
echo "=========================================="
echo "Part 2: Deploying Web Servers"
echo "=========================================="
echo ""

echo "Deploying web server in VPC1 public subnet (port 8080)..."
sudo ./vpcctl.sh deploy_webserver vpc1 public 8080
sleep 2

echo "Deploying web server in VPC1 private subnet (port 9090)..."
sudo ./vpcctl.sh deploy_webserver vpc1 private 9090
sleep 2

echo "Deploying web server in VPC2 public subnet (port 8080)..."
sudo ./vpcctl.sh deploy_webserver vpc2 public 8080
sleep 2

echo "Deploying web server in VPC2 private subnet (port 9090)..."
sudo ./vpcctl.sh deploy_webserver vpc2 private 9090
sleep 2

# ========================================
# Part 3: Test Within Same VPC
# ========================================
echo ""
echo "=========================================="
echo "Part 3: Testing Within Same VPC"
echo "=========================================="
echo "These should ALL work - subnets within same VPC can communicate"
echo ""

echo "Test 1: Public to Private subnet (VPC1)"
sudo ./vpcctl.sh test_connectivity vpc1-public 10.0.2.1
echo ""

echo "Test 2: Private to Public subnet (VPC1)"
sudo ./vpcctl.sh test_connectivity vpc1-private 10.0.1.1
echo ""

echo "Test 3: HTTP access from private to public (VPC1)"
sudo ./vpcctl.sh test_http vpc1-private 10.0.1.1 8080
echo ""

echo "Test 4: HTTP access from public to private (VPC1)"
sudo ./vpcctl.sh test_http vpc1-public 10.0.2.1 9090
echo ""

echo "Test 5: Public to Private subnet (VPC2)"
sudo ./vpcctl.sh test_connectivity vpc2-public 172.16.2.1
echo ""

# ========================================
# Part 4: Test NAT Gateway
# ========================================
echo ""
echo "=========================================="
echo "Part 4: Testing NAT Gateway (Internet Access)"
echo "=========================================="
echo ""

echo "Test 6: Public subnet internet access (VPC1 - should work)"
sudo ./vpcctl.sh test_internet vpc1 public
echo ""

echo "Test 7: Private subnet internet access (VPC1 - should be blocked)"
if sudo ./vpcctl.sh test_internet vpc1 private 2>&1 | grep -q "SUCCESS"; then
    echo "WARNING: Private subnet has internet access"
else
    echo "EXPECTED: Private subnet blocked from internet"
fi
echo ""

echo "Test 8: Public subnet internet access (VPC2 - should work)"
sudo ./vpcctl.sh test_internet vpc2 public
echo ""

# ========================================
# Part 5: Test VPC Isolation (BEFORE Peering)
# ========================================
echo ""
echo "=========================================="
echo "Part 5: Testing VPC Isolation"
echo "=========================================="
echo "VPCs should be isolated BY DEFAULT (cannot communicate)"
echo ""

echo "Applying explicit isolation between VPC1 and VPC2..."
sudo ./vpcctl.sh isolate_vpcs vpc1 vpc2
echo ""

echo "Test 9: VPC1 to VPC2 communication (should FAIL - isolated)"
if timeout 5 sudo ./vpcctl.sh test_connectivity vpc1-public 172.16.1.1 2>&1 | grep -q "SUCCESS"; then
    echo "FAILED TEST: VPCs can communicate (isolation not working)"
else
    echo "PASSED: VPCs are properly isolated"
fi
echo ""

echo "Test 10: VPC2 to VPC1 communication (should FAIL - isolated)"
if timeout 5 sudo ./vpcctl.sh test_connectivity vpc2-public 10.0.1.1 2>&1 | grep -q "SUCCESS"; then
    echo "FAILED TEST: VPCs can communicate (isolation not working)"
else
    echo "PASSED: VPCs are properly isolated"
fi
echo ""

echo "Test 11: HTTP across isolated VPCs (should FAIL)"
if timeout 5 sudo ./vpcctl.sh test_http vpc1-public 172.16.1.1 8080 2>&1 | grep -q "SUCCESS"; then
    echo "FAILED TEST: HTTP works across isolated VPCs"
else
    echo "PASSED: HTTP blocked between isolated VPCs"
fi
echo ""

# Show isolation rules
echo "Current isolation rules:"
sudo ./vpcctl.sh show_isolation
echo ""

# ========================================
# Part 6: Test VPC Peering (JOIN VPCs)
# ========================================
echo ""
echo "=========================================="
echo "Part 6: Testing VPC Peering"
echo "=========================================="
echo "Now we PEER the VPCs - this allows them to communicate"
echo ""

echo "Enabling peering between VPC1 and VPC2..."
sudo ./vpcctl.sh peer_vpcs vpc1 vpc2
sleep 2
echo ""

echo "Test 12: VPC1 to VPC2 AFTER peering (should work now)"
sudo ./vpcctl.sh test_connectivity vpc1-public 172.16.1.1
echo ""

echo "Test 13: VPC2 to VPC1 AFTER peering (should work now)"
sudo ./vpcctl.sh test_connectivity vpc2-public 10.0.1.1
echo ""

echo "Test 14: HTTP access across peered VPCs (VPC1 → VPC2)"
sudo ./vpcctl.sh test_http vpc1-public 172.16.1.1 8080
echo ""

echo "Test 15: HTTP access across peered VPCs (VPC2 → VPC1)"
sudo ./vpcctl.sh test_http vpc2-public 10.0.1.1 8080
echo ""

# Show isolation rules after peering
echo "Isolation rules after peering:"
sudo ./vpcctl.sh show_isolation
echo ""

# ========================================
# Part 7: Test Firewall Rules (if policy exists)
# ========================================
echo ""
echo "=========================================="
echo "Part 7: Testing Firewall Rules (Optional)"
echo "=========================================="
echo ""

if [ -f "./firewall_policy.json" ]; then
    echo "Firewall policy file found. Testing port blocking..."
    echo ""
    
    echo "Test 16: Testing SSH port (22) - should be blocked if in policy"
    if sudo ./vpcctl.sh test_port vpc1-private 10.0.1.1 22 2>&1 | grep -q "SUCCESS"; then
        echo "Port 22 is OPEN"
    else
        echo "✓ Port 22 is BLOCKED (as per policy)"
    fi
    echo ""
    
    echo "Test 17: Testing HTTP port (8080) - should work if allowed in policy"
    sudo ./vpcctl.sh test_port vpc1-private 10.0.1.1 8080
    echo ""
    
    echo "Firewall rules for VPC1 public subnet:"
    sudo ./vpcctl.sh show_firewall vpc1 public
else
    echo "No firewall policy file found (./firewall_policy.json)"
    echo "Skipping firewall tests"
    echo ""
    echo "To test firewall rules, create firewall_policy.json with:"
    cat << 'EOF'
[
  {
    "subnet": "10.0.1.0/24",
    "ingress": [
      {"port": 22, "protocol": "tcp", "action": "deny"},
      {"port": 8080, "protocol": "tcp", "action": "allow"}
    ]
  }
]
EOF
    echo ""
fi

# ========================================
# Part 8: Test Unpeering (Restore Isolation)
# ========================================
echo ""
echo "=========================================="
echo "Part 8: Testing VPC Unpeering"
echo "=========================================="
echo "Remove peering to restore isolation"
echo ""

echo "Removing peering between VPC1 and VPC2..."
sudo ./vpcctl.sh unpeer_vpcs vpc1 vpc2
sleep 2
echo ""

echo "Re-applying isolation..."
sudo ./vpcctl.sh isolate_vpcs vpc1 vpc2
echo ""

echo "Test 18: VPC1 to VPC2 AFTER unpeering (should FAIL - isolated again)"
if timeout 5 sudo ./vpcctl.sh test_connectivity vpc1-public 172.16.1.1 2>&1 | grep -q "SUCCESS"; then
    echo "WARNING: VPCs can still communicate after unpeering"
else
    echo "PASSED: VPCs are isolated again after unpeering"
fi
echo ""

# ========================================
# Part 9: Demonstrate Web Server Access
# ========================================
echo ""
echo "=========================================="
echo "Part 9: Web Server Access Demo"
echo "=========================================="
echo ""

echo "1. VPC1 Public subnet accessing its own web server:"
sudo ip netns exec vpc1-public curl -s http://10.0.1.1:8080 | head -n 5
echo ""

echo "2. VPC1 Public accessing VPC1 Private web server:"
sudo ip netns exec vpc1-public curl -s http://10.0.2.1:9090 | head -n 5
echo ""

echo "Note: To access from your host machine, use port forwarding:"
echo "  sudo iptables -t nat -A PREROUTING -p tcp --dport 8081 -j DNAT --to-destination 10.0.1.1:8080"
echo "  curl http://localhost:8081"
echo ""

# ========================================
# Part 10: Infrastructure Summary
# ========================================
echo ""
echo "=========================================="
echo "Part 10: Infrastructure Summary"
echo "=========================================="
sudo ./vpcctl.sh list_vpcs

echo ""
echo "Listening ports in VPC1 public subnet:"
sudo ./vpcctl.sh show_ports vpc1 public

# ========================================
# Summary
# ========================================
echo ""
echo "=========================================="
echo "  Complete Summary"
echo "=========================================="
echo ""
echo "Infrastructure created:"
echo "  - 2 VPCs (vpc1: 10.0.0.0/16, vpc2: 172.16.0.0/16)"
echo "  - 4 subnets (2 public, 2 private)"
echo "  - 4 web servers deployed and running"
echo ""
echo "Tests completed:"
echo "  - Intra-VPC communication (within same VPC)"
echo "  - NAT gateway (public subnets have internet)"
echo "  - Private subnet isolation (no internet)"
echo "  - VPC isolation (VPCs cannot communicate)"
echo "  - VPC peering (VPCs can communicate after peering)"
echo "  - VPC unpeering (isolation restored)"
echo ""
echo "Web servers are accessible from within VPC namespaces:"

echo ""
echo "Useful commands:"
echo "  View logs:        tail -f /var/log/vpcctl.log"
echo "  List VPCs:        sudo ./vpcctl.sh list_vpcs"
echo "  Show isolation:   sudo ./vpcctl.sh show_isolation"
echo "  Cleanup all:      sudo ./vpcctl.sh cleanup"
echo ""
echo "Note: VPCs remain running. Use 'sudo ./vpcctl.sh cleanup' when done."
echo ""