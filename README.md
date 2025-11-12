# VPC Control Tool (vpcctl)

A command-line tool to create and manage Virtual Private Clouds (VPCs) on Linux using network namespaces, bridges, and iptables.

## Features

- Create isolated VPCs with multiple subnets
- Public subnets with NAT (internet access)
- Private subnets (no internet access)
- VPC isolation (VPCs cannot communicate by default)
- VPC peering (connect VPCs when needed)
- Firewall rules with JSON policy
- Deploy and test web servers

## Quick Start

### 1. Make Scripts Executable
```bash
chmod +x vpcctl.sh run-vpcctl-script.sh
```

### 2. Run the Demo
```bash
sudo ./run-vpcctl-script.sh
```

This will:
- Create 2 VPCs with public and private subnets
- Deploy web servers in each subnet
- Test connectivity within VPCs
- Test NAT gateway (internet access)
- Test VPC isolation
- Test VPC peering
- Show all results

## Manual Usage

### Create VPC Infrastructure
```bash
# Create VPC
sudo ./vpcctl.sh create_vpc vpc1 10.0.0.0/16

# Add public subnet (with internet)
sudo ./vpcctl.sh add_subnet vpc1 public 10.0.1.0/24 public

# Add private subnet (no internet)
sudo ./vpcctl.sh add_subnet vpc1 private 10.0.2.0/24 private
```

### Deploy Applications
```bash
# Deploy web server
sudo ./vpcctl.sh deploy_webserver vpc1 public 8080

# Check it's running
sudo ./vpcctl.sh show_ports vpc1 public
```

### Test Connectivity
```bash
# Test within same VPC
sudo ./vpcctl.sh test_connectivity vpc1-public 10.0.2.1

# Test internet access
sudo ./vpcctl.sh test_internet vpc1 public

# Test HTTP
sudo ./vpcctl.sh test_http vpc1-public 10.0.2.1 8080
```

### VPC Isolation & Peering
```bash
# Isolate VPCs
sudo ./vpcctl.sh isolate_vpcs vpc1 vpc2

# Test (should fail)
sudo ./vpcctl.sh test_connectivity vpc1-public 172.16.1.1

# Peer VPCs
sudo ./vpcctl.sh peer_vpcs vpc1 vpc2

# Test again (should work)
sudo ./vpcctl.sh test_connectivity vpc1-public 172.16.1.1

# Remove peering
sudo ./vpcctl.sh unpeer_vpcs vpc1 vpc2
```

### View Infrastructure
```bash
# List all VPCs
sudo ./vpcctl.sh list_vpcs

# Show isolation rules
sudo ./vpcctl.sh show_isolation
```

### Cleanup
```bash
# Delete everything
sudo ./vpcctl.sh cleanup
```

## Accessing Web Servers

Web servers run inside isolated namespaces. Access them from within the VPC:

```bash
# From within VPC namespace
sudo ip netns exec vpc1-public curl http://10.0.1.1:8080

# Or use the test command
sudo ./vpcctl.sh test_http vpc1-public 10.0.1.1 8080
```

To access from your host machine, use port forwarding:
```bash
sudo iptables -t nat -A PREROUTING -p tcp --dport 8081 -j DNAT --to-destination 10.0.1.1:8080
curl http://localhost:8081
```

## Firewall Rules (Optional)

Create `firewall_policy.json`:
```json
[
  {
    "subnet": "10.0.1.0/24",
    "ingress": [
      {"port": 22, "protocol": "tcp", "action": "deny"},
      {"port": 8080, "protocol": "tcp", "action": "allow"}
    ]
  }
]
```

Rules are automatically applied when you create subnets.

## Requirements

- Linux system with root access
- `ip` command (iproute2)
- `iptables`
- `jq` (for firewall policies)
- `python3` (for web servers)
- `netcat` (for port testing)

## Architecture

```
VPC1 (10.0.0.0/16)
├── Bridge (vpc1-bridge)
├── Public Subnet (10.0.1.0/24)
│   └── NAT → Internet
└── Private Subnet (10.0.2.0/24)
    └── No Internet

VPC2 (172.16.0.0/16)
├── Bridge (vpc2-bridge)
├── Public Subnet (172.16.1.0/24)
│   └── NAT → Internet
└── Private Subnet (172.16.2.0/24)
    └── No Internet
```

## Troubleshooting

### Peering doesn't work
```bash
# Debug peering
sudo ./vpcctl.sh debug_peering vpc1 vpc2

# Check isolation rules
sudo ./vpcctl.sh show_isolation
```

### Web server not accessible
```bash
# Check if it's running
sudo ./vpcctl.sh show_ports vpc1 public

# Check logs
tail -f /tmp/vpc1-public.log

# Test from within namespace
sudo ip netns exec vpc1-public curl http://10.0.1.1:8080
```

### Clean slate
```bash
sudo ./vpcctl.sh cleanup
# Restart
```

## Logs

All operations are logged to `/var/log/vpcctl.log`
```bash
tail -f /var/log/vpcctl.log
```

## Conclusion

This is a DevOps learning project for understanding VPC concepts using Linux networking primitives.