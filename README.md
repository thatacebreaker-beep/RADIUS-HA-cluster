# RADIUS-HA-Cluster (Dual FreeRADIUS + TLS Redis Cluster + Synthetic Monitoring)

A hardened, two-node High-Availability (HA) Docker Compose deployment for thatacebreaker-beep/RADIUS-EAP-IEEE8021X network authentication. Each node runs a dedicated FreeRADIUS/freeradius-server server, a TLS-enabled Redis Cluster node for shared EAP-TLS session resumption tickets, with a buildin thatacebreaker-beep/radiusmon-python (HTTP health-check endpoint for RADIUS EAP-TLS authentication (synthetic Authentication check)).

### Example Usage (Active / Passive Load Balancing)

This stack is designed for an active/passive load-balancing topology where Node 1 and Node 2 remain online continuously and replicate EAP-TLS session tickets (TLS-Session-Data) across the mutual-TLS Redis Cluster. All network infrastructure—such as managed switches, Wi-Fi access points, and upstream RADIUS proxies—points exclusively to the load balancer Virtual IP (192.168.10.100). Under normal operation, all 802.1X authentication traffic routes to Node 1. If Node 1 fails its synthetic radiusmon-python HTTP health check, the load balancer automatically fails over to Node 2, allowing clients to seamlessly resume cached TLS sessions without re-authenticating from scratch.

---

# Repository Structure

```text
/RADIUS-HA-cluster
├── certs/                       # (Git-ignored) PKI files & Docker secret files
│   ├── ca_chain.pem
│   ├── server.pem
│   ├── server.key
│   ├── client.pem
│   ├── client.key
│   ├── redis_secret.txt
│   └── radius_secret.txt
├── raddb/                       # FreeRADIUS configuration mounted read-only
│   ├── clients.conf             # (Git-ignored) clients.conf secret file
│   ├── mods-enabled/
│   │   ├── cache_tls            # Redis Cluster TLS cache driver config
│   │   └── eap                  # EAP-TLS config with external session cache
│   └── sites-enabled/
│       └── default              # Virtual server calling cache_tls on session load/store
├── radiusmon-python/            # Synthetic monitoring application files
│   ├── dockerfile
│   └── eapol_conf
├── Dockerfile                   # Custom FreeRADIUS image with freeradius-redis installed
├── docker-compose-node1.yml     # Stack definition for Node 1
├── docker-compose-node2.yml     # Stack definition for Node 2
└── .env                         # (Git-ignored) Node-specific environment variables
```

---

## Architecture Overview

| Service           | Node 1 (`192.168.10.11`)  | Node 2 (`192.168.10.12`)  | Purpose                                                                       |  |
|-------------------|---------------------------|---------------------------|-------------------------------------------------------------------------------|--|
| **FreeRADIUS**    | `RADIUS-EAP-IEEE8021X-1`  | `RADIUS-EAP-IEEE8021X-2`  | Certificate-only 802.1X authentication (`1812/udp`, `1813/udp`)               |  |
| **Redis Cluster** | `radius-sslcache-redis-1` | `radius-sslcache-redis-2` | Mutual-TLS Redis Cluster (`6379/tcp`, `16379/tcp`) sharing `TLS-Session-Data` |  |
| **Monitoring**    | `radiusmon-application-1` | `radiusmon-application-2` | Synthetic `eapol_test` health checks used for LB service control(`8082/tcp`)  |  |

---

### 1. Internal stack used Client monitoring Network (radius-service-net)

Each node creates an isolated custom Docker bridge network named radius-service-net (172.30.10.0/24) attached to RADIUS-EAP-IEEE8021X and radiusmon-application. This allows internal synthetic health checks and separate Docker Compose stacks on the same host to send RADIUS requests directly over the internal bridge without traversing the host LAN interface.

#### Required clients.conf Entry

Ensure the 172.30.10.0/24 subnet is registered in ./raddb/clients.conf on both nodes so FreeRADIUS accepts packets from radiusmon-application and any external containers joined to radius-service-net:

```nginx
client radius-service-net {
    ipaddr = 172.30.10.0/24
    shortname = radius-service-net
    secret = <radius-monitoring-shared-secret>
}
```

### 2. Connecting other External radius or monitoring Containers (external: true)

To allow a container in another docker-compose.yml stack on the same host to authenticate against FreeRADIUS, attach it to the external radius-service-net network and target the container hostname (RADIUS-EAP-IEEE8021X-1 on Node 1, or RADIUS-EAP-IEEE8021X-2 on Node 2) on UDP port 1812:

```yaml
networks:
  radius-service-net:
    external: true

services:
  external-radius-client:
    image: your-client-image:latest
    networks:
      - radius-service-net
    environment:
      RADIUS_HOST: RADIUS-EAP-IEEE8021X-1
      RADIUS_PORT: "1812"
```

### 3. Automated Stack & Redis Cluster Initialization (docker compose)

To ensure the TLS-encrypted Redis cluster is active before FreeRADIUS starts caching EAP-TLS sessions, the stack uses a one-shot redis-cluster-init container.

#### Stack Healthcheck & Startup Ordering (docker compose)

Each Redis node (radius-sslcache-redis-1 / -2) includes a built-in Docker healthcheck that verifies mTLS readiness by running redis-cli --tls ... ping every 10 seconds until it receives a PONG response.

#### Ordered Initialization

1. redis-cluster-init uses depends_on with condition: service_healthy
2. it waits until the local Redis TLS listener is actively responding
3. Then starts polling the peer node and running --cluster create.

