#!/bin/bash
set -e

POLICY_FILE="./firewall_policy.json"
LOG_FILE="./logs/vpcctl.log"

# Simple logging
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

# -----------------------------
# Create VPC
# -----------------------------
create_vpc() {
    local vpc_name=$1
    local cidr=$2
    
    if [ -z "$vpc_name" ] || [ -z "$cidr" ]; then
        echo "Usage: create_vpc <vpc_name> <cidr>"
        echo "Example: create_vpc vpc1 10.0.0.0/16"
        exit 1
    fi
    
    local bridge="${vpc_name}-bridge"
    local base_ip=$(echo "$cidr" | cut -d'/' -f1 | awk -F'.' '{print $1"."$2}')
    local gateway_ip="${base_ip}.0.1"

    if ip link show "$bridge" >/dev/null 2>&1; then
        log "ERROR: VPC $vpc_name already exists!"
        return 1
    fi

    # Create bridge
    sudo ip link add name "$bridge" type bridge
    sudo ip addr add "$gateway_ip/16" dev "$bridge"
    sudo ip link set "$bridge" up
    
    # Enable IP forwarding
    sudo sysctl -w net.ipv4.ip_forward=1 > /dev/null

    log "SUCCESS: VPC '$vpc_name' created (bridge: $bridge, gateway: $gateway_ip)"
}

# -----------------------------
# Add subnet to VPC
# -----------------------------
add_subnet() {
    local vpc_name=$1
    local subnet_name=$2
    local cidr=$3
    local type=$4  # public or private

    if [ -z "$vpc_name" ] || [ -z "$subnet_name" ] || [ -z "$cidr" ] || [ -z "$type" ]; then
        echo "Usage: add_subnet <vpc_name> <subnet_name> <cidr> <public|private>"
        echo "Example: add_subnet vpc1 public 10.0.1.0/24 public"
        exit 1
    fi

    local ns="${vpc_name}-${subnet_name}"
    local bridge="${vpc_name}-bridge"
    local veth_host="${vpc_name}-${subnet_name}-h"
    local veth_ns="${vpc_name}-${subnet_name}-n"
    
    # Extract IPs from CIDR
    local subnet_ip=$(echo "$cidr" | cut -d'/' -f1 | awk -F'.' '{print $1"."$2"."$3".1"}')
    local gateway_ip=$(echo "$cidr" | cut -d'/' -f1 | awk -F'.' '{print $1"."$2"."$3".254"}')

    if ip netns list | grep -qw "$ns"; then
        log "ERROR: Subnet $subnet_name already exists in VPC $vpc_name!"
        return 1
    fi

    if ! ip link show "$bridge" >/dev/null 2>&1; then
        log "ERROR: VPC $vpc_name does not exist! Create it first."
        return 1
    fi

    # Create network namespace
    sudo ip netns add "$ns"
    
    # Create veth pair
    sudo ip link add "$veth_host" type veth peer name "$veth_ns"
    sudo ip link set "$veth_ns" netns "$ns"
    sudo ip link set "$veth_host" master "$bridge"
    sudo ip link set "$veth_host" up

    # Configure namespace
    sudo ip netns exec "$ns" ip addr add "$subnet_ip/24" dev "$veth_ns"
    sudo ip netns exec "$ns" ip link set "$veth_ns" up
    sudo ip netns exec "$ns" ip link set lo up
    sudo ip netns exec "$ns" ip route add default via "$gateway_ip"
    
    # Add gateway IP to bridge if not already present
    if ! ip addr show dev "$bridge" | grep -qw "$gateway_ip"; then
        sudo ip addr add "$gateway_ip/24" dev "$bridge"
    else
        log "Gateway IP $gateway_ip already exists on bridge $bridge"
    fi

    # Enable NAT for public subnets
    if [ "$type" == "public" ]; then
        enable_nat "$cidr"
    fi

    # Apply firewall rules
    apply_firewall "$ns" "$cidr"

    log "SUCCESS: Subnet '$subnet_name' ($type) added to VPC '$vpc_name' (IP: $subnet_ip, Gateway: $gateway_ip)"
}

# -----------------------------
# Enable NAT
# -----------------------------
enable_nat() {
    local cidr=$1
    local iface=$(ip route | grep '^default' | awk '{print $5}')
    
    sudo iptables -t nat -C POSTROUTING -s "$cidr" -o "$iface" -j MASQUERADE 2>/dev/null || \
        sudo iptables -t nat -A POSTROUTING -s "$cidr" -o "$iface" -j MASQUERADE
    
    log "NAT enabled for $cidr via $iface"
}

