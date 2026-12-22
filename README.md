\# RADIUS-HA-Cluster (Dual FreeRADIUS + TLS Redis Cluster + Synthetic Monitoring)



A hardened, two-node High-Availability (HA) Docker Compose deployment for \*\*IEEE 802.1X EAP-TLS\*\* network authentication. Each node runs a dedicated \*\*FreeRADIUS\*\* server, a \*\*TLS-enabled Redis Cluster\*\* node for shared EAP-TLS session resumption tickets, and a \*\*synthetic EAP-TLS monitoring dashboard\*\* (`radiusmon-python`).



\---



\## Architecture Overview



| Service | Node 1 (`192.168.10.11`) | Node 2 (`192.168.10.12`) | Purpose |

| :--- | :--- | :--- | :--- |

| \*\*FreeRADIUS\*\* | `RADIUS-EAP-IEEE8021X-1` | `RADIUS-EAP-IEEE8021X-2` | Certificate-only 802.1X authentication (`1812/udp`, `1813/udp`) |

| \*\*Redis Cluster\*\* | `radius-sslcache-redis-1` | `radius-sslcache-redis-2` | Mutual-TLS Redis Cluster (`6379/tcp`, `16379/tcp`) sharing `TLS-Session-Data` |

| \*\*Monitoring\*\* | `radiusmon-application-1` | `radiusmon-application-2` | Synthetic `eapol\_test` health checks \& Web UI (`8082/tcp`) |



\---



\## Prerequisites



\* \*\*Two Docker Hosts\*\* running Docker Engine \& Docker Compose v2+ (e.g., `192.168.10.11` and `192.168.10.12`).

\* \*\*Shared DNS Record:\*\* Round-robin `A` record for `redis-cluster.internal` resolving to both `192.168.10.11` and `192.168.10.12`.

\* \*\*Firewall Rules:\*\*

&#x20; \* Allow `1812/udp` and `1813/udp` from your Network Access Servers (switches/APs) and load balancer.

&#x20; \* Allow `6379/tcp` and `16379/tcp` strictly between Node 1 and Node 2.

&#x20; \* Allow `8082/tcp` from your monitoring/reverse-proxy network.

\* \*\*PKI Certificates (Unique per node):\*\*

&#x20; \* `ca\_chain.pem`: Full Certificate Authority chain.

&#x20; \* `server.pem` \& `server.key`: Server certificate \& private key (must include `DNS:redis-cluster.internal`, node IP SANs, and both `serverAuth` + `clientAuth` EKUs).

&#x20; \* `client.pem` \& `client.key`: Client certificate \& private key for `radiusmon-application`.



\---



\## Repository Structure



```text

/RADIUS-HA-cluster

├── certs/                       # (Git-ignored) PKI files \& Docker secret files

│   ├── ca\_chain.pem

│   ├── server.pem

│   ├── server.key

│   ├── client.pem

│   ├── client.key

│   ├── redis\_secret.txt

│   └── radius\_secret.txt

├── raddb/                       # FreeRADIUS configuration mounted read-only

│   ├── clients.conf

│   ├── mods-enabled/

│   │   ├── cache\_tls            # Redis Cluster TLS cache driver config

│   │   └── eap                  # EAP-TLS config with external session cache

│   └── sites-enabled/

│       └── default              # Virtual server calling cache\_tls on session load/store

├── radiusmon-python/                   # Synthetic monitoring application files

│   ├── dockerfile

│   └── eapol\_conf

├── Dockerfile                   # Custom FreeRADIUS image with freeradius-redis installed

├── docker-compose-node1.yml     # Stack definition for Node 1

├── docker-compose-node2.yml     # Stack definition for Node 2

└── .env                         # (Git-ignored) Node-specific environment variables

```



\---



\## Deployment Instructions



\### Step 1: Prepare Node 1 (`192.168.10.11`)



Navigate to the repository root on \*\*Node 1\*\* and prepare the Compose file, certificates, generated secrets, and `.env`:



```bash

cd /RADIUS-HA-cluster



\# Select Node 1 Compose file

mv docker-compose-node1.yml docker-compose.yml



\# Create restricted certs directory

mkdir -p certs

chmod 700 certs



\# Add your PEM files (unique server and monitoring certs per node)

cp /path/to/ca\_chain.pem certs/ca\_chain.pem

cp /path/to/client.pem certs/client.pem

cp /path/to/client.key certs/client.key

cp /path/to/server.pem certs/server.pem

cp /path/to/server.key certs/server.key



\# Generate Redis Cluster secret (save output for Node 2)

printf '%s' "\\$(openssl rand -base64 32)" > ./certs/redis\_secret.txt \&\& \\

echo "Copy redis\_secret and temporarily save this for Node 2 setup:" \&\& \\

echo "" \&\& cat ./certs/redis\_secret.txt \&\& echo ""



\# Generate RADIUS client shared secret (save output for Node 2 and raddb/clients.conf)

printf '%s' "\\$(openssl rand -base64 32)" > ./certs/radius\_secret.txt \&\& \\

echo "Copy radius\_secret and temporarily save this for Node 2 setup:" \&\& \\

echo "" \&\& cat ./certs/radius\_secret.txt \&\& echo ""



\# Set proper permissions for container secret mounts

chmod 644 ./certs/\*



\# Generate .env for Node 1

printf '%s\\n' \\

&#x20; 'NODE\_IP=192.168.10.11' \\

&#x20; 'REDIS\_CLUSTER\_HOST=redis-cluster.internal' \\

&#x20; 'REDIS\_CLUSTER\_PORT=6379' \\

&#x20; 'TZ=Europe/Amsterdam' \\

&#x20; 'MON\_TIMEOUT=5' \\

&#x20; 'MON\_COOLDOWN=9' \\

&#x20; 'MON\_REFRESH=10' > .env \&\& chmod 600 .env



\# Build container images

docker compose build

```