#### Full Startup Chain:

1. radius-sslcache-redis starts and passes its mTLS healthcheck (healthy).
2. redis-cluster-init polls both nodes, verifies or creates the cluster, and exits (service_completed_successfully).
3. radius-eap-ieee8021x starts FreeRADIUS once the cluster is confirmed healthy.
4. radiusmon-application begins synthetic eapol_test health checks against FreeRADIUS.

#### Stack & Redis Cluster Initialization Order

```mermaid
flowchart TD
    START(["docker compose up -d"]) --> RD_START["1. radius-sslcache-redis Starts<br/>(mTLS Listener on :6379 / :16379)"]
    
    RD_START --> RD_HC{"2. Docker Healthcheck<br/>redis-cli --tls PING == PONG?"}
    RD_HC -- "Retry (10s)" --> RD_HC
    RD_HC -- "service_healthy" --> INIT_START["3. redis-cluster-init Starts<br/>(One-Shot Bootstrap Container)"]

    INIT_START --> POLL{"4. Poll Peer & Local Nodes<br/>Both Respond to mTLS PING?"}
    POLL -- "Sleep 2s" --> POLL
    POLL -- "Both Online" --> CHECK{"5. Check Cluster State<br/>cluster_state:ok?"}

    CHECK -- "No (First Boot)" --> CREATE["6a. Run --cluster create<br/>(--cluster-replicas 0)"]
    CREATE --> VERIFY["Verify cluster_state:ok"]
    CHECK -- "Yes (Restart)" --> VERIFY

    VERIFY --> INIT_EXIT(["7. redis-cluster-init Exits (Code 0)<br/>service_completed_successfully"])

    INIT_EXIT --> FR_START["8. RADIUS-EAP-IEEE8021X Starts<br/>(Connects to Redis Cluster Map)"]
    FR_START --> MON_START["9. radiusmon-application Starts<br/>(Begins Synthetic eapol_test Probes :8082)"]
```

#### Automated Stack & Redis Cluster Initialization code

```yaml
services:
  radius-sslcache-redis-1:
    ...
    <your-compose>
    ...
    healthcheck:
      test: ["CMD-SHELL", "redis-cli --tls --cacert /tls/ca_chain.pem --cert /tls/server.pem --key /tls/server.key --no-auth-warning -a $$(cat /run/secrets/redis_secret) -p $${REDIS_PORT} ping | grep -q PONG"]
      interval: 10s
      timeout: 5s
      retries: 5

  redis-cluster-init:
    ...
    <your-compose>
    ...  
    depends_on:
      - radius-sslcache-redis-1
    entrypoint: ["sh", "-c"]
    command:
      - |
        TLS="redis-cli --tls --cacert /tls/ca_chain.pem --cert /tls/server.pem --key /tls/server.key --no-auth-warning -a $$(cat /run/secrets/redis_secret)"
        until $$TLS -h "$$NODE_1_IP" -p "$$REDIS_PORT" ping && $$TLS -h "$$NODE_2_IP" -p "$$REDIS_PORT" ping; do sleep 2; done
        $$TLS -h "$$NODE_1_IP" -p "$$REDIS_PORT" cluster info | grep -q "cluster_state:ok" || \
          $$TLS --cluster create "$$NODE_1_IP:$$REDIS_PORT" "$$NODE_2_IP:$$REDIS_PORT" --cluster-replicas 0 --cluster-yes
        $$TLS -h "$$NODE_1_IP" -p "$$REDIS_PORT" cluster info | grep -q "cluster_state:ok"
    depends_on:
      radius-sslcache-redis-1:
        condition: service_healthy

  radius-eap-ieee8021x-1:
    ...
    <your-compose>
    ...  
    depends_on:
      redis-cluster-init:
        condition: service_completed_successfully

  radiusmon-application-1:
    ...
    <your-compose>
    ...  
    depends_on:
      - radius-eap-ieee8021x-1
```

#### How It Works

1. Wait for Nodes: Polls both cluster nodes over mTLS (ping) until both endpoints respond.
2. Idempotent Cluster Creation: Checks cluster info for cluster_state:ok. If the cluster is not yet initialized, it creates a 2-node primary cluster (--cluster-replicas 0). On subsequent stack restarts, it skips creation.
3. Health Verification: Re-checks cluster_state:ok and exits with code 0 only when the cluster is healthy.
4. Ordered Startup: FreeRADIUS (radius-eap-ieee8021x) uses depends_on with condition: service_completed_successfully on redis-cluster-init, preventing rlm_redis connection errors at boot.

---

#### Environment Variables

Configure the cluster endpoints in your .env file (defaults shown below):

| Variable             | Default         | Description                                        |
|----------------------|-----------------|----------------------------------------------------|
| `NODE_1_IP`          | `192.168.10.11` | Host IP of Redis Node 1                            |
| `NODE_2_IP`          | `192.168.10.12` | Host IP of Redis Node 2                            |
| `REDIS_CLUSTER_PORT` | `6379`          | TLS port used for Redis client and cluster traffic |

---

# 

# General Prerequisites

* Two Docker Hosts running Docker Engine & Docker Compose v2+ (e.g., 192.168.10.11 and 192.168.10.12).
* Shared DNS Record: Round-robin A record for redis-cluster.internal resolving to both 192.168.10.11 and 192.168.10.12.
* Firewall Rules:
  * Allow 1812/udp and 1813/udp from your Network Access Servers (switches/APs) and load balancer.
  * Allow 6379/tcp and 16379/tcp strictly between Node 1 and Node 2.
  * Allow 8082/tcp from your monitoring/reverse-proxy network.
