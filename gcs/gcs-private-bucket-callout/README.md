# Private Cloud Storage from a regional internal load balancer, without signed URLs

> [!TIP]
> This repo provides the "how" and accompanies the blog post [Private GCS via Internal Load Balancers: No Client Auth Required](https://www.beginswithdata.com/2026/09/22/private-gcs-via-ilb/). Please read it for context and lessons learned.

## Goal
Allow internal clients unauthenticated read access to a private Cloud Storage bucket.

## Solution
A **Regional Internal Application Load Balancer**, a Cloud Storage **backend bucket**,
and a **Traffic Extension** backed by a small Go `ext_proc` callout service on **Cloud Run**. The
callout injects an `authorization: Bearer <token>` header on every request, allowing internal VPC
clients to read objects from a **private** bucket with a plain `curl` command. No SDK, no signed
URLs, no service account keys, no proxy VMs.



> [!NOTE]
> See [External Application Load Balancer with Private Buckets](https://docs.cloud.google.com/load-balancing/docs/https/setup-global-ext-https-buckets#enable_private_bucket_access)
> for a built-in solution for External clients. Unfortunately, there is no comparable feature for Internal clients.

---

## Contents

* `main.go`:   Envoy `ext_proc` gRPC callout that injects the bearer token.
* `go.mod` / `go.sum`:  Pinned dependencies.
* `Dockerfile`:  Builds to a 5.4 MB distroless image that exposes port 8080.

---

## How it works

```mermaid
sequenceDiagram
    autonumber
    actor Client as Client VM (10.20.1.4)
    participant ALB as Regional internal ALB<br/>10.20.1.50 (INTERNAL_MANAGED)
    participant CR as Cloud Run callout<br/>Serverless NEG (HTTP/2)
    participant Meta as Metadata server
    participant BB as Backend bucket
    participant GCS as Private bucket<br/>(europe-west4)

    Note over CR,Meta: Background ticker refreshes<br/>the token before expiry
    CR->>Meta: GET .../token?enforce_scopes=true&scopes=...devstorage.read_only
    Meta-->>CR: Authorization: Bearer <token> (cached in RAM)

    Client->>ALB: GET /assets/hello-world.txt (no auth)
    ALB->>CR: ext_proc RequestHeaders
    CR-->>ALB: HeaderMutation: set authorization
    ALB->>BB: GET /assets/hello-world.txt + bearer token
    BB->>GCS: Read gs://BUCKET/assets/hello-world.txt
    GCS-->>BB: 200 OK (object data)
    BB-->>ALB: 200 OK
    ALB-->>Client: 200 OK
```

* **Client VM:** Sends unauthenticated `GET` requests to the load balancer's internal IP address.
* **Regional internal ALB:** Intercepts request headers with a Service Extension before forwarding to the backend bucket.
* **Cloud Run callout:** A Go `ext_proc` gRPC microservice behind a Serverless NEG that injects `authorization: Bearer <token>` on every request.
* **Metadata server:** Cloud Run's local instance metadata server, which mints OAuth2 access tokens downscoped to `devstorage.read_only` for the callout's attached service account.
* **Backend bucket:** Maps incoming `GET` and `HEAD` requests directly to the target single-region Cloud Storage bucket in the same region.
* **Private bucket:** A single-region Cloud Storage bucket with `publicAccessPrevention=enforced` and read-only access granted solely to the callout's service account.

---

## 1. Environment

> [!TIP]
> **Use a disposable project.** These steps create a VPC, a Cloud NAT gateway, a load balancer, a Cloud
> Run service, a private CA (optional section), and a test VM. Running them
> in a disposable project means you can delete the whole project when you're done instead of
> deleting individual resources.

All steps should be run from a terminal with `gcloud` available and full permissions on the project.

Clone this project and change into the `gcs/gcs-private-bucket-callout` directory:
```bash
git clone https://github.com/dutchiechris/storage.git
cd storage/gcs/gcs-private-bucket-callout
```

Every command below is run from the `gcs/gcs-private-bucket-callout` directory unless it is marked **[client-vm]**.

Set variables as applicable for your environment:

```bash
export PROJECT_ID="REPLACE-ME"
export PROJECT_NUMBER=$(gcloud projects describe "${PROJECT_ID}" --format='value(projectNumber)')
export REGION="europe-west4"
export ZONE="europe-west4-a"
export VPC_NAME="gcs-demo-vpc"
export SUBNET_NAME="workload-subnet"
export PROXY_SUBNET_NAME="regional-proxy-subnet"
export BUCKET_NAME="${PROJECT_ID}-private-assets-${REGION}"
export CALLOUT_SA_EMAIL="gcs-ext-sa@${PROJECT_ID}.iam.gserviceaccount.com"
export ILB_IP="10.20.1.50"
```
Enable APIs:
```bash
gcloud config set project "${PROJECT_ID}"

gcloud services enable \
    compute.googleapis.com \
    storage.googleapis.com \
    networkservices.googleapis.com \
    run.googleapis.com \
    cloudbuild.googleapis.com \
    artifactregistry.googleapis.com \
    iap.googleapis.com
```

Cloud Run calls Cloud Build which uses the default Compute Engine service account:

```bash
for role in run.builder storage.objectViewer artifactregistry.writer logging.logWriter; do
    gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
        --member="serviceAccount:${PROJECT_NUMBER}-compute@developer.gserviceaccount.com" \
        --role="roles/${role}"
done
```

---

## 2. Private bucket and callout identity

Create a bucket and two test objects: a small text file that reads nicely through `curl`, and a 32 KiB binary for the
load test. Create a Service Account that will be used by the callout and give it the ability to read objects in the bucket.

```bash
gcloud storage buckets create "gs://${BUCKET_NAME}" \
    --location="${REGION}" \
    --uniform-bucket-level-access \
    --public-access-prevention

echo "Private object served through a regional internal ALB backend bucket." > hello-world.txt
head -c 32768 /dev/urandom > 32kb.bin

gcloud storage cp hello-world.txt "gs://${BUCKET_NAME}/assets/hello-world.txt"
gcloud storage cp 32kb.bin "gs://${BUCKET_NAME}/assets/32kb.bin"

gcloud iam service-accounts create gcs-ext-sa \
    --display-name="GCS service extension callout identity"

gcloud storage buckets add-iam-policy-binding "gs://${BUCKET_NAME}" \
    --member="serviceAccount:${CALLOUT_SA_EMAIL}" \
    --role="roles/storage.objectViewer"
```

---

## 3. Network

A regional internal ALB needs a proxy-only subnet with `--purpose=REGIONAL_MANAGED_PROXY`. The test
VM has no public IP, so SSH arrives over IAP TCP forwarding, and is the reason we allow traffic from
`35.235.240.0/20`, the IAP TCP forwarding range. The VM also needs outbound internet access to
install the load testing tool from the Ubuntu package archive, which a Cloud Router and Cloud NAT
gateway provide without giving the VM a public IP address.

```bash
gcloud compute networks create "${VPC_NAME}" --subnet-mode=custom

gcloud compute networks subnets create "${SUBNET_NAME}" \
    --network="${VPC_NAME}" \
    --region="${REGION}" \
    --range=10.20.1.0/24 \
    --enable-private-ip-google-access

gcloud compute networks subnets create "${PROXY_SUBNET_NAME}" \
    --network="${VPC_NAME}" \
    --region="${REGION}" \
    --range=10.129.0.0/23 \
    --purpose=REGIONAL_MANAGED_PROXY \
    --role=ACTIVE

gcloud compute firewall-rules create fw-allow-iap-ingress \
    --network="${VPC_NAME}" \
    --direction=INGRESS \
    --action=ALLOW \
    --rules=tcp:22 \
    --source-ranges=35.235.240.0/20

# Outbound internet for the no-public-IP test VM (apt package installs).
gcloud compute routers create gcs-demo-router \
    --network="${VPC_NAME}" \
    --region="${REGION}"

gcloud compute routers nats create gcs-demo-nat \
    --router=gcs-demo-router \
    --region="${REGION}" \
    --auto-allocate-nat-external-ips \
    --nat-custom-subnet-ip-ranges="${SUBNET_NAME}"
```

---

## 4. Deploy the callout to Cloud Run

Deploy small instances and let them scale. `--min-instances=1` to ensure some capacity is always available and `--max-instances=50` gives the autoscaler enough runway to respond to surges and reduce the liklihood of pushback and request errors. Make it available internally and without any URLs.
```bash
gcloud run deploy gcs-auth-callout \
    --source=. \
    --region="${REGION}" \
    --service-account="${CALLOUT_SA_EMAIL}" \
    --use-http2 \
    --port=8080 \
    --ingress=internal \
    --no-default-url \
    --allow-unauthenticated \
    --cpu=1 \
    --memory=128Mi \
    --concurrency=100 \
    --min-instances=1 \
    --max-instances=50 \
    --quiet
```

### Token latency benchmarks and why cache it in RAM

Fetching a token on every `ext_proc` request directly from the Cloud Run metadata server adds
measurable latency, even when the metadata server returns its own cached token:

| Token source | Sample Count | avg | p95 | Max |
| :--- | :---: | :---: | :---: | :---: |
| **In-memory (RAM)** | — | < 1 µs | < 1 µs | < 1 µs |
| **Metadata server (cached token returned)** | 20,000 | 2.5 ms | 41 ms | 189 ms |
| **Metadata server (uncached, new token minted)** | 12 | 19 ms | 36 ms | 39 ms |

Even a cached hit to `metadata.google.internal` takes 2.5 ms avg, with spikes much higher. Reading from Go
process memory is under 1 µs. For speed and resource utilization caching the token in instance memory wins.
To reduce memory churn, and subsequent Go garbage collection, we pre-build the entire immutable
`*extprocv3.ProcessingResponse` protobuf at token refresh time keeping the hot path lean.

### CPU allocation: request-based is fine

The deployment uses Cloud Run's default request-based CPU, which allows `128Mi` of memory
instead of the `512Mi` minimum that `--no-cpu-throttling` requires. One concern I had with the request-based model is that the container is throttled when a request isn't active. My assumption was this behavior would prevent the background token refresh ticker from working. Wrong. I observed with
`--min-instances=1`, `--cpu-throttling`, and zero requests for several hours, the ticker still woke up and refreshed on schedule.
And even if that doesn't happen somehow, one request taking the hit for the rest of an uncached metadata lookup (`20-40 ms`) is not the end of the world.

### Refreshing the token 3 minutes before expiry

The Cloud Run metadata server mints tokens valid for 30 minutes (1800s). Until less than 4 minutes (240s) are remaining, the metadata server
returns the same cached token. To align with this behavior we refresh with 3 minutes (180s) remaining, enough time to ensure a new token is minted
and also give a little slack for the unexpected. These intervals are observed from testing and not found in the Cloud Run public documentation. Override with the `TOKEN_REFRESH_MARGIN_SECONDS` environment variable if it changes.

### Make sure new instances are ready to serve

On instance startup it fetches the initial OAuth token before the server binds its listening port ensuring the instance can accept and respond to requests immediately. This startup ordering complements fast scale out for bursty traffic patterns and avoids queueing on the instance itself.

### Why `--allow-unauthenticated`

When the Envoy based LB makes the callout it does not pass any auth headers so we reduce the possible clients that have a route to it:

| Flag | Effect |
| :--- | :--- |
| `--ingress=internal` | Rejects internet and external load balancer traffic |
| `--no-default-url` | No `*.run.app` URL or public endpoint at all |

> [!NOTE]
> Technically any traffic originating inside the VPC network, or the project's
> VPC Service Controls perimeter, can access the network path and receive an access token.
> The access scope is reduced as much as possible using:
> 1. **IAM least privilege:** The token belongs to a Service Account which has read access to objects in a single bucket and nothing else.
> 2. **OAuth scope downscoping:** The token is scoped to `https://www.googleapis.com/auth/devstorage.read_only` which only allows the token
> to be used for read-only Cloud Storage actions. If the Service Account were later accidentally granted write or non-Storage permissions, any token minted by the callout would not work for those actions.

---

## 5. Load balancer
Create the Load Balancer resources.

```bash
# Serverless NEG + backend service for the callout.
gcloud compute network-endpoint-groups create callout-serverless-neg \
    --region="${REGION}" \
    --network-endpoint-type=serverless \
    --cloud-run-service=gcs-auth-callout

gcloud compute backend-services create callout-backend-svc \
    --load-balancing-scheme=INTERNAL_MANAGED \
    --protocol=HTTP2 \
    --region="${REGION}"

gcloud compute backend-services add-backend callout-backend-svc \
    --network-endpoint-group=callout-serverless-neg \
    --network-endpoint-group-region="${REGION}" \
    --region="${REGION}"

# Backend bucket for the private bucket. No host or path rewrites required.
gcloud compute backend-buckets create gcs-regional-backend-bucket \
    --gcs-bucket-name="${BUCKET_NAME}" \
    --load-balancing-scheme=INTERNAL_MANAGED \
    --region="${REGION}"

# Frontend.
gcloud compute url-maps create ilb-gcs-url-map \
    --default-backend-bucket=gcs-regional-backend-bucket \
    --region="${REGION}"

gcloud compute target-http-proxies create ilb-gcs-target-proxy \
    --url-map=ilb-gcs-url-map \
    --url-map-region="${REGION}" \
    --region="${REGION}"

gcloud compute addresses create ilb-gcs-ip \
    --region="${REGION}" \
    --subnet="${SUBNET_NAME}" \
    --addresses="${ILB_IP}"

gcloud compute forwarding-rules create ilb-gcs-forwarding-rule \
    --load-balancing-scheme=INTERNAL_MANAGED \
    --network="${VPC_NAME}" \
    --subnet="${SUBNET_NAME}" \
    --subnet-region="${REGION}" \
    --address="${ILB_IP}" \
    --ports=80 \
    --target-http-proxy=ilb-gcs-target-proxy \
    --target-http-proxy-region="${REGION}" \
    --region="${REGION}"
```

---

## 6. Attach the service extension

Create the **Traffic Extension** config with value substitute and import it:

```bash
cat > /tmp/service-extension.yaml <<EOF
name: gcs-auth-traffic-extension
forwardingRules:
  - https://www.googleapis.com/compute/v1/projects/${PROJECT_ID}/regions/${REGION}/forwardingRules/ilb-gcs-forwarding-rule
loadBalancingScheme: INTERNAL_MANAGED
extensionChains:
  - name: inject-gcs-token-chain
    matchCondition:
      celExpression: "true"
    extensions:
      - name: gcs-auth-callout
        authority: gcs-auth-callout.internal
        service: https://www.googleapis.com/compute/v1/projects/${PROJECT_ID}/regions/${REGION}/backendServices/callout-backend-svc
        failOpen: false
        timeout: 10s
        supportedEvents:
          - REQUEST_HEADERS
EOF

gcloud service-extensions lb-traffic-extensions import gcs-auth-traffic-extension \
    --source=/tmp/service-extension.yaml \
    --location="${REGION}"
```

Additional explanation regarding some of the fields:
* `authority: gcs-auth-callout.internal`: Most useful for identifying the callout in logs and doesn't have any other real purpose here.
* `failOpen: false`: If an error to the callout occurs and the request were to continue, Cloud Storage would return a `403 Forbidden` error anyway. Better to error quickly with a `500 Internal Server Error`.
* `timeout: 10s`: Callout latency is typically under 10 ms, but could be higher during request bursts. Prefer to give more time for these to be served than giving up and returning a `500 Internal Server Error` early.

---

## 7. Verify

Create a test VM with no public IP and SSH in over IAP:

```bash
gcloud compute instances create client-vm \
    --zone="${ZONE}" \
    --subnet="${SUBNET_NAME}" \
    --machine-type=n4-highcpu-2 \
    --image-family=ubuntu-2604-lts-amd64 \
    --image-project=ubuntu-os-cloud \
    --no-address \
    --shielded-secure-boot

echo "Bucket name for the next step: ${BUCKET_NAME}"

# It may take a minute for the VM to boot; retry SSH on error
gcloud compute ssh client-vm --zone="${ZONE}" --tunnel-through-iap
```

**[client-vm]** Set the bucket name printed above, then fetch the private object through the
internal load balancer:

```bash
export BUCKET_NAME="<paste the bucket name printed above>"
export ILB_IP="10.20.1.50"

curl -i "http://${ILB_IP}/assets/hello-world.txt"
```

```http
HTTP/1.1 200 OK
content-type: text/plain
x-guploader-customer: cloud-storage

Private object served through a regional internal ALB backend bucket.
```

**[client-vm]** Confirm the bucket really is private when accessed directly, bypassing the load
balancer:

```bash
curl -sI "https://storage.googleapis.com/${BUCKET_NAME}/assets/hello-world.txt" | head -1
# HTTP/2 403
```

To watch the callout work, open
[Cloud Logging](https://console.cloud.google.com/logs/query) and filter on the Cloud Run service
`gcs-auth-callout`. You should see one startup line and one token refresh per 30-minute cycle:

```text
[httpRequest.requestMethod: POST] [httpRequest.status: 200] [httpRequest.responseSize: 1.11 KiB] [httpRequest.latency: 34 ms] http://gcs-auth-callout.internal/envoy.service.ext_proc.v3.ExternalProcessor/Process
Starting new instance. Reason: AUTOSCALING - Instance started due to configured scaling factors (e.g. CPU utilization, request throughput, etc.) or no existing capacity for current traffic.
2026/09/18 07:10:35 [INFO] [da90c1] Refreshed access token (expires in 1799s, next refresh in 26m59s).
2026/09/18 07:10:35 [INFO] [da90c1] Starting ext_proc callout server on :8080.
Default STARTUP TCP probe succeeded after 1 attempt for container "gcs-auth-callout-1" on port 8080.
```

---

## 8. Load test

**[client-vm]** From the same SSH session, install `hey` and drive load against the 32 KiB object:

```bash
sudo apt-get update && sudo apt-get install -y hey

# Steady state.
hey -n 10000 -c 100 "http://${ILB_IP}/assets/32kb.bin"

# Higher concurrency.
hey -n 40000 -c 400 "http://${ILB_IP}/assets/32kb.bin"
```

All results below are from `europe-west4` against `32kb.bin`, with the service deployed exactly as detailed above.

### Steady state 100 clients (`hey -c 100`) running in a loop

Looping of 10,000 requests total from 100 concurrent clients:

| Metric | Result |
| :--- | :--- |
| Throughput | ~3,800 requests per second |
| Latency | 25 ms @ avg, 45 ms @ p99, 111 ms max |
| Service extension callout | ~6 ms |
| Instances | 6, ~30% CPU each |
| Errors | **0** |

This request level is a factor of client concurrency (`-c 100`) and per request latency. With greater concurrency more requests could be served. Cloud Run scaled very quickly - on the order of hundreds of milliseconds to serving - supporting this workload easily. Looking at how scaling occurred, at 3,800 requests per second @ 6 ms each, we have roughly 21 concurrent requests. These requests are spread across 6 instances, or ~3.5 concurrent requests per instance. That is nowhere near the `--concurrency=100` limit, and the autoscaler confirms it below.

### Steady state 400 clients (`hey -c 400`) running in a loop

Looping of 40,000 requests total from 400 concurrent clients:

| Metric | Result |
| :--- | :--- |
| Throughput | ~12,750 requests per second |
| Latency | 28 ms @ avg, 44 ms @ p99, 682 ms max |
| Service extension callout | ~5 ms |
| Instances | 14, ~35% CPU each |
| Errors | **0** |

After scaling clients 4x I observed overall throughput scaling up nicely as well. The latency profile is similar, but with more requests the single max request was higher. The latency comes predominantly from Cloud Storage rather than the callout, and on whole the solution scales.

> [!NOTE]
> Cloud Storage auto-scaling provides an initial serving capacity of approximately 5,000 read requests per second.
> As this test went higher, before you run it you must ensure your bucket is scaled for more requests or mostly
> likely Cloud Storage will return errors, most commonly `429`, but can be `5xx`  as well.
> See [Request rate and access distribution guidelines](https://docs.cloud.google.com/storage/docs/request-rate) in the Cloud Storage
> documentation for all the details. Running the loop above with `-c 200` for 20 minutes should be enough to scale the bucket for this test, but if you see
> Cloud Storage sourced errors your request rate is probably increasing faster than the guidelines describe.

### Why so many instances? Ask the autoscaler

Rather than infer why Cloud Run picked a fleet size, you can read it directly. Cloud Monitoring
exposes a [recommended instances](https://docs.cloud.google.com/monitoring/api/metrics_gcp_p_z#gcp-run) metric including the `scaling_driver`. Here are values from the 100 client test, with both `--cpu=1` and again at `--cpu=2`:

| Recommendation reason | 1 vCPU | 2 vCPU |
| :--- | :---: | :---: |
| `System` | **6** | **6** |
| `CPU Utilization` | 3 | 2 |
| `Adaptive Concurrency Tuning` | 1 | 1 |
| `Concurrency Utilization` | 1 | 1 |

The autoscaler acts on the highest of these causing `system` to determine the instance count.

Three useful takeaways:
* **Concurrency**: The use of `--concurrency=100` never came close to influencing a scaling decision.
* **Adaptive concurrency tuning (ACT)**: CPU was never stressed enough to reduce concurrency and influence a scaling decision.
* **2 vCPU is unnecessary**: In both scenarios the `cpu` was less than `system` making small instances a good fit for this workload.

That last bullet is also the reason I settled on the 1 vCPU / 128 MiB instance shape for full testing. Going bigger would add costs and would add headroom that wouldn't be used.

### A note on Cloud Run auto-scaling settings

Especially for bursty traffic keep `--min-instances` at 1 or more and `--max-instances` high. A tight `--max-instances` removes the autoscaler's ability to scale, and when too many requests are pending and the Cloud Run balancer sees no way out, it will start erroring some requests. Most of the errors I chased during my testing came from exactly that: I had set `--max-instances` low on purpose to understand scaling behavior, but once Cloud Run `pending` latency was more than a few hundred ms I noticed the error rate climbing. The lesson is to let Cloud Run scale wide and fast rather than trying to work out whether 1, 2 or 4 instances is the right number. Initially I also expected `--concurrency` to be important in scaling, but the recommendation breakdown above shows it never produced a scaling decision. Keep it high so it doesn't artificially limit the Cloud Run balancer from sending load to a running instance.

---

## 9. Optional: HTTPS with a private CA

Depending on your use case you may want client requests to use HTTPS. Swap over to it using Cloud DNS, the Certificate Authority Service, and self-signed certificates so clients use `https://assets.corp.internal/...` instead of an HTTP and an IP address.

```bash
export COMPANY_NAME="corp"
export DOMAIN_NAME="assets.${COMPANY_NAME}.internal"
export DNS_ZONE_NAME="${COMPANY_NAME}-internal-zone"
export CA_POOL_ID="${COMPANY_NAME}-ca-pool"
export CA_ID="${COMPANY_NAME}-root-ca"

gcloud services enable dns.googleapis.com privateca.googleapis.com certificatemanager.googleapis.com
```

```bash
# Private DNS zone pointing at the ILB VIP.
gcloud dns managed-zones create "${DNS_ZONE_NAME}" \
    --dns-name="${COMPANY_NAME}.internal." \
    --visibility=private \
    --networks="${VPC_NAME}" \
    --description="Internal service zone"

gcloud dns record-sets create "${DOMAIN_NAME}." \
    --zone="${DNS_ZONE_NAME}" --type=A --ttl=300 --rrdatas="${ILB_IP}"
```

```bash
# Private root CA.
gcloud privateca pools create "${CA_POOL_ID}" --location="${REGION}" --tier=devops

gcloud privateca roots create "${CA_ID}" \
    --pool="${CA_POOL_ID}" \
    --location="${REGION}" \
    --subject="CN=${COMPANY_NAME} Internal Root CA, O=${COMPANY_NAME}" \
    --max-chain-length=2 \
    --auto-enable

gcloud beta services identity create --service=certificatemanager.googleapis.com --project="${PROJECT_ID}"

# Wait a few seconds for the above identity to propagate and then add the policy binding
gcloud privateca pools add-iam-policy-binding "${CA_POOL_ID}" \
    --location="${REGION}" \
    --member="serviceAccount:service-${PROJECT_NUMBER}@gcp-sa-certificatemanager.iam.gserviceaccount.com" \
    --role="roles/privateca.certificateRequester"
```

```bash
# Regional managed certificate, auto-renewed.
gcloud certificate-manager issuance-configs create "${COMPANY_NAME}-cas-config" \
    --location="${REGION}" \
    --ca-pool="projects/${PROJECT_ID}/locations/${REGION}/caPools/${CA_POOL_ID}"

gcloud certificate-manager certificates create ilb-cert \
    --location="${REGION}" \
    --domains="${DOMAIN_NAME}" \
    --issuance-config="${COMPANY_NAME}-cas-config"

# Wait for ACTIVE (~1 minute).
gcloud certificate-manager certificates describe ilb-cert \
    --location="${REGION}" --format='value(managed.state)'
```

Trust the root CA on `client-vm`:

```bash
gcloud privateca roots describe "${CA_ID}" \
    --pool="${CA_POOL_ID}" --location="${REGION}" \
    --format='value(pemCaCertificates)' > "${COMPANY_NAME}-root-ca.crt"

gcloud compute scp "${COMPANY_NAME}-root-ca.crt" client-vm:/tmp/ \
    --zone="${ZONE}" --tunnel-through-iap

gcloud compute ssh client-vm --zone="${ZONE}" --tunnel-through-iap --command="
    sudo cp /tmp/${COMPANY_NAME}-root-ca.crt /usr/local/share/ca-certificates/
    sudo update-ca-certificates"
```

Switch the frontend to port 443. The service extension is attached to the forwarding rule, so it
must be detached and re-imported around the swap:

```bash
gcloud compute target-https-proxies create ilb-gcs-https-proxy \
    --url-map=ilb-gcs-url-map \
    --url-map-region="${REGION}" \
    --certificate-manager-certificates=ilb-cert \
    --region="${REGION}"

gcloud service-extensions lb-traffic-extensions delete gcs-auth-traffic-extension \
    --location="${REGION}" --quiet

gcloud compute forwarding-rules delete ilb-gcs-forwarding-rule --region="${REGION}" --quiet

gcloud compute forwarding-rules create ilb-gcs-forwarding-rule \
    --load-balancing-scheme=INTERNAL_MANAGED \
    --network="${VPC_NAME}" \
    --subnet="${SUBNET_NAME}" \
    --subnet-region="${REGION}" \
    --address="${ILB_IP}" \
    --ports=443 \
    --target-https-proxy=ilb-gcs-https-proxy \
    --target-https-proxy-region="${REGION}" \
    --region="${REGION}"

gcloud service-extensions lb-traffic-extensions import gcs-auth-traffic-extension \
    --source=/tmp/service-extension.yaml \
    --location="${REGION}"
```

SSH back to the test VM:

```bash
gcloud compute ssh client-vm --zone="${ZONE}" --tunnel-through-iap
```

**[client-vm]** Fetch the object over HTTPS with no extra flags:

> [!NOTE] Certificate provisioning and propagation can take several minutes. If you encounter `curl: (35) TLS connect error: error:0A000410:SSL routines::ssl/tls alert handshake failure`, wait 5 to 10 minutes and try again.

```bash
curl -i https://assets.corp.internal/assets/hello-world.txt
```