\*(Note: Ensure the generated `radius\_secret` is added to `./raddb/clients.conf` on both nodes before starting.)\*



\---



\### Step 2: Prepare Node 2 (`192.168.10.12`)



Navigate to the repository root on \*\*Node 2\*\* and configure it using the secrets generated on Node 1:



```bash

cd /RADIUS-HA-cluster



\# Select Node 2 Compose file

mv docker-compose-node2.yml docker-compose.yml



\# Create restricted certs directory

mkdir -p certs

chmod 700 certs



\# Add your PEM files (unique server and monitoring certs per node)

cp /path/to/ca\_chain.pem certs/ca\_chain.pem

cp /path/to/client.pem certs/client.pem

cp /path/to/client.key certs/client.key

cp /path/to/server.pem certs/server.pem

cp /path/to/server.key certs/server.key



\# Configure redis\_secret (replace <REDIS\_SECRET\_FROM\_NODE\_1> with the saved secret)

printf '%s' "<REDIS\_SECRET\_FROM\_NODE\_1>" > ./certs/redis\_secret.txt



\# Configure radius\_secret (replace <RADIUS\_SECRET\_FROM\_NODE\_1> with the saved secret)

printf '%s' "<RADIUS\_SECRET\_FROM\_NODE\_1>" > ./certs/radius\_secret.txt



\# Set proper permissions for container secret mounts

chmod 644 ./certs/\*



\# Generate .env for Node 2

printf '%s\\n' \\

&#x20; 'NODE\_IP=192.168.10.12' \\

&#x20; 'REDIS\_CLUSTER\_HOST=redis-cluster.internal' \\

&#x20; 'REDIS\_CLUSTER\_PORT=6379' \\

&#x20; 'TZ=Europe/Amsterdam' \\

&#x20; 'MON\_TIMEOUT=5' \\

&#x20; 'MON\_COOLDOWN=9' \\

&#x20; 'MON\_REFRESH=10' > .env \&\& chmod 600 .env



\# Build container images

docker compose build

```



\---



\### Step 3: Start Both Stacks



Start the containers in detached mode on \*\*Node 1\*\*:



```bash

cd /RADIUS-HA-cluster

docker compose up -d --build

```



Start the containers in detached mode on \*\*Node 2\*\*:



```bash

cd /RADIUS-HA-cluster

docker compose up -d --build

```



\---



\### Step 4: Initialize \& Verify the TLS Redis Cluster



On \*\*Node 1\*\*, join both Redis nodes into a 2-master TLS cluster using the mounted Docker secret:



```bash

cd /RADIUS-HA-cluster

docker exec -it radius-sslcache-redis-1 sh -c \\

&#x20; 'redis-cli --tls --cacert /tls/ca\_chain.pem --cert /tls/server.pem --key /tls/server.key \\

&#x20; -a "\\$(cat /run/secrets/redis\_secret)" \\

&#x20; --cluster create 192.168.10.11:6379 192.168.10.12:6379 \\

&#x20; --cluster-replicas 0 --cluster-yes'

```



On \*\*Node 2\*\*, verify that the cluster is healthy and both nodes are connected (`cluster\_state:ok`, `cluster\_known\_nodes:2`):



```bash

cd /RADIUS-HA-cluster

docker exec -it radius-sslcache-redis-2 sh -c \\

&#x20; 'redis-cli --tls --cacert /tls/ca\_chain.pem --cert /tls/server.pem --key /tls/server.key \\

&#x20; -a "\\$(cat /run/secrets/redis\_secret)" \\

&#x20; cluster info'

```



\---



\## Security \& Operational Notes



\* \*\*Hardened Containers:\*\* All services run as unprivileged users (`999` for Redis, `101` for FreeRADIUS, `10001` for `radiusmon`), with `read\_only: true` root filesystems, `cap\_drop: \[ALL]`, `no-new-privileges:true`, and `0400` Docker secrets.

\* \*\*EAP Handshake Stickiness:\*\* Because multi-packet EAP-TLS handshakes keep active OpenSSL state in RAM until completion, configure your upstream switch or load balancer with source-IP or `Calling-Station-Id` persistence. Once authenticated, Redis shares the session ticket so subsequent reconnections resume across either node.

\* \*\*Ephemeral Cluster State:\*\* Redis `/data/nodes.conf` is stored on an in-memory `tmpfs`. If a host reboots, re-run Step 4 to re-initialize the cluster topology.