* PKI Certificates (Unique per node):
  * ca_chain.pem: Full Certificate Authority chain.
  * server.pem & server.key: Server certificate & private key (must include DNS:radius-eap-cluster-vip.internal, DNS:redis-cluster.internal, node IP SANs, and both serverAuth + clientAuth EKUs).
  * client.pem & client.key: Client certificate & private key for radiusmon-application. (can be duplicated from node 1 to node 2)

---

## Redis Cluster DNS & TLS Requirements

Unlike FreeRADIUS (which sits behind the Citrix NetScaler VIP), the Redis Cluster must NOT be placed behind a load balancer. Redis Cluster uses a client-side smart-routing protocol (use_cluster_map = yes) where FreeRADIUS discovers the cluster topology (CLUSTER SLOTS) on startup and connects directly to each node's announced IP (--cluster-announce-ip) to read and write session keys.

### 1. Round-Robin DNS Record (redis-cluster.internal)

Configure two A records under the shared hostname redis-cluster.internal in your internal DNS server (or /etc/hosts on both Docker hosts) pointing to both node IPs:

```text
redis-cluster.internal.   IN  A   192.168.10.11
redis-cluster.internal.   IN  A   192.168.10.12
```

Both docker-compose-node1.yml and docker-compose-node2.yml by default include an extra_hosts block inside the RADIUS-EAP-IEEE8021X service that maps redis-cluster.internal directly to both node IPs inside the container's /etc/hosts, Remove it and update the stack to use DNS:

```yaml
dns:
   - ${DNS_SERVER_1:-192.168.10.1}
   - ${DNS_SERVER_2:-192.168.10.2}
```

* Bootstrap Seed Resilience: FreeRADIUS uses redis-cluster.internal as a seed endpoint when initializing its connection pool. Listing both IPs ensures FreeRADIUS can still discover the cluster map if either node is offline during a container restart.
* Direct Slot Routing: Once connected, FreeRADIUS routes keys directly to 192.168.10.11:6379 or 192.168.10.12:6379 based on Redis hash-slot ownership. Putting a VIP or proxy in front of Redis breaks MOVED redirections and causes TLS verification failures.

### 2. Pre-Configured extra_hosts (Optional Internal DNS)

Both docker-compose-node1.yml and docker-compose-node2.yml by default exnclude an extra_hosts block inside the RADIUS-EAP-IEEE8021X service that maps redis-cluster.internal directly to both node IPs inside the container's /etc/hosts:

```yaml
# extra_hosts:
  # - "redis-cluster.internal:192.168.10.11"
  # - "redis-cluster.internal:192.168.10.12"
```

* Zero External DNS Dependency: Because these static entries are injected at container startup, configuring round-robin A records in your internal DNS server or editing /etc/hosts on the Docker hosts is optional.
* Custom IP Note: If your nodes use IP addresses other than 192.168.10.11 and 192.168.10.12, update the two extra_hosts entries in both Compose files to match your host IPs.

### 3. Certificate SAN & EKU Requirements (server.pem)

Because mutual TLS (use_tls = yes and --tls-cluster yes) validates both the bootstrap hostname and the direct node IPs, certs/server.pem on both nodes additionaly must include beside a unique radius CN and a shared radius SAN (example: radius-eap-cluster-vip.internal):

* Common Name (CN):
  * Node 1: CN=RADIUS-EAP-IEEE8021X-1
  * Node 2: CN=RADIUS-EAP-IEEE8021X-2
* Subject Alternative Names (SANs):
  * DNS:redis-cluster.internal
  * DNS:radius-eap-cluster-vip.internal (used to pin down 802.1x configs, matching shared radiusservername pined to specific certificate usage on clients, does not need DNS entry)
  * IP:192.168.10.11
  * IP:192.168.10.12
* Extended Key Usage (EKU):
  * TLS Web Server Authentication (serverAuth)
  * TLS Web Client Authentication (clientAuth)

### 4. Verify DNS Resolution

Confirm both IPs resolve on each host before starting the stack:

```bash
getent hosts redis-cluster.internal
```

---

## Load Balancer Configuration & TLS Requirements

To distribute IEEE 802.1X traffic across Node 1 (192.168.10.11) and Node 2 (192.168.10.12) with automatic failover, auto switch-back, and synthetic health monitoring via radiusmon-application (:8082), apply the following CLI configuration on your Citrix NetScaler.

### General Load Balancer Prerequisites

* RADIUS VIP: Reserve a Virtual IP address for your Network Access Servers (switches/APs) to target (e.g., 192.168.10.100).
* Loadbalancer SNIP in clients.conf: Add your Loadbalancer Subnet IP (SNIP) to ./raddb/clients.conf - client radius-eap-service on both nodes so FreeRADIUS accepts proxied RADIUS requests from LB VIP Physical/VLAN network (for Citrix NetScaler SNIP, switches, and APs)\*\*\*\*
* Upstream radius-proxy SNIP in clients.conf: Add your radius-proxy Real-IP (SIP) to ./raddb/clients.conf - client radius-upstream-proxy on both nodes so FreeRADIUS accepts proxied RADIUS requests to upstream radius-proxy Real-IP as one radius client (source IP preservation)\*\*\*\*
* Firewall Access: Allow HTTP traffic (8082/tcp) from the NetScaler SNIP to both 192.168.10.11 and 192.168.10.12.