# -----------------------------
# Apply firewall rules
# -----------------------------
apply_firewall() {
    local ns=$1
    local cidr=$2

    if [ ! -f "$POLICY_FILE" ]; then
        return
    fi

    local subnet_rules=$(jq -c ".[] | select(.subnet==\"$cidr\")" "$POLICY_FILE" 2>/dev/null)
    
    if [ -z "$subnet_rules" ]; then
        return
    fi

    echo "$subnet_rules" | while read -r rule; do
        echo "$rule" | jq -c '.ingress[]' 2>/dev/null | while read -r ingress; do
            local port=$(echo "$ingress" | jq -r '.port')
            local proto=$(echo "$ingress" | jq -r '.protocol')
            local action=$(echo "$ingress" | jq -r '.action')

            if [ "$action" == "allow" ]; then
                sudo ip netns exec "$ns" iptables -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || \
                sudo ip netns exec "$ns" iptables -A INPUT -p "$proto" --dport "$port" -j ACCEPT
                log "Firewall: ALLOW $proto/$port on $cidr"
            else
                sudo ip netns exec "$ns" iptables -C INPUT -p "$proto" --dport "$port" -j DROP 2>/dev/null || \
                sudo ip netns exec "$ns" iptables -A INPUT -p "$proto" --dport "$port" -j DROP
                log "Firewall: DROP $proto/$port on $cidr"
            fi
        done
    done
}