#### RADIUS Load Balancing & Synthetic Monitoring

```mermaid
flowchart TB
    subgraph NS["Load Balancer (Citrix ADC)"]
        VIP_IN["Internal VIP<br/>192.168.10.100 (SNIP)"]
        VIP_DMZ["DMZ VIP<br/>10.20.30.100 (USIP)"]
        PROBE["LB HTTP Monitors<br/>GET / :8082"]
    end

    subgraph N1["Primary Host (192.168.10.11)"]
        AUTH1["FreeRADIUS<br/>1812/1813 UDP"]
        subgraph MON1["Internal Monitoring Bridge (172.30.10.0/24)"]
            APP1["Monitor App 1<br/>8082 TCP"]
        end
        APP1 -. "eapol_test" .-> AUTH1
    end

    subgraph N2["Backup Host (192.168.10.12)"]
        AUTH2["FreeRADIUS<br/>1812/1813 UDP"]
        subgraph MON2["Internal Monitoring Bridge (172.30.10.0/24)"]
            APP2["Monitor App 2<br/>8082 TCP"]
        end
        APP2 -. "eapol_test" .-> AUTH2
    end

    VIP_IN -->|"Primary"| AUTH1
    VIP_IN -. "Failover" .-> AUTH2

    VIP_DMZ -->|"Primary"| AUTH1
    VIP_DMZ -. "Failover" .-> AUTH2

    PROBE -->|"HTTP 200"| APP1
    PROBE -->|"HTTP 200"| APP2
```

#### 

---

### Active / Passive with an Upstream RADIUS Proxy

When an upstream RADIUS proxy (such as an external FreeRADIUS server) forwards certificate-only EAP-TLS authentication requests from a single source IP to the load balancer VIP (192.168.10.100), an Active / Passive topology is used for the following reasons:

- Single-IP Source Limitation: Because all proxied EAP-TLS traffic originates from a single upstream proxy IP address, traditional source-IP load balancing routes 100% of traffic to a single backend anyway. Forcing active/active round-robin balancing across both nodes would split multi-packet EAP-TLS handshakes, causing authentication failures because active OpenSSL handshake state is held locally in RAM on the node that initiated the session.
- Sub-Handshake Persistence (CALLING_STATION_ID): Even though traffic arrives from one proxy IP, the load balancer inspects the inner RADIUS Calling-Station-Id attribute (client MAC address). When Node 1 recovers and auto switch-back occurs (-disablePrimaryOnDown DISABLED), in-flight EAP-TLS certificate handshakes remain pinned to Node 2 until completion while new authentications route back to Node 1.
- Local Health Detection & Fast Failover: Rather than relying on a remote upstream proxy to detect a down RADIUS server through packet timeouts, the local load balancer continuously probes both nodes via radiusmon-python (:8082). Failover to Node 2 happens locally and transparently before the upstream proxy times out.
- Instant TLS Session Resumption: While Node 1 serves active EAP-TLS authentications, Node 2 continuously receives replicated TLS-Session-Data tickets over the mutual-TLS Redis Cluster. Upon failover, roaming clients forwarded by the upstream proxy seamlessly resume cached TLS sessions on Node 2 without performing a full certificate handshake.

#### Upstream RADIUS Proxy Flow & Cross-Node Session Resumption

```mermaid
flowchart TB
    PROXY["Upstream RADIUS Proxy<br/>(Single Source IP)"]

    subgraph NS["Citrix ADC (NetScaler)"]
        DMZ_VIP["DMZ VIP (10.20.30.100:1812)<br/>• USIP Enabled (-usip YES)<br/>• Persistence: CALLING_STATION_ID (2m)<br/>• Auto Switch-Back Enabled"]
    end

    subgraph N1["Primary Host (192.168.10.11)"]
        FR1["FreeRADIUS Node 1<br/>(Active EAP-TLS Handshake)"]
        RD1["Redis Cluster Node 1<br/>(mTLS :6379)"]
    end

    subgraph N2["Backup Host (192.168.10.12)"]
        FR2["FreeRADIUS Node 2<br/>(Standby / Failover Target)"]
        RD2["Redis Cluster Node 2<br/>(mTLS :6379)"]
    end

    PROXY -->|"1. EAP-TLS Access-Request<br/>(Single Proxy IP + Client MAC)"| DMZ_VIP

    DMZ_VIP -->|"2. Primary Route<br/>(Preserves Proxy Source IP)"| FR1
    DMZ_VIP -. "4. Failover / In-Flight Handshake<br/>(Pinned via Calling-Station-Id)" .-> FR2

    FR1 -->|"3a. Store TLS-Session-Data"| RD1
    RD1 <==>|"3b. mTLS Cluster Sync (:16379)"| RD2
    RD2 -. "5. Resume Cached TLS Session<br/>(No Full Re-Auth Needed)" .-> FR2
```

### 

---

# Citrix ADC (NetScaler) RADIUS Load Balancing Configuration

This document outlines the Citrix ADC (NetScaler) load-balancing setup for a two-node FreeRADIUS cluster handling 802.1X / EAP Authentication (UDP 1812) and Accounting (UDP 1813) across both Internal and DMZ network segments.

---

## Architecture Overview