# -----------------------------
# List VPCs
# -----------------------------
list_vpcs() {
    echo ""
    echo "========== Active VPCs =========="
    ip link show type bridge | grep -o '[^ ]*-bridge' | sed 's/-bridge//' | while read vpc; do
        local bridge="${vpc}-bridge"
        local ips=$(ip -o -f inet addr show "$bridge" | awk '{print $4}' | tr '\n' ' ')
        echo "VPC: $vpc (Bridge: $bridge)"
        echo "  Gateway IPs: $ips"
        echo "  Subnets:"
        ip netns list | grep "^${vpc}-" | while read ns _; do
            local subnet_name=${ns#${vpc}-}
            local ip=$(sudo ip netns exec "$ns" ip -o -f inet addr show 2>/dev/null | grep -v '127.0.0.1' | awk '{print $4}' | head -1)
            echo "    - $subnet_name ($ip)"
        done
        echo ""
    done
}

# -----------------------------
# Deploy web server
# -----------------------------
deploy_webserver() {
    local vpc_name=$1
    local subnet_name=$2
    local port=$3

    if [ -z "$vpc_name" ] || [ -z "$subnet_name" ] || [ -z "$port" ]; then
        echo "Usage: deploy_webserver <vpc_name> <subnet_name> <port>"
        echo "Example: deploy_webserver vpc1 public 8080"
        exit 1
    fi

    local ns="${vpc_name}-${subnet_name}"

    if ! ip netns list | grep -qw "$ns"; then
        log "ERROR: Subnet $ns does not exist!"
        return 1
    fi

    # Create web content directory
    local www_dir="/tmp/${ns}-www"
    mkdir -p "$www_dir"

    # Get subnet IP
    local subnet_ip=$(sudo ip netns exec "$ns" ip -o -f inet addr show 2>/dev/null | grep -v '127.0.0.1' | awk '{print $4}' | cut -d'/' -f1 | head -1)

    # Create a nice HTML page
    cat > "$www_dir/index.html" << EOF
<!DOCTYPE html>
<html>
<head>
    <title>${ns} Server</title>
    <style>
        body {
            font-family: Arial, sans-serif;
            max-width: 800px;
            margin: 50px auto;
            padding: 20px;
            background: linear-gradient(135deg, #667eea 0%, #764ba2 100%);
            color: white;
        }
        .card {
            background: rgba(255,255,255,0.1);
            padding: 30px;
            border-radius: 15px;
            backdrop-filter: blur(10px);
            box-shadow: 0 8px 32px rgba(0,0,0,0.3);
        }
        h1 { margin: 0 0 20px 0; font-size: 2.5em; }
        .badge {
            display: inline-block;
            background: #10b981;
            padding: 8px 20px;
            border-radius: 20px;
            font-size: 0.9em;
            margin: 10px 5px 20px 0;
            font-weight: bold;
        }
        .info {
            background: rgba(0,0,0,0.2);
            padding: 20px;
            border-radius: 10px;
            margin: 20px 0;
        }
        .info p { margin: 10px 0; }
        strong { color: #60a5fa; }
    </style>
</head>
<body>
    <div class="card">
        <h1>Web Server Running</h1>
        <span class="badge">✓ ACTIVE</span>
        
        <div class="info">
            <p><strong>VPC:</strong> ${vpc_name}</p>
            <p><strong>Subnet:</strong> ${subnet_name}</p>
            <p><strong>IP Address:</strong> ${subnet_ip}</p>
            <p><strong>Port:</strong> ${port}</p>
            <p><strong>Namespace:</strong> ${ns}</p>
        </div>
        
        <h3>Server Info:</h3>
        <ul>
            <li>Server is running in isolated network namespace</li>
            <li>Part of VPC: ${vpc_name}</li>
            <li>Access via: http://${subnet_ip}:${port}</li>
        </ul>
    </div>
</body>
</html>
EOF

    log "Starting web server in $ns on port $port..."
    # FIXED: Bind to 0.0.0.0 to accept connections from other namespaces
    sudo ip netns exec "$ns" python3 -m http.server "$port" --bind 0.0.0.0 --directory "$www_dir" > /tmp/${ns}.log 2>&1 &
    local pid=$!
    echo $pid > /tmp/${ns}.pid
    sleep 2  # Give it more time to start
    
    if ps -p $pid > /dev/null 2>&1; then
        log "SUCCESS: Web server running in $ns (PID: $pid, http://$subnet_ip:$port)"
    else
        log "ERROR: Failed to start web server. Check /tmp/${ns}.log"
        cat /tmp/${ns}.log
        return 1
    fi
}

# -----------------------------
# Test connectivity (ping)
# -----------------------------
test_connectivity() {
    local src_ns=$1
    local dest_ip=$2

    if [ -z "$src_ns" ] || [ -z "$dest_ip" ]; then
        echo "Usage: test_connectivity <source_namespace> <destination_ip>"
        echo "Example: test_connectivity vpc1-public 10.0.2.1"
        exit 1
    fi

    log "Testing ping from $src_ns to $dest_ip..."
    if sudo ip netns exec "$src_ns" ping -c 3 -W 2 "$dest_ip" > /dev/null 2>&1; then
        log "SUCCESS: $src_ns can reach $dest_ip"
        return 0
    else
        log "FAILED: $src_ns cannot reach $dest_ip"
        return 1
    fi
}

# -----------------------------
# Test internet access
# -----------------------------
test_internet() {
    local vpc_name=$1
    local subnet_name=$2

    if [ -z "$vpc_name" ] || [ -z "$subnet_name" ]; then
        echo "Usage: test_internet <vpc_name> <subnet_name>"
        echo "Example: test_internet vpc1 public"
        exit 1
    fi

    local ns="${vpc_name}-${subnet_name}"

    if ! ip netns list | grep -qw "$ns"; then
        log "ERROR: Subnet $ns does not exist!"
        return 1
    fi

    log "Testing internet from $ns (ping 8.8.8.8)..."
    if sudo ip netns exec "$ns" ping -c 3 -W 2 8.8.8.8 > /dev/null 2>&1; then
        log "SUCCESS: $ns has internet access"
        return 0
    else
        log "BLOCKED: $ns has no internet (expected for private subnets)"
        return 1
    fi
}

# -----------------------------
# Test HTTP access
# -----------------------------
test_http() {
    local src_ns=$1
    local dest_ip=$2
    local port=$3

    if [ -z "$src_ns" ] || [ -z "$dest_ip" ] || [ -z "$port" ]; then
        echo "Usage: test_http <source_namespace> <destination_ip> <port>"
        echo "Example: test_http vpc1-private 10.0.1.1 8080"
        exit 1
    fi

    log "Testing HTTP from $src_ns to $dest_ip:$port..."
    if sudo ip netns exec "$src_ns" curl -s --max-time 3 "http://$dest_ip:$port" > /dev/null 2>&1; then
        log "SUCCESS: HTTP to $dest_ip:$port works"
        return 0
    else
        log "FAILED: Cannot reach $dest_ip:$port"
        return 1
    fi
}

# -----------------------------
# Test port
# -----------------------------
test_port() {
    local src_ns=$1
    local dest_ip=$2
    local port=$3

    if [ -z "$src_ns" ] || [ -z "$dest_ip" ] || [ -z "$port" ]; then
        echo "Usage: test_port <source_namespace> <destination_ip> <port>"
        echo "Example: test_port vpc1-private 10.0.1.1 22"
        exit 1
    fi

    log "Testing port $port from $src_ns to $dest_ip..."
    if sudo ip netns exec "$src_ns" nc -zv -w 2 "$dest_ip" "$port" 2>&1 | grep -q "succeeded"; then
        log "SUCCESS: Port $port is open on $dest_ip"
        return 0
    else
        log "BLOCKED: Port $port is closed/filtered on $dest_ip"
        return 1
    fi
}

# -----------------------------
# Show listening ports in namespace
# -----------------------------
show_ports() {
    local vpc_name=$1
    local subnet_name=$2

    if [ -z "$vpc_name" ] || [ -z "$subnet_name" ]; then
        echo "Usage: show_ports <vpc_name> <subnet_name>"
        echo "Example: show_ports vpc1 public"
        exit 1
    fi

    local ns="${vpc_name}-${subnet_name}"

    if ! ip netns list | grep -qw "$ns"; then
        log "ERROR: Subnet $ns does not exist!"
        return 1
    fi

    echo ""
    echo "Listening ports in $ns:"
    sudo ip netns exec "$ns" ss -tulpn
    echo ""
}

# -----------------------------
# Show firewall rules
# -----------------------------
show_firewall() {
    local vpc_name=$1
    local subnet_name=$2

    if [ -z "$vpc_name" ] || [ -z "$subnet_name" ]; then
        echo "Usage: show_firewall <vpc_name> <subnet_name>"
        echo "Example: show_firewall vpc1 public"
        exit 1
    fi

    local ns="${vpc_name}-${subnet_name}"

    if ! ip netns list | grep -qw "$ns"; then
        log "ERROR: Subnet $ns does not exist!"
        return 1
    fi

    echo ""
    echo "Firewall rules for $ns:"
    sudo ip netns exec "$ns" iptables -L -n -v
    echo ""
}

# -----------------------------
# VPC Peering 
# -----------------------------
peer_vpcs() {
    local vpc1=$1
    local vpc2=$2

    if [ -z "$vpc1" ] || [ -z "$vpc2" ]; then
        echo "Usage: peer_vpcs <vpc1_name> <vpc2_name>"
        echo "Example: peer_vpcs vpc1 vpc2"
        exit 1
    fi

    if ! ip link show "${vpc1}-bridge" >/dev/null 2>&1; then
        log "ERROR: VPC $vpc1 does not exist!"
        return 1
    fi
    if ! ip link show "${vpc2}-bridge" >/dev/null 2>&1; then
        log "ERROR: VPC $vpc2 does not exist!"
        return 1
    fi

    # Make peering names unique based on VPC names
    local peer1="peer-${vpc1:0:2}-${vpc2:0:2}-1"
    local peer2="peer-${vpc1:0:2}-${vpc2:0:2}-2"

    # Check if peering already exists
    if ip link show "$peer1" >/dev/null 2>&1; then
        log "WARNING: Peering between $vpc1 and $vpc2 already exists!"
        return 0
    fi

    log "Creating peering between $vpc1 and $vpc2..."

    # Create veth pair
    sudo ip link add "$peer1" type veth peer name "$peer2"
    sudo ip link set "$peer1" master "${vpc1}-bridge"
    sudo ip link set "$peer2" master "${vpc2}-bridge"
    sudo ip link set "$peer1" up
    sudo ip link set "$peer2" up

    # Get CIDR ranges
    local vpc1_cidr=$(ip -o -f inet addr show "${vpc1}-bridge" | head -1 | awk '{print $4}')
    local vpc2_cidr=$(ip -o -f inet addr show "${vpc2}-bridge" | head -1 | awk '{print $4}')
    local vpc1_gw=$(echo "$vpc1_cidr" | cut -d'/' -f1)
    local vpc2_gw=$(echo "$vpc2_cidr" | cut -d'/' -f1)

    # Add routes in all namespaces
    ip netns list | grep "^${vpc1}-" | awk '{print $1}' | while read ns; do
        sudo ip netns exec "$ns" ip route add "$vpc2_cidr" via "$vpc1_gw" 2>/dev/null || true
    done

    ip netns list | grep "^${vpc2}-" | awk '{print $1}' | while read ns; do
        sudo ip netns exec "$ns" ip route add "$vpc1_cidr" via "$vpc2_gw" 2>/dev/null || true
    done

    log "SUCCESS: VPCs '$vpc1' and '$vpc2' are now peered"
}

# -----------------------------
# Unpeer VPCs
# -----------------------------
unpeer_vpcs() {
    local vpc1=$1
    local vpc2=$2

    if [ -z "$vpc1" ] || [ -z "$vpc2" ]; then
        echo "Usage: unpeer_vpcs <vpc1_name> <vpc2_name>"
        echo "Example: unpeer_vpcs vpc1 vpc2"
        exit 1
    fi

    local peer1="peer-${vpc1:0:2}-${vpc2:0:2}-1"
    local peer2="peer-${vpc1:0:2}-${vpc2:0:2}-2"
    local peer1_alt="peer-${vpc2:0:2}-${vpc1:0:2}-1"

    # Try both directions
    if ip link show "$peer1" >/dev/null 2>&1; then
        sudo ip link del "$peer1"
        log "Deleted peering: $peer1"
    elif ip link show "$peer1_alt" >/dev/null 2>&1; then
        sudo ip link del "$peer1_alt"
        log "Deleted peering: $peer1_alt"
    else
        log "WARNING: No peering found between $vpc1 and $vpc2"
        return 1
    fi

    # Remove routes
    local vpc1_cidr=$(ip -o -f inet addr show "${vpc1}-bridge" | head -1 | awk '{print $4}')
    local vpc2_cidr=$(ip -o -f inet addr show "${vpc2}-bridge" | head -1 | awk '{print $4}')

    ip netns list | grep "^${vpc1}-" | awk '{print $1}' | while read ns; do
        sudo ip netns exec "$ns" ip route del "$vpc2_cidr" 2>/dev/null || true
    done

    ip netns list | grep "^${vpc2}-" | awk '{print $1}' | while read ns; do
        sudo ip netns exec "$ns" ip route del "$vpc1_cidr" 2>/dev/null || true
    done

    log "SUCCESS: VPCs '$vpc1' and '$vpc2' are now unpeered"
}

# -----------------------------
# Isolate VPCs (block traffic between them)
# -----------------------------
isolate_vpcs() {
    local vpc1=$1
    local vpc2=$2

    if [ -z "$vpc1" ] || [ -z "$vpc2" ]; then
        echo "Usage: isolate_vpcs <vpc1_name> <vpc2_name>"
        echo "Example: isolate_vpcs vpc1 vpc2"
        exit 1
    fi

    local bridge1="${vpc1}-bridge"
    local bridge2="${vpc2}-bridge"

    # Add DROP rules for forwarding between VPCs
    sudo iptables -C FORWARD -i "$bridge1" -o "$bridge2" -j DROP 2>/dev/null || \
        sudo iptables -A FORWARD -i "$bridge1" -o "$bridge2" -j DROP
    sudo iptables -C FORWARD -i "$bridge2" -o "$bridge1" -j DROP 2>/dev/null || \
        sudo iptables -A FORWARD -i "$bridge2" -o "$bridge1" -j DROP

    log "SUCCESS: VPCs '$vpc1' and '$vpc2' are now isolated"
}



# -----------------------------
# Delete VPC 
# -----------------------------
delete_vpc() {
    local vpc_name=$1

    if [ -z "$vpc_name" ]; then
        echo "Usage: delete_vpc <vpc_name>"
        echo "Example: delete_vpc vpc1"
        exit 1
    fi

    local bridge="${vpc_name}-bridge"

    if ! ip link show "$bridge" >/dev/null 2>&1; then
        log "ERROR: VPC $vpc_name does not exist!"
        return 1
    fi

    log "Deleting VPC '$vpc_name'..."

    # Stop web servers
    for pidfile in /tmp/${vpc_name}-*.pid; do
        if [ -f "$pidfile" ]; then
            sudo kill $(cat "$pidfile") 2>/dev/null || true
            rm -f "$pidfile"
        fi
    done

    # Delete peering links (both directions)
    ip link show | grep "peer-${vpc_name}" | awk -F: '{print $2}' | awk '{print $1}' | while read peer; do
        sudo ip link del "$peer" 2>/dev/null || true
        log "Deleted peering link: $peer"
    done

    # Delete namespaces
    ip netns list | grep "^${vpc_name}-" | awk '{print $1}' | while read ns; do
        sudo ip netns del "$ns" 2>/dev/null || true
        log "Deleted subnet: $ns"
    done

    # Delete bridge
    sudo ip link del "$bridge" 2>/dev/null || true

    log "SUCCESS: VPC '$vpc_name' deleted"
}

# -----------------------------
# Cleanup everything 
# -----------------------------
cleanup() {
    log "Starting full cleanup..."

    # Stop all web servers
    for pidfile in /tmp/*.pid; do
        if [ -f "$pidfile" ]; then
            sudo kill $(cat "$pidfile") 2>/dev/null || true
            rm -f "$pidfile"
        fi
    done

    # Remove web content directories
    rm -rf /tmp/*-www

    # Delete all peering links
    ip link show | grep "peer-" | awk -F: '{print $2}' | awk '{print $1}' | while read peer; do
        sudo ip link del "$peer" 2>/dev/null || true
        log "Deleted peering link: $peer"
    done

    # Delete all namespaces
    ip netns list | awk '{print $1}' | while read ns; do
        sudo ip netns del "$ns" 2>/dev/null || true
    done

    # Delete all bridges
    ip link show type bridge | grep -o '[^ ]*-bridge' | while read br; do
        sudo ip link del "$br" 2>/dev/null || true
    done

    # Flush iptables
    sudo iptables -F
    sudo iptables -t nat -F

    log "SUCCESS: Full cleanup complete!"
}

# -----------------------------
# Usage
# -----------------------------
usage() {
    cat << EOF

VPC Control Tool (vpcctl) - Manage Virtual Private Clouds on Linux

Usage: sudo $0 <command> [arguments]

VPC Management:
  create_vpc <vpc_name> <cidr>
      Example: sudo $0 create_vpc vpc1 10.0.0.0/16

  add_subnet <vpc_name> <subnet_name> <cidr> <public|private>
      Example: sudo $0 add_subnet vpc1 public 10.0.1.0/24 public

  list_vpcs
      List all VPCs and subnets

  delete_vpc <vpc_name>
      Example: sudo $0 delete_vpc vpc1

  cleanup
      Delete all VPCs and resources

Application:
  deploy_webserver <vpc_name> <subnet_name> <port>
      Example: sudo $0 deploy_webserver vpc1 public 8080

  show_ports <vpc_name> <subnet_name>
      Show listening ports (like ss -tulpn)

Testing:
  test_connectivity <source_namespace> <destination_ip>
      Example: sudo $0 test_connectivity vpc1-public 10.0.2.1

  test_internet <vpc_name> <subnet_name>
      Example: sudo $0 test_internet vpc1 public

  test_http <source_namespace> <destination_ip> <port>
      Example: sudo $0 test_http vpc1-private 10.0.1.1 8080

  test_port <source_namespace> <destination_ip> <port>
      Test specific port with netcat
      Example: sudo $0 test_port vpc1-private 10.0.1.1 22

  show_firewall <vpc_name> <subnet_name>
      Show iptables rules

VPC Peering & Isolation:
  peer_vpcs <vpc1_name> <vpc2_name>
      Example: sudo $0 peer_vpcs vpc1 vpc2

  unpeer_vpcs <vpc1_name> <vpc2_name>
      Remove peering between VPCs
      Example: sudo $0 unpeer_vpcs vpc1 vpc2

  isolate_vpcs <vpc1_name> <vpc2_name>
      Block traffic between VPCs
      Example: sudo $0 isolate_vpcs vpc1 vpc2

Logs: $LOG_FILE

EOF
    exit 1
}

# -----------------------------
# Main
# -----------------------------
if [ "$EUID" -ne 0 ]; then
    echo "ERROR: Run with sudo!"
    exit 1
fi

mkdir -p "$(dirname "$LOG_FILE")"

case $1 in
    create_vpc) create_vpc "$2" "$3" ;;
    add_subnet) add_subnet "$2" "$3" "$4" "$5" ;;
    deploy_webserver) deploy_webserver "$2" "$3" "$4" ;;
    test_connectivity) test_connectivity "$2" "$3" ;;
    test_internet) test_internet "$2" "$3" ;;
    test_http) test_http "$2" "$3" "$4" ;;
    test_port) test_port "$2" "$3" "$4" ;;
    show_ports) show_ports "$2" "$3" ;;
    show_firewall) show_firewall "$2" "$3" ;;
    peer_vpcs) peer_vpcs "$2" "$3" ;;
    unpeer_vpcs) unpeer_vpcs "$2" "$3" ;;
    isolate_vpcs) isolate_vpcs "$2" "$3" ;;
    list_vpcs) list_vpcs ;;
    delete_vpc) delete_vpc "$2" ;;
    cleanup) cleanup ;;
    *) usage ;;
esac