| Component                    | Internal VIP                  | DMZ VIP                         | Purpose                                    |
|------------------------------|-------------------------------|---------------------------------|--------------------------------------------|
| **Virtual IP (VIP)**         | `192.168.10.100`              | `10.20.30.100` *(Placeholder)*  | Client-facing RADIUS endpoints             |
| **Ports & Protocol**         | `1812` (Auth) / `1813` (Acct) | `1812` (Auth) / `1813` (Acct)   | Standard RADIUS UDP services               |
| **Backend Node 1 (Primary)** | `192.168.10.11`               | `192.168.10.11`                 | `RADIUS-EAP-IEEE8021X-1`                   |
| **Backend Node 2 (Backup)**  | `192.168.10.12`               | `192.168.10.12`                 | `RADIUS-EAP-IEEE8021X-2`                   |
| **Source IP Behavior**       | **SNIP (**`-usip NO`**)**     | **Client IP (**`-usip YES`**)** | Preserves real NAS/client IPs for DMZ only |

---

### Key Design Mechanisms

#### Active / Backup Failover & Auto Switch-Back

* Active-Standby Model: Each Virtual Server binds directly to Node 1 (192.168.10.11) as the primary backend and points to a non-addressable (0.0.0.0:0) backup Virtual Server bound to Node 2 (192.168.10.12).
* Automatic Recovery (-disablePrimaryOnDown DISABLED): Traffic fails over to Node 2 only if Node 1 goes down. Once Node 1 recovers and passes health checks, traffic automatically switches back to Node 1.

#### EAP Session Stickiness (CALLING_STATION_ID)

* Persistence: Configured with -persistenceType CALLING_STATION_ID -timeout 2.
* Why it matters: 802.1X / EAP authentication requires multiple back-and-forth UDP round-trips (Access-Request / Access-Challenge) to complete a single TLS/EAP handshake. Binding persistence to RADIUS Attribute 31 (Calling-Station-Id, the supplicant's MAC address) ensures all packets for an authentication session hit the same FreeRADIUS container for 2 minutes.

#### Application-Layer Health Monitoring

* HTTP Health Checks: Monitors radiusmon-application-1 and radiusmon-application-2 send an HTTP GET / request to port 8082 on each backend node every 30 seconds with a 6-second response timeout, expecting an HTTP 200 OK.
* Proactive Removal: If the sidecar/management health endpoint on port 8082 fails, both the 1812 and 1813 services on that node are marked DOWN immediately.

#### Split Source IP Handling (USIP)

Because Citrix ADC configures Use Source IP (USIP) at the Service level rather than the Virtual Server level, two sets of services point to the same backend containers:

1. Internal Services (SVC_RADIUS-\*, -usip NO): The NetScaler replaces the client IP with its own Subnet IP (SNIP). Return traffic routes naturally back to the NetScaler without special routing rules on the backend.
2. DMZ Services (SVC_DMZ_RADIUS-\*, -usip YES): The NetScaler preserves the original DMZ NAS/Access Point IP address so FreeRADIUS can identify individual DMZ network devices.

# 

---

## NetScaler CLI Configuration

```text
# 1. Create HTTP Monitors Matching radiusmon-application-1 & -2 (Port 8082, GET /)
add lb monitor radiusmon-application-1 HTTP -respCode 200 -httpRequest "GET /" -destPort 8082 -interval 30 -resptimeout 6
add lb monitor radiusmon-application-2 HTTP -respCode 200 -httpRequest "GET /" -destPort 8082 -interval 30 -resptimeout 6

# 2. Define Backend FreeRADIUS Stack Servers (Matching Container Names)
add server RADIUS-EAP-IEEE8021X-1 192.168.10.11
add server RADIUS-EAP-IEEE8021X-2 192.168.10.12

# 3. INTERNAL Services (USIP Disabled - uses NetScaler SNIP)
add service SVC_RADIUS-EAP-IEEE8021X-1_1812 RADIUS-EAP-IEEE8021X-1 RADIUS 1812 -usip NO
bind service SVC_RADIUS-EAP-IEEE8021X-1_1812 -monitorName radiusmon-application-1

add service SVC_RADIUS-EAP-IEEE8021X-1_1813 RADIUS-EAP-IEEE8021X-1 RADIUS 1813 -usip NO
bind service SVC_RADIUS-EAP-IEEE8021X-1_1813 -monitorName radiusmon-application-1

add service SVC_RADIUS-EAP-IEEE8021X-2_1812 RADIUS-EAP-IEEE8021X-2 RADIUS 1812 -usip NO
bind service SVC_RADIUS-EAP-IEEE8021X-2_1812 -monitorName radiusmon-application-2

add service SVC_RADIUS-EAP-IEEE8021X-2_1813 RADIUS-EAP-IEEE8021X-2 RADIUS 1813 -usip NO
bind service SVC_RADIUS-EAP-IEEE8021X-2_1813 -monitorName radiusmon-application-2

# 4. DMZ Services (USIP Enabled - preserves client/NAS Source IP)
add service SVC_DMZ_RADIUS-EAP-IEEE8021X-1_1812 RADIUS-EAP-IEEE8021X-1 RADIUS 1812 -usip YES
bind service SVC_DMZ_RADIUS-EAP-IEEE8021X-1_1812 -monitorName radiusmon-application-1

add service SVC_DMZ_RADIUS-EAP-IEEE8021X-1_1813 RADIUS-EAP-IEEE8021X-1 RADIUS 1813 -usip YES
bind service SVC_DMZ_RADIUS-EAP-IEEE8021X-1_1813 -monitorName radiusmon-application-1

add service SVC_DMZ_RADIUS-EAP-IEEE8021X-2_1812 RADIUS-EAP-IEEE8021X-2 RADIUS 1812 -usip YES
bind service SVC_DMZ_RADIUS-EAP-IEEE8021X-2_1812 -monitorName radiusmon-application-2

add service SVC_DMZ_RADIUS-EAP-IEEE8021X-2_1813 RADIUS-EAP-IEEE8021X-2 RADIUS 1813 -usip YES
bind service SVC_DMZ_RADIUS-EAP-IEEE8021X-2_1813 -monitorName radiusmon-application-2

# 5. INTERNAL Virtual Servers (Auth 1812 & Acct 1813)
add lb vserver VS_RADIUS-EAP-IEEE8021X-2_1812 RADIUS 0.0.0.0 0
bind lb vserver VS_RADIUS-EAP-IEEE8021X-2_1812 SVC_RADIUS-EAP-IEEE8021X-2_1812

add lb vserver VS_RADIUS-EAP-IEEE8021X-1_1812 RADIUS 192.168.10.100 1812
bind lb vserver VS_RADIUS-EAP-IEEE8021X-1_1812 SVC_RADIUS-EAP-IEEE8021X-1_1812
set lb vserver VS_RADIUS-EAP-IEEE8021X-1_1812 -backupVServer VS_RADIUS-EAP-IEEE8021X-2_1812 -disablePrimaryOnDown DISABLED -persistenceType CALLING_STATION_ID -timeout 2

add lb vserver VS_RADIUS-EAP-IEEE8021X-2_1813 RADIUS 0.0.0.0 0
bind lb vserver VS_RADIUS-EAP-IEEE8021X-2_1813 SVC_RADIUS-EAP-IEEE8021X-2_1813

add lb vserver VS_RADIUS-EAP-IEEE8021X-1_1813 RADIUS 192.168.10.100 1813
bind lb vserver VS_RADIUS-EAP-IEEE8021X-1_1813 SVC_RADIUS-EAP-IEEE8021X-1_1813
set lb vserver VS_RADIUS-EAP-IEEE8021X-1_1813 -backupVServer VS_RADIUS-EAP-IEEE8021X-2_1813 -disablePrimaryOnDown DISABLED -persistenceType CALLING_STATION_ID -timeout 2

# 6. DMZ Virtual Servers (Auth 1812 & Acct 1813) - Replace 10.20.30.100 with your DMZ VIP
add lb vserver VS_DMZ_RADIUS-EAP-IEEE8021X-2_1812 RADIUS 0.0.0.0 0
bind lb vserver VS_DMZ_RADIUS-EAP-IEEE8021X-2_1812 SVC_DMZ_RADIUS-EAP-IEEE8021X-2_1812

add lb vserver VS_DMZ_RADIUS-EAP-IEEE8021X-1_1812 RADIUS 10.20.30.100 1812
bind lb vserver VS_DMZ_RADIUS-EAP-IEEE8021X-1_1812 SVC_DMZ_RADIUS-EAP-IEEE8021X-1_1812
set lb vserver VS_DMZ_RADIUS-EAP-IEEE8021X-1_1812 -backupVServer VS_DMZ_RADIUS-EAP-IEEE8021X-2_1812 -disablePrimaryOnDown DISABLED -persistenceType CALLING_STATION_ID -timeout 2

add lb vserver VS_DMZ_RADIUS-EAP-IEEE8021X-2_1813 RADIUS 0.0.0.0 0
bind lb vserver VS_DMZ_RADIUS-EAP-IEEE8021X-2_1813 SVC_DMZ_RADIUS-EAP-IEEE8021X-2_1813

add lb vserver VS_DMZ_RADIUS-EAP-IEEE8021X-1_1813 RADIUS 10.20.30.100 1813
bind lb vserver VS_DMZ_RADIUS-EAP-IEEE8021X-1_1813 SVC_DMZ_RADIUS-EAP-IEEE8021X-1_1813
set lb vserver VS_DMZ_RADIUS-EAP-IEEE8021X-1_1813 -backupVServer VS_DMZ_RADIUS-EAP-IEEE8021X-2_1813 -disablePrimaryOnDown DISABLED -persistenceType CALLING_STATION_ID -timeout 2

# 7. Save Running Config
save ns config
```

---

## Deployment Instructions

### Step 1: Prepare Node 1 (192.168.10.11)

Navigate to the repository root on Node 1 and prepare the Compose file, certificates, generated secrets, and .env:

```bash
cd /RADIUS-HA-cluster

# Select Node 1 Compose file
mv docker-compose-node1.yml docker-compose.yml

# Create restricted certs directory
mkdir -p certs
chmod 700 certs

# Add your PEM files (unique server and monitoring certs per node)
cp /path/to/ca_chain.pem certs/ca_chain.pem
cp /path/to/client.pem certs/client.pem
cp /path/to/client.key certs/client.key
cp /path/to/server.pem certs/server.pem
cp /path/to/server.key certs/server.key

# Generate Redis Cluster secret (save output for Node 2)
printf '%s' "$(openssl rand -base64 32)" > ./certs/redis_secret.txt && \
echo "Copy redis_secret and temporarily save this for Node 2 setup:" && \
echo "" && cat ./certs/redis_secret.txt && echo ""

# Generate RADIUS client shared secret (save output for Node 2 and raddb/clients.conf)
printf '%s' "$(openssl rand -base64 32)" > ./certs/radius_secret.txt && \
echo "Copy radius_secret and temporarily save this for Node 2 setup:" && \
echo "" && cat ./certs/radius_secret.txt && echo ""

# Set proper permissions for container secret mounts
chmod 644 ./certs/*

# Generate .env for Node 1
printf '%s\n' \
  "# General" \
  "TZ=Europe/Amsterdam" \
  "" \
  "# Node & Cluster Addressing" \
  "NODE_ID=1" \
  "NODE_IP=192.168.10.11" \
  "NODE_1_IP=192.168.10.11" \
  "NODE_2_IP=192.168.10.12" \
  "" \
  "# Redis Cluster" \
  "REDIS_CLUSTER_HOST=redis-cluster.internal" \
  "REDIS_CLUSTER_PORT=6379" \
  "" \
  "# DNS Configuration (FreeRADIUS)" \
  "DNS_SERVER_1=192.168.10.1" \
  "DNS_SERVER_2=192.168.10.2" \
  "DNS_SEARCH_DOMAIN=internal" \
  "" \
  "# RADIUS Health Monitor (radiusmon-python)" \
  "MON_TIMEOUT=5" \
  "MON_COOLDOWN=9" \
  "MON_REFRESH=10" > .env && chmod 644 .env

# Build container images
docker compose build
```

### Step 2. Configure RADIUS Clients node 1 (./raddb/clients.conf)

FreeRADIUS rejects requests from unknown IP addresses by default. Every Network Access Server (NAS)—such as a managed switch, Upstream Radius-proxy, Wi-Fi access point, or monitoring client—must be registered in ./raddb/clients.conf.

Replace <radius-monitoring-shared-secret> in ./raddb/clients.conf and add additional client blocks as needed (clients.conf on node 1 & node 2 need to match for all clients!):

```text
client radius-service-net {
    ipaddr = 172.30.10.0/24
    shortname = radius-service-net
    secret = <radius-monitoring-shared-secret>
}

## Upstream-Radius-Proxy (for Radius upstream-proxy)
client radius-upstream-proxy {
    ipaddr = 10.0.0.0/24
    shortname = radius-upstream-proxy
    secret = <radius-upstream-proxy-shared-secret>
}

## Physical/VLAN network (for switches, and APs)
client radius-eap-service {
    ipaddr = 192.168.10.0/24
    shortname = radius-eap-service
    secret = <radius-shared-secret>
}
```

* ipaddr: Single IPv4/IPv6 address or CIDR subnet of the authenticator sending RADIUS packets.
* shortname: Label used in FreeRADIUS logs to identify the client.
* secret: Shared secret configured identically on both FreeRADIUS and your client device. Generate a strong random string with openssl rand -base64 32.

---

### Step 3: Prepare Node 2 (192.168.10.12)

Navigate to the repository root on Node 2 and configure it using the secrets generated on Node 1:

```bash
cd /RADIUS-HA-cluster

# Select Node 2 Compose file
mv docker-compose-node2.yml docker-compose.yml

# Create restricted certs directory
mkdir -p certs
chmod 700 certs

# Add your PEM files (unique server and monitoring certs per node)
cp /path/to/ca_chain.pem certs/ca_chain.pem
cp /path/to/client.pem certs/client.pem
cp /path/to/client.key certs/client.key
cp /path/to/server.pem certs/server.pem
cp /path/to/server.key certs/server.key

# Configure redis_secret (replace <REDIS_SECRET_FROM_NODE_1> with the saved secret)
printf '%s' "<REDIS_SECRET_FROM_NODE_1>" > ./certs/redis_secret.txt

# Configure radius_secret (replace <RADIUS_SECRET_FROM_NODE_1> with the saved secret)
printf '%s' "<RADIUS_SECRET_FROM_NODE_1>" > ./certs/radius_secret.txt

# Set proper permissions for container secret mounts
chmod 644 ./certs/*

# Generate .env for Node 2
printf '%s\n' \
  "# General" \
  "TZ=Europe/Amsterdam" \
  "" \
  "# Node & Cluster Addressing" \
  "NODE_ID=2" \
  "NODE_IP=192.168.10.12" \
  "NODE_1_IP=192.168.10.11" \
  "NODE_2_IP=192.168.10.12" \
  "" \
  "# Redis Cluster" \
  "REDIS_CLUSTER_HOST=redis-cluster.internal" \
  "REDIS_CLUSTER_PORT=6379" \
  "" \
  "# DNS Configuration (FreeRADIUS)" \
  "DNS_SERVER_1=192.168.10.1" \
  "DNS_SERVER_2=192.168.10.2" \
  "DNS_SEARCH_DOMAIN=internal" \
  "" \
  "# RADIUS Health Monitor (radiusmon-python)" \
  "MON_TIMEOUT=5" \
  "MON_COOLDOWN=9" \
  "MON_REFRESH=10" > .env && chmod 644 .env

# Build container images
docker compose build
```

---

### Step 4. Configure RADIUS Clients node 2 (./raddb/clients.conf)

FreeRADIUS rejects requests from unknown IP addresses by default. Every Network Access Server (NAS)—such as a managed switch, Upstream Radius-proxy, Wi-Fi access point, or monitoring client—must be registered in ./raddb/clients.conf.

Replace <radius-monitoring-shared-secret> in ./raddb/clients.conf and add additional client blocks as needed (clients.conf on node 1 & node 2 need to match for all clients!):

```text
client radius-service-net {
    ipaddr = 172.30.10.0/24
    shortname = radius-service-net
    secret = <radius-monitoring-shared-secret>
}

## Upstream-Radius-Proxy (for Radius upstream-proxy)
client radius-upstream-proxy {
    ipaddr = 10.0.0.0/24
    shortname = radius-upstream-proxy
    secret = <radius-upstream-proxy-shared-secret>
}

## Physical/VLAN network (for switches, and APs)
client radius-eap-service {
    ipaddr = 192.168.10.0/24
    shortname = radius-eap-service
    secret = <radius-shared-secret>
}
```

---

### Step 5: Start Both Stacks

Start the containers in detached mode on Node 1:

```bash
cd /RADIUS-HA-cluster
docker compose up -d --build
```

Start the containers in detached mode on Node 2:

```bash
cd /RADIUS-HA-cluster
docker compose up -d --build
```

---

### 6. Verify Network Attachment

Run this on either host to confirm RADIUS-EAP-IEEE8021X, radiusmon-application, and any external client containers are attached to the 172.30.10.0/24 subnet:

```bash
docker network inspect radius-service-net
```

---

## Radius Service Architecture

#### FreeRADIUS cache_tls & Mutual-TLS Redis Cluster Architecture

```mermaid
flowchart TB
    DNS["Bootstrap Discovery<br/>redis-cluster.internal<br/>(Round-Robin DNS / extra_hosts)<br/>192.168.10.11 & 192.168.10.12"]

    subgraph FR_Group["FreeRADIUS Nodes (rlm_cache_redis + rlm_eap)"]
        subgraph N1_FR["Node 1: RADIUS-EAP-IEEE8021X-1"]
            EAP1["eap module<br/>(EAP-TLS Handshake &<br/>Session Ticket Generator)"]
            CACHE1["cache_tls module<br/>• Store: TLS-Session-Data<br/>• Load: Session-ID Lookup"]
            EAP1 <-->|"sites-enabled/default<br/>(Post-Auth Store / Recv-Request Load)"| CACHE1
        end

        subgraph N2_FR["Node 2: RADIUS-EAP-IEEE8021X-2"]
            EAP2["eap module<br/>(EAP-TLS Resumption &<br/>Session Ticket Validator)"]
            CACHE2["cache_tls module<br/>• Store: TLS-Session-Data<br/>• Load: Session-ID Lookup"]
            EAP2 <-->|"sites-enabled/default<br/>(Post-Auth Store / Recv-Request Load)"| CACHE2
        end
    end

    subgraph Cluster["2-Node Primary Redis Cluster (mTLS :6379 + Bus :16379)"]
        RD1["radius-sslcache-redis-1<br/>192.168.10.11<br/>• Hash Slots: 0 – 8191<br/>• Cached EAP-TLS Tickets"]
        RD2["radius-sslcache-redis-2<br/>192.168.10.12<br/>• Hash Slots: 8192 – 16383<br/>• Cached EAP-TLS Tickets"]
    end

    CACHE1 -. "1. Seed Topology (CLUSTER SLOTS)" .-> DNS
    CACHE2 -. "1. Seed Topology (CLUSTER SLOTS)" .-> DNS

    CACHE1 -->|"2. Write TLS-Session-Data<br/>(CRC16 Slot Routing :6379)"| RD1
    CACHE1 -->|"2. Write TLS-Session-Data<br/>(CRC16 Slot Routing :6379)"| RD2

    CACHE2 <-->|"3. Read / Resume Session Ticket<br/>(Direct mTLS :6379)"| RD1
    CACHE2 <-->|"3. Read / Resume Session Ticket<br/>(Direct mTLS :6379)"| RD2

    RD1 <==>|"4. Cluster Bus Gossip & Heartbeats<br/>(--tls-cluster yes :16379)"| RD2
```

---

#### Mutual-TLS Redis Cluster (EAP-TLS Session Resumption)

```mermaid
flowchart LR
    subgraph N1["Host 1 (192.168.10.11)"]
        FR1["FreeRADIUS-1<br/>(rlm_redis)"]
        INIT1["redis-cluster-init<br/>(One-Shot Bootstrap)"]
        RD1["Redis Node 1<br/>6379/tcp (Client)<br/>16379/tcp (Cluster Bus)"]
    end

    subgraph N2["Host 2 (192.168.10.12)"]
        FR2["FreeRADIUS-2<br/>(rlm_redis)"]
        INIT2["redis-cluster-init<br/>(One-Shot Bootstrap)"]
        RD2["Redis Node 2<br/>6379/tcp (Client)<br/>16379/tcp (Cluster Bus)"]
    end

    FR1 <-->|"Direct Slot Routing<br/>(mTLS :6379)"| RD1
    FR1 <-->|"Direct Slot Routing<br/>(mTLS :6379)"| RD2

    FR2 <-->|"Direct Slot Routing<br/>(mTLS :6379)"| RD1
    FR2 <-->|"Direct Slot Routing<br/>(mTLS :6379)"| RD2

    RD1 <==>|"Cluster Bus & Sync<br/>(mTLS :16379)"| RD2

    INIT1 -. "CLUSTER CREATE / CHECK" .-> RD1
    INIT2 -. "CLUSTER CREATE / CHECK" .-> RD2
```

# 

## Security & Operational Notes

* Hardened Containers: All services run as unprivileged users (999 for Redis, 101 for FreeRADIUS, 10001 for radiusmon), with read_only: true root filesystems, cap_drop: \[ALL\], no-new-privileges:true, and 0400 Docker secrets.
* EAP Handshake Stickiness: Because multi-packet EAP-TLS handshakes keep active OpenSSL state on volume (or RAM) until completion, configure your upstream switch or load balancer with source-IP or Calling-Station-Id persistence. Once authenticated, Redis shares the session ticket so subsequent reconnections resume across either node.
