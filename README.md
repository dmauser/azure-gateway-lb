# Azure Gateway Load Balancer Lab

**Insert a pair of OPNsense firewalls into any public app's traffic path transparently, with no route tables, no SNAT and no VNet peering.**

![Azure](https://img.shields.io/badge/Azure-Gateway%20Load%20Balancer-0078D4?logo=microsoftazure&logoColor=white)
![OPNsense](https://img.shields.io/badge/OPNsense-26.7-D94F00?logo=opnsense&logoColor=white)
![FreeBSD](https://img.shields.io/badge/FreeBSD-15.1-AB2B28?logo=freebsd&logoColor=white)
![Bicep](https://img.shields.io/badge/IaC-Bicep-5C2D91)
![Validated](https://img.shields.io/badge/end--to--end-validated%20Dec%202026-2EA043)

This hands-on lab builds a complete **Gateway Load Balancer (GLB)** environment. A consumer web app sits behind a public load balancer, and its traffic is chained to a provider-side pair of active-active **OPNsense** NVAs. You then write firewall rules, watch packets inside the **VXLAN** tunnels, and see why GLB makes NVA insertion simple.

> [!TIP]
> In a hurry? Jump to the [Quick start](#quick-start). One command deploys everything in about 15–20 minutes.

---

## 📑 Contents

| | Section | What you get |
|---|---|---|
| 🎯 | [What you'll learn](#what-youll-learn) | Goals of the lab |
| 🗺️ | [Architecture](#architecture) | Topology, VXLAN tunnels and packet walk |
| ✅ | [Prerequisites](#prerequisites) | What you need before you start |
| 🚀 | [Quick start](#quick-start) | One-command deployment (recommended) |
| 🧭 | [Other ways to deploy](#other-ways-to-deploy) | Deploy to Azure button · step-by-step CLI |
| 🧪 | [Lab walkthrough](#lab-walkthrough) | Thirteen exercises, each with its expected result |
| 📚 | [Reference](#reference) | Settings, resources, addressing, constraints |
| 🧹 | [Cleanup](#cleanup) | Remove everything |

---

<a id="what-youll-learn"></a>

## 🎯 What you'll learn

- How a **public Load Balancer frontend is chained** to a Gateway Load Balancer, and how to remove the chain.
- How GLB delivers traffic to NVAs over **two VXLAN tunnels** (External VNI 801, Internal VNI 800), and which direction uses which.
- How to **filter inbound and outbound** traffic with OPNsense rules on the tunnel interfaces.
- How to keep an **active-active NVA pair** consistent with HA configuration sync.
- How the pair **survives losing an NVA**, and how to watch that from Azure Monitor.
- How to **tighten rules with aliases**, and how to **prove all of it** with tcpdump or the GUI packet capture.
- How **one NVA pair serves several consumers**, how to run **Suricata IDS/IPS** on the tunnels, and why the NICs need **MTU 4000**.

**New to GLB?** These are good primers:
[Microsoft Learn: Gateway Load Balancer](https://learn.microsoft.com/azure/load-balancer/gateway-overview) ·
[John Savill's deep dive (video)](https://www.youtube.com/watch?v=JLx7ZFzjdSs) ·
[Jose Moreno: What language does the Azure Gateway Load Balancer speak?](https://blog.cloudtrooper.net/2021/11/11/what-language-does-the-azure-gateway-load-balancer-speak/)

---

<a id="architecture"></a>

<details open>
<summary><h2>🗺️ Architecture</h2></summary>

![Lab network diagram](./media/base-diagram.png)

The **consumer** and the **provider** are separate VNets that use the *same* address space (`10.0.0.0/24`), with no peering and no VPN between them. The GLB chain is their only link. They can sit in different subscriptions or even different tenants.

| Side | Component | Role |
|---|---|---|
| Consumer | `consumer-elb` + `consumer-elb-pip` | Public Standard LB: HTTP 80 rule, SSH NAT 50000 → 22, frontend chained to the GLB |
| Consumer | `consumer-vm` | Ubuntu 22.04 (Trusted Launch) running nginx: *Test Website on consumer-vm* |
| Provider | `Gateway-LoadBalance` | Gateway LB: frontend `10.0.0.36`, HA-ports rule, VXLAN backend pool, TCP 443 probe |
| Provider | `provider-nva-Primary` / `-Secondary` | OPNsense 26.7 on FreeBSD 15.1, active-active, HA config sync |
| Provider | `External-LoadBalance` | Management only: WebGUI at `:50443` (primary) and `:50444` (secondary) |

### Inside the NVA: two tunnels, one bridge

Each NVA builds two VXLAN interfaces from its trusted NIC to the GLB frontend and bridges them together. **pf filters on the bridge members**, so your rules on `glbext` and `glbint` decide what passes. Nothing passes by default.

| OPNsense interface | Device | GLB tunnel | VNI / UDP | Carries |
|---|---|---|---|---|
| **glbext** (opt2) | `vxlan1` | External | 801 / 10801 | Traffic **from the Internet**: inbound requests, replies to outbound flows |
| **glbint** (opt1) | `vxlan0` | Internal | 800 / 10800 | Traffic **from the consumer**: app replies, outbound requests |
| glbbr (opt3) | `bridge0` | — | — | Whatever arrives on one tunnel leaves on the other, back to the GLB |

### Packet walk: an inbound HTTP request

```mermaid
sequenceDiagram
    autonumber
    participant C as Internet client
    participant E as consumer-elb (public IP)
    participant G as Gateway-LoadBalance
    participant N as OPNsense NVA
    participant V as consumer-vm
    C->>E: TCP SYN to :80
    E->>G: Chained frontend redirects to the GLB
    G->>N: VXLAN External (VNI 801) arrives on vxlan1 / glbext
    Note over N: pf evaluates the glbext rules
    N->>G: bridge0 forwards out vxlan0 (Internal, VNI 800)
    G->>E: Hand back to the consumer LB
    E->>V: Deliver to the backend
    V-->>C: The reply takes the mirror path: in on vxlan0, out on vxlan1
```

Outbound traffic starts at the consumer, so it enters on **vxlan0 / glbint** and leaves on **vxlan1 / glbext**. The consumer LB SNATs it first, so the NVA sees the consumer **public** IP as the source, not the VM's private IP.

<details>
<summary><b>Under the hood: VXLAN between GLB and the NVA</b></summary>

![GLB and VXLAN](./media/glb-vxlan-nva.png)

- Microsoft requires an NVA MTU of **at least 1550** for GLB. Both NICs here run at **4000**; the tunnels and the bridge run at 1500.
- The GLB health probe (from `168.63.129.16`) targets **TCP 443** on the trusted NIC.
- The GLB spreads flows across both NVAs with a 5-tuple hash, so **both NVAs need the same rules**.
- The full evidence (captures, flows and troubleshooting) is in [docs/debug/vxlan-proof.md](./docs/debug/vxlan-proof.md).

</details>

> [!NOTE]
> GLB chaining works with **public** Standard Load Balancer frontends (or instance-level public IPs). It covers north–south traffic, not east–west.

</details>

---

<a id="prerequisites"></a>

## ✅ Prerequisites

- An Azure subscription with quota for **5 B-series vCPUs** (2 × B2s NVAs + 1 × B1s consumer VM), 2 public IPs (4 with Bastion) and 3 load balancers.
- **Bash** with a current Azure CLI (`az login`). This works in Azure Cloud Shell, Linux, macOS, WSL and Git Bash on Windows.
- The FreeBSD 15.1 marketplace terms accepted once per subscription. `deploy.azcli` does this for you.

> [!WARNING]
> Some Enterprise Agreement and CSP subscriptions block third-party marketplace terms. If acceptance fails, ask your Azure administrator to allow `freebsd:freebsd-15_1:15_1-release-amd64-gen2-zfs`.

---

<a id="quick-start"></a>

<details open>
<summary><h2>🚀 Quick start</h2></summary>

```bash
git clone https://github.com/dmauser/azure-gateway-lb.git && cd azure-gateway-lb

export OPNSENSE_PASSWORD='<strong password for the OPNsense root user>'
bash deploy.azcli          # prompts for the consumer VM admin password
```

**What `deploy.azcli` does, in order:**

1. Accepts the FreeBSD 15.1 marketplace terms.
2. Deploys the **consumer** side: VNet, NSG, public LB and the nginx VM.
3. Deploys the **provider** side: a VNet, then the GLB, management LB and two OPNsense NVAs from [dmauser/opnazure](https://github.com/dmauser/opnazure) (scenario *GatewayLoadBalancer*). This takes about 15–20 minutes.
4. **Chains** `consumer-elb` to `Gateway-LoadBalance`, then prints the public IPs you need.

> [!IMPORTANT]
> When the script finishes, the chain is already active and the NVAs **deny everything by default**, so `curl` to the consumer IP times out. That is expected. [Exercise 3](#ex3) opens the door. Each NVA reboots into OPNsense about 1 minute after the deployment completes; allow about 5 minutes before you log in.

<details>
<summary><b>⚙️ Optional settings (environment variables)</b></summary>

| Variable | Default | Description |
|---|---|---|
| `ADMIN_PASSWORD` | *(prompt)* | Consumer VM admin password (12–72 chars, 3 of: upper, lower, digit, symbol). Set it for unattended runs. |
| `OPNSENSE_PASSWORD` | `opnsense` | OPNsense `root` password (WebGUI and SSH) on both NVAs. It is also the HA sync password. **Set it.** |
| `SUBSCRIPTION_ID` | current | Switch to this subscription before deploying. |
| `LOCATION` | `westus2` | Region for all resources. |
| `RG_CONSUMER` | `glb-consumer-rg` | Consumer resource group. |
| `RG_PROVIDER` | `glb-provider-rg` | Provider resource group. |
| `ADMIN_USERNAME` | `azureuser` | VM admin username. |
| `BASTION_DEPLOY` | `false` | `true` adds Azure Bastion to both VNets. |
| `OPN_VERSION` | `26.7` | OPNsense series. It must be built on FreeBSD 15 (26.7 or later). |
| `OPNAZURE_REF` | `master` | Branch, tag or commit of [dmauser/opnazure](https://github.com/dmauser/opnazure) whose template and bootstrap scripts build the NVAs. Pin a commit to freeze the lab. |
| `MGMT_SOURCE_IP` | `*` | Source allowed to the NVA WebGUI (50443/50444) and SSH, for example `203.0.113.10/32`. |

Example unattended run:

```bash
ADMIN_PASSWORD='<vm password>' OPNSENSE_PASSWORD='<opnsense password>' \
LOCATION=eastus2 RG_CONSUMER=glb-lab-consumer RG_PROVIDER=glb-lab-provider \
bash deploy.azcli
```

</details>

</details>

---

<a id="other-ways-to-deploy"></a>

<details>
<summary><h2>🧭 Other ways to deploy</h2></summary>

### Option B — Deploy to Azure (provider side only)

The NVA pair and the GLB come from [dmauser/opnazure](https://github.com/dmauser/opnazure), the same template `deploy.azcli` uses. In the portal wizard, choose the **GatewayLoadBalancer** scenario. It can create a new VNet or use an **existing VNet** with an untrusted and a trusted subnet.

[![Deploy To Azure](https://raw.githubusercontent.com/Azure/azure-quickstart-templates/master/1-CONTRIBUTION-GUIDE/images/deploytoazure.svg?sanitize=true)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fdmauser%2Fopnazure%2Fmaster%2FARM%2Fmain.json%3F/uiFormDefinitionUri/https%3A%2F%2Fraw.githubusercontent.com%2Fdmauser%2Fopnazure%2Fmaster%2Fbicep%2FuiFormDefinition.json)

| Parameter | Meaning |
|---|---|
| `scenarioOption` | `GatewayLoadBalancer` |
| `OpnSensePassword` | OPNsense `root` password for the WebGUI and SSH, also used for HA sync. If empty, it is `opnsense`; change it. |
| `ManagementSourceIP` | Source allowed to the WebGUI (50443/50444) and SSH, for example `203.0.113.10/32`. `*` allows any. |
| `existingvirtualNetwork` | `new` creates a VNet; `existing` uses the VNet and subnets you name. |

The GLB frontend and the NVA IPs are fixed hosts of the trusted subnet: **.4** for the GLB, **.5** for the primary NVA and **.6** for the secondary NVA (for example `10.0.0.36/.37/.38` in `10.0.0.32/27`). The deployment output `gatewayLoadBalancerFrontendId` is the ID you chain a consumer frontend to.

### Option C — Step by step with Azure CLI

Use this option to see every resource being built, or to put the consumer and the provider in **different subscriptions**. Run the commands in Bash (Cloud Shell works). Run `az account set --subscription <id>` before each side if they live in different subscriptions.

<details>
<summary><b>Consumer side (7 steps)</b></summary>

```bash
consumer_rg=glb-lab-consumer
consumer_location=centralus
consumervnetcidr="10.0.0.0/24"
consumersubnet="10.0.0.0/27"
consumerbastionsubnet="10.0.0.32/27"
mypip=$(curl -4 ifconfig.io -s)   # your public IP, used to scope SSH (set it by hand in Cloud Shell)
read -p 'Username: ' username && read -sp 'Password: ' password && echo
```

```bash
# 1) Resource group and VNet
az group create --name $consumer_rg --location $consumer_location --output none
az network vnet create --resource-group $consumer_rg --name consumer-vnet --location $consumer_location \
  --address-prefixes $consumervnetcidr --subnet-name vmsubnet --subnet-prefix $consumersubnet --output none

# 2) NSG: SSH from your IP only, HTTP from anywhere
az network nsg create --resource-group $consumer_rg --name consumer-nsg --location $consumer_location --output none
az network nsg rule create --resource-group $consumer_rg --nsg-name consumer-nsg --name AllowSSHRule \
  --direction Inbound --priority 100 --source-address-prefixes $mypip/32 --source-port-ranges '*' \
  --destination-address-prefixes '*' --destination-port-ranges 22 --access Allow --protocol Tcp --output none
az network nsg rule create --resource-group $consumer_rg --nsg-name consumer-nsg --name allow-http \
  --direction Inbound --priority 101 --source-address-prefixes '*' --source-port-ranges '*' \
  --destination-address-prefixes '*' --destination-port-ranges 80 --access Allow --protocol Tcp --output none
az network vnet subnet update --name vmsubnet --resource-group $consumer_rg --vnet-name consumer-vnet \
  --network-security-group consumer-nsg --output none

# 3) Public Load Balancer with an explicit public IP
az network public-ip create -g $consumer_rg -n consumer-elb-pip --sku Standard --allocation-method Static --output none
az network lb create -g $consumer_rg --name consumer-elb --sku Standard --public-ip-address consumer-elb-pip \
  --frontend-ip-name frontendip1 --backend-pool-name vmbackend --output none
az network lb probe create -g $consumer_rg --lb-name consumer-elb --name httpprobe --protocol tcp --port 80 --output none
az network lb rule create -g $consumer_rg --lb-name consumer-elb --name http-lb-rule --protocol TCP \
  --frontend-ip-name frontendip1 --backend-pool-name vmbackend --probe-name httpprobe \
  --frontend-port 80 --backend-port 80 --output none
az network lb inbound-nat-rule create -g $consumer_rg --lb-name consumer-elb -n sshnat --protocol Tcp \
  --frontend-port 50000 --backend-port 22 --output none

# 4) NIC and VM
az network nic create --resource-group $consumer_rg -n consumer-vm-nic --location $consumer_location \
  --subnet vmsubnet --vnet-name consumer-vnet --output none
az vm create -n consumer-vm -g $consumer_rg --image Ubuntu2204 --size Standard_B1s \
  --admin-username $username --admin-password $password --nics consumer-vm-nic \
  --location $consumer_location --no-wait --output none

# 5) Attach the NIC to the LB backend pool and the SSH NAT rule
az network nic ip-config address-pool add --address-pool vmbackend --ip-config-name ipconfig1 \
  --nic-name consumer-vm-nic --resource-group $consumer_rg --lb-name consumer-elb --output none
az network nic ip-config inbound-nat-rule add --inbound-nat-rule sshnat --ip-config-name ipconfig1 \
  --nic-name consumer-vm-nic --resource-group $consumer_rg --lb-name consumer-elb --output none

# 6) Install nginx and the test page
az vm wait -g $consumer_rg -n consumer-vm --created
az vm extension set --resource-group $consumer_rg --vm-name consumer-vm --name CustomScript \
  --publisher Microsoft.Azure.Extensions \
  --settings '{"commandToExecute": "apt-get -y update && apt-get -y install nginx && echo Test Website on consumer-vm > /var/www/html/index.html"}'

# 7) (Optional) Azure Bastion
az network vnet subnet create --resource-group $consumer_rg --name AzureBastionSubnet --vnet-name consumer-vnet \
  --address-prefixes $consumerbastionsubnet --output none
az network public-ip create --resource-group $consumer_rg --name consumer-bastion-pip --sku Standard --output none
az network bastion create --name consumer-bastion --sku Basic --public-ip-address consumer-bastion-pip \
  --resource-group $consumer_rg --vnet-name consumer-vnet --location $consumer_location
```

**Checkpoint (before chaining):** `curl http://$(az network public-ip show -g $consumer_rg -n consumer-elb-pip --query ipAddress -o tsv)` returns `Test Website on consumer-vm`.

</details>

<details>
<summary><b>Provider side (3 steps)</b></summary>

```bash
provider_rg=glb-lab-provider
provider_location=centralus
providervnetcidr="10.0.0.0/24"
providerexternalcidr="10.0.0.0/27"
providerinternalcidr="10.0.0.32/27"
providerbastionsubnet="10.0.0.64/27"
```

```bash
# 1) Resource group, VNet, external and internal subnets
az group create --name $provider_rg --location $provider_location --output none
az network vnet create --resource-group $provider_rg --name provider-vnet --location $provider_location \
  --address-prefixes $providervnetcidr --subnet-name external --subnet-prefix $providerexternalcidr --output none
az network vnet subnet create --name internal --resource-group $provider_rg --vnet-name provider-vnet \
  --address-prefix $providerinternalcidr --output none

# 2) Two OPNsense NVAs + GLB + management LB from dmauser/opnazure (about 15–20 minutes)
az deployment group create --name provider-nva-deploy --resource-group $provider_rg \
  --template-uri "https://raw.githubusercontent.com/dmauser/opnazure/master/ARM/main.json" \
  --parameters scenarioOption=GatewayLoadBalancer virtualMachineName=provider-nva virtualMachineSize=Standard_B2s \
    existingvirtualNetwork=existing virtualNetworkName=provider-vnet \
    existingUntrustedSubnetName=external existingTrustedSubnetName=internal \
    OpnSensePassword='<OPNsense root password>' ManagementSourceIP='*'

# 3) (Optional) Azure Bastion
az network vnet subnet create --resource-group $provider_rg --name AzureBastionSubnet --vnet-name provider-vnet \
  --address-prefixes $providerbastionsubnet --output none
az network public-ip create --resource-group $provider_rg --name provider-bastion-pip --sku Standard --output none
az network bastion create --name provider-bastion --sku Basic --public-ip-address provider-bastion-pip \
  --resource-group $provider_rg --vnet-name provider-vnet --location $provider_location
```

</details>

<details>
<summary><b>Build the chain (consumer ➜ provider)</b></summary>

Keep a test running (for example `while true; do curl -s -m 2 http://<consumer IP> || echo timeout; sleep 1; done`) while you chain, so you can watch the cut-over.

```bash
# In the provider subscription
glbfeid=$(az network lb frontend-ip show -g $provider_rg --lb-name Gateway-LoadBalance --name FW --query id -o tsv)

# In the consumer subscription
az network lb frontend-ip update -g $consumer_rg --lb-name consumer-elb --name frontendip1 \
  --public-ip-address consumer-elb-pip --gateway-lb $glbfeid --output none
```

The running test switches from `Test Website on consumer-vm` to timeouts within seconds. The traffic now goes through the NVAs, and they deny everything until you add rules.

![Chained frontend](./media/consumer-elb-chain.png)

</details>

> [!NOTE]
> In the exercises below, `RG_CONSUMER` and `RG_PROVIDER` mean your consumer and provider resource groups. For Option C, run `RG_CONSUMER=$consumer_rg RG_PROVIDER=$provider_rg` first.

</details>

---

<a id="lab-walkthrough"></a>

## 🧪 Lab walkthrough

Set these variables once. Every exercise uses them.

```bash
RG_CONSUMER=${RG_CONSUMER:-glb-consumer-rg}
RG_PROVIDER=${RG_PROVIDER:-glb-provider-rg}
consumer_pip=$(az network public-ip show -g "$RG_CONSUMER" -n consumer-elb-pip --query ipAddress -o tsv)
provider_pip=$(az network public-ip show -g "$RG_PROVIDER" -n provider-nva-PublicIP --query ipAddress -o tsv)
echo "App:  http://$consumer_pip"
echo "NVA1: https://$provider_pip:50443   NVA2: https://$provider_pip:50444"
```

<details>
<summary><h3>Exercise 1 — Verify the deployment</h3></summary>

```bash
# Consumer VM is running, with Trusted Launch
az vm get-instance-view -g "$RG_CONSUMER" -n consumer-vm \
  --query 'instanceView.statuses[?starts_with(code,`PowerState`)].code' -o tsv
az vm show -g "$RG_CONSUMER" -n consumer-vm --query securityProfile -o json

# Consumer cloud-init finished (run-command works even while the NVAs block SSH)
az vm run-command invoke -g "$RG_CONSUMER" -n consumer-vm --command-id RunShellScript \
  --scripts "cloud-init status" --query "value[0].message" -o tsv

# Both NVAs ran the bootstrap successfully (each VM deployment includes its Custom Script run)
az deployment group list -g "$RG_PROVIDER" \
  --query "[?starts_with(name,'provider-nva-')].{name:name, state:properties.provisioningState}" -o table
```

| Check | ✅ Expected |
|---|---|
| Power state | `PowerState/running` |
| Security profile | `"securityType": "TrustedLaunch"`, `secureBootEnabled: true`, `vTpmEnabled: true` |
| cloud-init (Quick start only; Option C uses the Custom Script extension) | `status: done` |
| NVA deployments | Every `provider-nva-*` row `Succeeded` (`provider-nva-deploy`, `-Primary`, `-Secondary`, their NICs, NSG and public IP) |

Then open **`https://<provider_pip>:50443`** and log in as **root** with your `OPNSENSE_PASSWORD`. Accept the self-signed certificate. The dashboard shows **OPNsense 26.7.x on FreeBSD 15.1** and the hostname **OPNsense-Primary**; port `50444` shows **OPNsense-Secondary**.

> [!TIP]
> **Manage the primary and sync to the secondary.** Under **System ▸ High Availability ▸ Settings**, the sync peer and its password are already configured. If you change the root password later, update the sync password there too.
>
> ![HA settings](./media/opn-system-ha-settings.png)

</details>

<details>
<summary><h3>Exercise 2 — Confirm the chain and the default deny</h3></summary>

```bash
az network lb frontend-ip show -g "$RG_CONSUMER" --lb-name consumer-elb --name frontendip1 \
  --query gatewayLoadBalancer.id -o tsv
curl -m 5 http://$consumer_pip
```

| Check | ✅ Expected |
|---|---|
| `gatewayLoadBalancer.id` | `…/loadBalancers/Gateway-LoadBalance/frontendIPConfigurations/FW` (an empty result means no chain) |
| `curl` | **Times out.** The SYN reaches the NVA on `vxlan1` and pf drops it, because no rule allows it yet. |

</details>

<a id="ex3"></a>

<details>
<summary><h3>Exercise 3 — Allow inbound HTTP</h3></summary>

1. On the **primary**, open **Firewall ▸ Rules** and click **+** (bottom right of the grid). In 26.7 all interfaces share this one page: the rule's interface is a field in the dialog. Set:
   - **Description:** `Allow HTTP to the consumer app`
   - **Interface (rule):** `glbext` · **Action:** `Pass` · **Direction:** `In` · **Version:** `IPv4`
   - **Protocol:** `TCP` · **Destination Port:** `HTTP (80)`
   - **Log:** ✔ (so the traffic shows in **Firewall ▸ Log Files ▸ Live View**)

   Click **Save**, then **Apply**.

   ![glbext rule](./media/opn-firewall-rules-glbext-http.png)

2. Test now, **before** you sync: `for i in $(seq 10); do curl -s -m 3 -o /dev/null -w "%{http_code} " http://$consumer_pip; done`. About half the requests return `200` and the rest time out (`000`), because the GLB hashes some flows to the secondary, which has no rule yet.
3. Go to **System ▸ High Availability ▸ Status** and click the ↻ button next to **Synchronize and reconfigure all**.

   ![HA sync](./media/opn-firewall-rules-glbext-hasync.png)

4. Run the test again. ✅ Every request returns `200`, and `curl http://$consumer_pip` prints **Test Website on consumer-vm**.

> [!NOTE]
> **SSH to consumer-vm through the chain:** the NVA sees the LB **frontend** port, before NAT. To allow `ssh -p 50000 azureuser@$consumer_pip`, add a glbext rule for **TCP 50000**, not 22.

</details>

<details>
<summary><h3>Exercise 4 — Allow outbound traffic</h3></summary>

1. From consumer-vm, try to reach the Internet. Use SSH (it needs the 50000 rule above), Bastion, or run-command:

   ```bash
   az vm run-command invoke -g "$RG_CONSUMER" -n consumer-vm --command-id RunShellScript \
     --scripts "curl -s -m 10 ifconfig.io || echo FAILED; nc -v -z -w 6 8.8.8.8 53" \
     --query "value[0].message" -o tsv
   ```

   ✅ Expected: `FAILED` and `nc: ... timed out`, because glbint has no rules yet.

2. On the primary, add a second rule in **Firewall ▸ Rules** (**+**): **Interface (rule):** `glbint` · **Action:** `Pass` · **Protocol:** `any`, source and destination `any`, **Log** ✔. **Save**, **Apply**, then sync to the secondary as in Exercise 3.

   ![glbint rule](./media/opn-firewall-rules-glbint-all.png)

   The grid now shows both rules:

   ![rules list](./media/opn-firewall-rules-list.png)

3. Run the same command again. ✅ `curl ifconfig.io` returns the **consumer ELB public IP** (the LB SNAT), and `Connection to 8.8.8.8 53 port [tcp/domain] succeeded!`

4. To see what the rule matched, click the rule's 🔍 (**Inspect**) button in **Firewall ▸ Rules**. It opens **Live View** filtered to that rule: every outbound flow from the consumer public IP, including the DNS probe to `8.8.8.8:53`.

   ![inspect](./media/opn-firewall-rules-glbint-inspect.png)

</details>

<a id="ex5"></a>

<details>
<summary><h3>Exercise 5 — Look inside the VXLAN tunnels</h3></summary>

SSH to an NVA with **Bastion** (`BASTION_DEPLOY=true`) or a **temporary NAT rule**:

```bash
az network lb inbound-nat-rule create -g "$RG_PROVIDER" --lb-name External-LoadBalance -n tmp-ssh-primary \
  --protocol Tcp --frontend-port 50022 --backend-port 22 --output none
az network nic ip-config inbound-nat-rule add -g "$RG_PROVIDER" --nic-name provider-nva-Primary-Untrusted-NIC \
  --ip-config-name ipconfig1 --lb-name External-LoadBalance --inbound-nat-rule tmp-ssh-primary --output none
ssh -p 50022 root@$provider_pip      # choose option 8 (Shell), then run /bin/sh
```

```sh
ifconfig vxlan0    # vxlan vni 800 local 10.0.0.37:10800 remote 10.0.0.36:10800 · mtu 1500
ifconfig vxlan1    # vxlan vni 801 local 10.0.0.37:10801 remote 10.0.0.36:10801 · mtu 1500
ifconfig bridge0   # member: vxlan0, member: vxlan1
ifconfig hn0; ifconfig hn1          # mtu 4000 on both NICs
sysctl net.link.bridge.pfil_member  # 1 = rules on the tunnel interfaces are enforced

tcpdump -nn -i hn1 'udp port 10800 or udp port 10801'   # the outer VXLAN packets
tcpdump -nn -i vxlan1 tcp port 80                       # inbound requests arrive here...
tcpdump -nn -i vxlan0 tcp port 80                       # ...and leave here, toward the app
```

What a live capture shows while you `curl` the app:

```text
hn1     10.0.0.36.52818 > 10.0.0.37.10801: UDP, length 74      <- External tunnel in
hn1     10.0.0.37.48512 > 10.0.0.36.10800: UDP, length 74      <- Internal tunnel out
vxlan1  <client>.52818 > <consumer_pip>.80: Flags [S]          <- original client packet, untouched
vxlan0  <client>.52818 > <consumer_pip>.80: Flags [S]          <- same packet, forwarded by bridge0
```

Without rules, you see the SYN on `vxlan1` and **nothing** on `vxlan0`: that is pf dropping it.

When you are done with the NVA shell, remove the temporary rule:

```bash
az network nic ip-config inbound-nat-rule remove -g "$RG_PROVIDER" --nic-name provider-nva-Primary-Untrusted-NIC \
  --ip-config-name ipconfig1 --lb-name External-LoadBalance --inbound-nat-rule tmp-ssh-primary --output none
az network lb inbound-nat-rule delete -g "$RG_PROVIDER" --lb-name External-LoadBalance -n tmp-ssh-primary --output none
```

</details>

<details>
<summary><h3>Exercise 6 — Bypass and restore the chain</h3></summary>

```bash
# Remove the chain: traffic goes straight to consumer-vm, and the NVAs see nothing
az network lb frontend-ip update -g "$RG_CONSUMER" --lb-name consumer-elb --name frontendip1 \
  --remove gatewayLoadBalancer --output none

# Restore it
glbfeid=$(az network lb frontend-ip show -g "$RG_PROVIDER" --lb-name Gateway-LoadBalance --name FW --query id -o tsv)
az network lb frontend-ip update -g "$RG_CONSUMER" --lb-name consumer-elb --name frontendip1 \
  --public-ip-address consumer-elb-pip --gateway-lb "$glbfeid" --output none
```

</details>

<a id="ex7"></a>

<details>
<summary><h3>Exercise 7 — Lose an NVA (high availability)</h3></summary>

The GLB probes each NVA on TCP 443 every 5 seconds. When one stops answering, the GLB sends all new flows to the healthy one. You change nothing on the consumer side.

1. Start a request loop in one terminal and leave it running:

   ```bash
   while true; do echo "$(date +%T) $(curl -s -m 2 -o /dev/null -w '%{http_code}' http://$consumer_pip)"; sleep 0.5; done
   ```

2. In a second terminal, **power off the secondary NVA without a clean shutdown**, which simulates a crash:

   ```bash
   az vm stop -g "$RG_PROVIDER" -n provider-nva-Secondary --skip-shutdown
   ```

   ✅ Expected: a few requests return `000` for about 5–10 seconds (flows that were hashed to the secondary when it died), then **every request returns `200`** from the primary. In the validation run, 3 of 310 requests failed, all within 7 seconds of the power-off.

3. Bring it back:

   ```bash
   az vm start -g "$RG_PROVIDER" -n provider-nva-Secondary --no-wait
   ```

   `--no-wait` matters: Azure reports the VM agent as unresponsive once OPNsense runs, so a plain `az vm start` can block for 15 minutes or more even though the NVA is back in about 2.

   ✅ OPNsense boots in 1–2 minutes, the probe turns healthy, and the GLB spreads flows across both NVAs again. Expect at most one or two failed requests while it rejoins (1 of 238 in the validation run). The rules you synced in Exercises 3–4 are still there after the reboot.

</details>

<a id="ex8"></a>

<details>
<summary><h3>Exercise 8 — Watch it from Azure Monitor</h3></summary>

The GLB reports the same story from the platform side. Run these during or after Exercise 7:

```bash
glb_id=$(az network lb show -g "$RG_PROVIDER" -n Gateway-LoadBalance --query id -o tsv)

# Health Probe Status per NVA (100 = healthy, 0 = down), last 5 minutes
az monitor metrics list --resource "$glb_id" --metric DipAvailability \
  --filter "BackendIPAddress eq '*'" --aggregation Average --interval PT1M --offset 10m \
  --query "value[0].timeseries[].{backend:metadatavalues[0].value, last5min:data[-5:].average}" -o json

# Data Path Availability of the GLB frontend
az monitor metrics list --resource "$glb_id" --metric VipAvailability \
  --aggregation Average --interval PT1M --offset 10m --query "value[0].timeseries[].data[-5:].average" -o tsv
```

What the validation run showed during Exercise 7:

| Backend | Before | Secondary powered off | After `az vm start` |
|---|---|---|---|
| `10.0.0.37` (primary) | 100 | **100** | 100 |
| `10.0.0.38` (secondary) | 100 | **0** | 67 for one minute, then 100 |

In the portal, open **Gateway-LoadBalance ▸ Monitoring ▸ Metrics**, select **Health Probe Status** (Avg), and click **Apply splitting** by **Backend IP Address** to get the same chart. Metrics arrive 1–3 minutes late, so allow for that. Microsoft recommends alerting on Health Probe Status split by backend IP: see [Load Balancer diagnostics](https://learn.microsoft.com/azure/load-balancer/load-balancer-standard-diagnostics).

</details>

<a id="ex9"></a>

<details>
<summary><h3>Exercise 9 — Allow only your IP (aliases)</h3></summary>

Exercise 3 allowed HTTP from anywhere. Now limit it to one source, using an alias you can reuse in other rules.

1. On the primary, open **Firewall ▸ Aliases**, click **+**, and create:
   - **Name:** `my_ip` · **Type:** `Host(s)` · **Content:** your public IP (`curl -4 ifconfig.io`)

   Click **Save**, then **Apply**.

   ![alias](./media/opn-firewall-alias-my-ip.png)

2. In **Firewall ▸ Rules**, click the ✏️ (edit) button on **Allow HTTP to the consumer app**, set **Source** to `my_ip`, **Save**, **Apply**, and sync to the secondary (**System ▸ High Availability ▸ Status**).

   ![rule with alias](./media/opn-firewall-rules-glbext-alias.png)

3. Test from both sides:
   - From your machine: `curl http://$consumer_pip` ✅ still returns the page.
   - From anywhere else, for example **Azure Cloud Shell**, a phone hotspot, or another VM: ⏱️ times out.

4. In **Firewall ▸ Log Files ▸ Live View**, type the other source's IP in **Quick search**. Its SYNs arrive on **glbext** and hit **Default deny / state violation rule**.

   ![blocked in Live View](./media/opn-firewall-live-view-blocked.png)

> [!NOTE]
> Aliases sync to the secondary along with the rules (**Aliases** is in the default HA sync list), so one sync covers both.

</details>

<a id="ex10"></a>

<details>
<summary><h3>Exercise 10 — Capture packets from the GUI</h3></summary>

This is Exercise 5 without SSH: OPNsense can capture on any interface, including the VXLAN tunnels, and give you a Wireshark file.

1. Open **Interfaces ▸ Diagnostics ▸ Packet Capture**. Set **Interface** to both `vxlan1 [glbext]` and `vxlan0 [glbint]`, **Protocol** `TCP`, **Port** `80`, then click **Start**.

   ![capture setup](./media/opn-packet-capture-setup.png)

2. Send a few requests: `for i in $(seq 10); do curl -s -o /dev/null http://$consumer_pip; done`. Some flows land on the secondary, so send more than one.
3. Open the **Jobs** tab, click ⏹ (**stop capture**), then 📄 (**view capture**).

   ![capture view](./media/opn-packet-capture-view.png)

   ✅ The view lists each interface's packets in turn. Every packet appears **on both tunnels**, about 20 µs apart: in on `vxlan1/glbext`, out on `vxlan0/glbint`. Replies take the reverse path. The client's address is unchanged; the image shows it as `x.x.x.x`.

4. Click ☁️ (**download capture**). You get a `.zip` with one `.pcap` per interface (`…_vxlan1.pcap`, `…_vxlan0.pcap`) to open in Wireshark.

</details>

<a id="ex11"></a>

<details>
<summary><h3>Exercise 11 — Add a second consumer to the same GLB</h3></summary>

One GLB frontend can serve **many** consumers. Each consumer chains its own public frontend to `Gateway-LoadBalance/FW`, and the same NVA pair inspects all of them. The consumers don't need peering, unique address space or even the same subscription. This second consumer reuses `10.0.0.0/24` on purpose.

1. Build `consumer2` (VNet, NSG, public LB, nginx VM) with the same Bicep template the Quick start uses (about 5 minutes):

   ```bash
   RG_CONSUMER2=${RG_CONSUMER2:-glb-consumer2-rg}
   LOCATION=${LOCATION:-westus2}
   read -sp 'consumer2-vm password: ' ADMIN_PASSWORD && echo

   az group create -n "$RG_CONSUMER2" -l "$LOCATION" -o none
   az network vnet create -g "$RG_CONSUMER2" -n consumer-vnet --address-prefixes 10.0.0.0/24 \
     --subnet-name vmsubnet --subnet-prefix 10.0.0.0/27 -o none
   az network nsg create -g "$RG_CONSUMER2" -n consumer-nsg -o none
   az network nsg rule create -g "$RG_CONSUMER2" --nsg-name consumer-nsg -n allow-http --priority 101 \
     --direction Inbound --access Allow --protocol Tcp --destination-port-ranges 80 -o none
   az network vnet subnet update -g "$RG_CONSUMER2" --vnet-name consumer-vnet -n vmsubnet \
     --network-security-group consumer-nsg -o none

   az network public-ip create -g "$RG_CONSUMER2" -n consumer2-elb-pip --sku Standard --allocation-method Static -o none
   az network lb create -g "$RG_CONSUMER2" -n consumer2-elb --sku Standard --public-ip-address consumer2-elb-pip \
     --frontend-ip-name frontendip1 --backend-pool-name vmbackend -o none
   az network lb probe create -g "$RG_CONSUMER2" --lb-name consumer2-elb -n httpprobe --protocol tcp --port 80 -o none
   az network lb rule create -g "$RG_CONSUMER2" --lb-name consumer2-elb -n http-lb-rule --protocol Tcp \
     --frontend-ip-name frontendip1 --backend-pool-name vmbackend --probe-name httpprobe \
     --frontend-port 80 --backend-port 80 -o none

   az deployment group create -g "$RG_CONSUMER2" -n consumer2-vm-deploy --template-file bicep/consumer-vm.bicep \
     --parameters adminUsername=azureuser adminPassword="$ADMIN_PASSWORD" virtualMachineName=consumer2-vm -o none
   az network nic ip-config address-pool add -g "$RG_CONSUMER2" --nic-name consumer2-vm-nic \
     --ip-config-name ipconfig1 --lb-name consumer2-elb --address-pool vmbackend -o none
   # The shared cloud-init writes "consumer-vm"; give the second app its own page
   az vm run-command invoke -g "$RG_CONSUMER2" -n consumer2-vm --command-id RunShellScript \
     --scripts "cloud-init status --wait >/dev/null; echo 'Test Website on consumer2-vm' > /var/www/html/index.html" -o none

   consumer2_pip=$(az network public-ip show -g "$RG_CONSUMER2" -n consumer2-elb-pip --query ipAddress -o tsv)
   curl http://$consumer2_pip     # Test Website on consumer2-vm (not chained yet)
   ```

2. Chain it to the **same** GLB frontend:

   ```bash
   glbfeid=$(az network lb frontend-ip show -g "$RG_PROVIDER" --lb-name Gateway-LoadBalance --name FW --query id -o tsv)
   az network lb frontend-ip update -g "$RG_CONSUMER2" --lb-name consumer2-elb --name frontendip1 \
     --public-ip-address consumer2-elb-pip --gateway-lb "$glbfeid" -o none
   ```

3. Test both apps. With the Exercise 3 and 4 rules in place, both answer straight away: `glbext TCP 80` doesn't name a destination, so it covers every consumer.

   ```bash
   for ip in $consumer_pip $consumer2_pip; do
     echo -n "$ip: "; for i in $(seq 10); do curl -s -m 3 -o /dev/null -w "%{http_code} " http://$ip; done; echo
   done
   ```

   ✅ `200` ten times for each app. Both are inspected by the same two NVAs.

4. **Tell the flows apart.** The NVA sees the original packet inside the tunnel, so the **destination is each consumer's ELB public IP** (`$consumer_pip` or `$consumer2_pip`). That address is the per-consumer handle for rules, captures and logs. To prove it, add a glbext rule **above** the generic one: **Action** `Block`, **Protocol** `TCP`, **Destination** `<consumer2_pip>/32`, **Destination port** `80`, **Log** ✔, description `Block HTTP to consumer2`. Then **Apply** and sync.

   ![Per-consumer rule](./media/opn-ex11-per-consumer-rule.png)

   ✅ consumer1 still returns `200` and consumer2 now times out (`000`) on every request: one NVA pair with a different policy for each consumer. In **Firewall ▸ Log Files ▸ Live View**, search `HTTP to`: the **Destination** column shows which app each flow belongs to, and the **Label** shows which rule matched it.

   ![Two consumers in Live View](./media/opn-ex11-liveview-two-consumers.png)

5. Delete the block rule, **Apply** and sync. Keep consumer2 for now if you plan to do Exercise 12. To remove it: `az group delete -n "$RG_CONSUMER2" --yes --no-wait`. Deleting the group also removes its chain.

> [!TIP]
> Outbound traffic from a consumer reaches the NVA **after** that consumer's LB SNAT, so on `glbint` the **source** is the consumer's ELB public IP. For a production design, put each consumer's public IPs in an **alias** (`Firewall ▸ Aliases`) and write rules against the alias rather than single addresses.

</details>

<a id="ex12"></a>

<details>
<summary><h3>Exercise 12 — Suricata IDS/IPS on the tunnels</h3></summary>

OPNsense ships Suricata in **Services ▸ Intrusion Detection**. The NVA sees each app's traffic in clear text inside the tunnels, so the IDS can inspect it.

1. On the primary, open **Services ▸ Intrusion Detection ▸ Administration ▸ Settings** and turn on **advanced mode**. Set:
   - **Enabled** ✔ · **Capture mode** `PCAP live mode (IDS)`
   - **Interfaces:** `glbext`, `glbint`
   - **Home networks:** add **each consumer's ELB public IP** (`<consumer_pip>/32`, `<consumer2_pip>/32`)

   Click **Apply**.

   ![IDS settings](./media/opn-ex12-ids-settings.png)

   > [!IMPORTANT]
   > Home networks is the key setting. Many ET rules are directional (`$HOME_NET` → `$EXTERNAL_NET`), and the private defaults (10/8, 172.16/12, 192.168/16) never appear inside the GLB tunnels. The NVA sees **public** addresses only: the client's, and the consumer frontend's.

2. On the **Download** tab, enable `ET open/emerging-attack_response`, `emerging-scan` and `emerging-user_agents`, then click **Download & Update Rules**.
3. Trigger two test alerts, one in each direction:

   ```bash
   # Inbound: a scanner user agent against the app
   for i in $(seq 4); do curl -s -o /dev/null -A "Mozilla/5.00 (Nikto/2.1.6) (Evasions:None) (Test:Port-Check)" http://$consumer_pip/; done

   # Outbound: a malware user agent from consumer-vm to the Internet
   az vm run-command invoke -g "$RG_CONSUMER" -n consumer-vm --command-id RunShellScript \
     --scripts "for i in 1 2 3 4; do curl -s -o /dev/null -w '%{http_code} ' -A BlackSun http://example.com/; done" \
     --query "value[0].message" -o tsv
   ```

4. Open the **Alerts** tab. ✅ `ET SCAN Nikto Web App Scan in Progress` (SID 2002677), with the client as the source and `<consumer_pip>:80` as the destination. ✅ `ET USER_AGENTS Suspicious User Agent (BlackSun)` (SID 2008983), sourced from the **consumer ELB public IP** (the LB SNAT). Action is `allowed`: IDS mode only watches.

   ![IDS alerts](./media/opn-ex12-ids-alerts.png)

   You may see an alert twice, once per interface: the bridge forwards the same packet from one tunnel to the other, and Suricata listens on both. Some alerts also fire only once per period (the Nikto rule has a threshold).

5. **Optional: IPS.** On **Settings**, set **Capture mode** to `Netmap (IPS)` and **Apply**. Then on **Services ▸ Intrusion Detection ▸ Policy**, add a policy: **Rulesets** the three above, **Action** `Alert`, **New action** `Drop`. **Apply**.

   ![Drop policy](./media/opn-ex12-ips-policy.png)

   Re-run the BlackSun test. ✅ Requests that hit this NVA now fail (`000`), normal requests still return `200`, and the alerts show `blocked`. Netmap inline mode works on the VXLAN interfaces in OPNsense 26.7.

   ![IPS blocked](./media/opn-ex12-ips-blocked.png)

> [!WARNING]
> **What we learned validating the IPS on this lab:**
> - **HA sync copies the IDS settings and policy, but not the downloaded rule files.** The secondary runs Suricata with no rules until it downloads them, so only about half the flows are protected. To fix it without opening the secondary, add a **Schedule** (cron job *Update and reload intrusion detection rules*) on the primary. Cron is synced, so the job also runs on the secondary.
> - **A dropped flow can poison later connections to the same server.** The consumer LB's outbound SNAT reuses a few source ports for each destination. When Suricata drops a flow mid-connection, pf keeps an `ESTABLISHED` state for it (up to 24 h), and a later clean connection that lands on the same 5-tuple is silently dropped. That affects clean requests to the same destination too. After you test the IPS, clear the states in **Firewall ▸ Diagnostics ▸ States** (or reset the state table) on **both** NVAs.
> - Restarting or reloading Suricata in netmap mode can drop a few packets. Schedule rule updates (for example daily), not every few minutes.
> - Set **Capture mode** back to `PCAP live mode (IDS)` and disable the drop policy when you're done.

</details>

<a id="ex13"></a>

<details>
<summary><h3>Exercise 13 — Why the NICs are MTU 4000 but the tunnels are 1500</h3></summary>

GLB adds a VXLAN header to every packet it sends to an NVA. The consumer VNet carries packets up to **1500** bytes. Wrapped in VXLAN, a full-size packet arrives at the NVA's trusted NIC as a **1550-byte** frame. Microsoft requires an NVA MTU of **at least 1550** for this reason.

| Layer | Size |
|---|---|
| Inner IP packet from the consumer (VNet MTU) | 1500 |
| + inner Ethernet header | + 14 |
| + VXLAN header | + 8 |
| + outer UDP header | + 8 |
| + outer IP header | + 20 |
| **= outer IP packet on `hn1`** | **1550** |

So the lab sets:

- **`hn0` / `hn1` = 4000.** The NIC that terminates the tunnels must accept 1550-byte frames, with headroom.
- **`vxlan0` / `vxlan1` / `bridge0` = 1500.** They carry the *inner* packets, which can never exceed the 1500-byte VNet MTU, and bridge members must all have the same MTU.

1. Look at the settings. On the primary, **Interfaces ▸ [LAN]** (`hn1`) shows **MTU 4000**. The glbext, glbint and glbbr interfaces have no MTU override and run at 1500. You can also check with `ifconfig` from [Exercise 5](#ex5).

   ![LAN MTU 4000](./media/opn-ex13-lan-mtu-4000.png)

2. Measure a baseline. Put a 1 MB file on consumer-vm and download it, along with the small home page:

   ```bash
   az vm run-command invoke -g "$RG_CONSUMER" -n consumer-vm --command-id RunShellScript \
     --scripts "head -c 1048576 /dev/urandom > /var/www/html/big.bin && chmod 644 /var/www/html/big.bin" -o none

   echo big:;   for i in $(seq 12); do curl -s -m 10 -o /dev/null -w "%{size_download} " http://$consumer_pip/big.bin; done; echo
   echo small:; for i in $(seq 12); do curl -s -m 5  -o /dev/null -w "%{size_download} " http://$consumer_pip/; done; echo
   ```

   ✅ Twelve `1048576` and twelve `28`.

3. Break it. On the **primary only**, set **Interfaces ▸ [LAN] ▸ MTU** to `1500`, then **Save** and **Apply changes**. If the browser tab keeps spinning after Apply, open the GUI in a new tab.

   ![LAN MTU 1500](./media/opn-ex13-lan-mtu-1500-broken.png)

4. Run the same test again:

   ```text
   big:
   0 1048576 0 0 1048576 1048576 1048576 0 1048576 1048576 1048576 1048576
   small:
   28 28 28 28 28 28 28 28 28 28 28 28
   ```

   This is a classic **MTU black hole**. Small responses and every TCP handshake still work. But full-size data segments become 1550-byte frames that the primary's `hn1` can no longer receive, so the flows the GLB hashes to the primary stall at 0 bytes. There's no ICMP error and no counter in **Interfaces ▸ Overview** to point at the cause. The secondary still has MTU 4000, so its share of flows keeps working.

5. Set the MTU back to `4000`, **Save** and **Apply**. ✅ All twelve large downloads succeed again.

> [!NOTE]
> `ping -M do -s 1472` is the usual tool for this, but it doesn't work from consumer-vm. The consumer LB's outbound SNAT carries TCP and UDP only, so `ping 8.8.8.8` fails even with the glbint `any` rule in place. Use a large TCP transfer, as above.

</details>

### ✅ Results at a glance

| Test | No rules (default) | glbext TCP 80 + glbint any (synced) |
|---|---|---|
| `curl http://<consumer_pip>` | ⏱️ times out: SYN seen on vxlan1, dropped | ✅ `Test Website on consumer-vm` |
| consumer-vm ➜ `curl ifconfig.io` | ⏱️ times out: SYN seen on vxlan0, dropped | ✅ returns the consumer ELB public IP |
| `ssh -p 50000` to consumer-vm | ⏱️ times out | ⏱️ times out until you allow **TCP 50000** on glbext |
| Rule on the primary only, no sync | — | ⚠️ about 50% success (flows hashed to the secondary are dropped) |
| Chain removed | ✅ direct to consumer-vm; the NVAs see no packets | ✅ same |
| Secondary NVA powered off | — | ✅ a few failures for ~5–10 s, then 100% on the primary |
| Source restricted to `my_ip` alias | — | ✅ your IP passes; other sources hit Default deny on glbext |
| Second consumer chained to the same `FW` ([Ex 11](#ex11)) | ⏱️ times out | ✅ both apps answer through the same NVA pair; a rule on the consumer's ELB IP isolates one app |
| Suricata on glbext/glbint ([Ex 12](#ex12)) | — | ✅ IDS (PCAP): Nikto and BlackSun alerts · ✅ IPS (Netmap) + drop policy: `blocked`, once rules are downloaded on **both** NVAs |
| `hn1` MTU set to 1500 on one NVA ([Ex 13](#ex13)) | — | ⚠️ small responses OK; 1 MB downloads stall at 0 bytes on flows hashed to that NVA |

### Going further

- **IDS/IPS:** [Exercise 12](#ex12) covers the basics. For tuning, see the [OPNsense IDS docs](https://docs.opnsense.org/manual/ips.html).
- **Layer 7:** explore the OPNsense web proxy and application-control features. See the [OPNsense docs](https://docs.opnsense.org/).
- **Deeper debugging:** [VXLAN proof](./docs/debug/vxlan-proof.md) · [Troubleshooting](./docs/troubleshooting.md) · [Boot diagnostics](./docs/debug/boot-diagnostics.md) · [Serial console](./docs/debug/serial-console.md)

---

<a id="reference"></a>

<details>
<summary><h2>📚 Reference</h2></summary>

<details>
<summary><b>Resources created by <code>deploy.azcli</code></b></summary>

**Consumer** (`$RG_CONSUMER`)

| Resource | Details |
|---|---|
| `consumer-vnet` | `10.0.0.0/24`: `vmsubnet` `/27` (+ `AzureBastionSubnet` when Bastion is on) |
| `consumer-nsg` | SSH and HTTP inbound |
| `consumer-elb-pip` | Standard, static |
| `consumer-elb` | Standard; HTTP 80 rule + probe; SSH NAT 50000 → 22; frontend `frontendip1` chained to the GLB |
| `consumer-vm` | Ubuntu 22.04 Gen2, Trusted Launch, nginx via cloud-init |

**Provider** (`$RG_PROVIDER`)

| Resource | Details |
|---|---|
| `provider-vnet` | `10.0.0.0/24`: `external` `/27`, `internal` `/27` (+ Bastion) |
| `Gateway-LoadBalance` | Gateway LB, frontend `FW` static `10.0.0.36`; HA ports; tunnels Internal 800/10800 and External 801/10801; TCP 443 probe |
| `External-LoadBalance` + `provider-nva-PublicIP` | Management NAT: 50443 → primary:443, 50444 → secondary:443; outbound SNAT for the NVAs |
| `provider-nva-Primary` | FreeBSD 15.1 ➜ OPNsense 26.7, trusted NIC `10.0.0.37` |
| `provider-nva-Secondary` | Same as the primary, trusted NIC `10.0.0.38` |

</details>

<details>
<summary><b>How an NVA is built</b></summary>

The NVAs, the GLB and the management LB are deployed by the **GatewayLoadBalancer** scenario of [dmauser/opnazure](https://github.com/dmauser/opnazure) (`ARM/main.json`); this repo only adds the consumer side, the chain and the exercises.

1. Azure deploys the marketplace image `freebsd:freebsd-15_1:15_1-release-amd64-gen2-zfs` (Standard Gen2).
2. The Custom Script extension (`CustomScriptForLinux` 1.5) `fetch`es [`configureopnsense.sh`](https://github.com/dmauser/opnazure/blob/master/scripts/configureopnsense.sh) from opnazure with the role `GLB-Primary` or `GLB-Secondary`.
3. The script writes the OPNsense GLB config (`glb-config-active-active-primary.xml` or `glb-config.xml` in [opnazure/scripts](https://github.com/dmauser/opnazure/tree/master/scripts)). It fills in the VXLAN endpoints, gateway, HA peer, hostname and the bcrypt password hash.
4. `opnsense-bootstrap -r 26.7` converts FreeBSD to OPNsense. WALinuxAgent and a boot hook (`25-glb-vxlan`) that re-asserts tunnels, MTU and bridge members are installed. The VM then reboots into OPNsense.

</details>

### Known constraints

| Area | Constraint |
|---|---|
| **Image** | Use a current FreeBSD minor release. An EOL image runs a long `freebsd-update` at first boot and fails with `OSProvisioningTimedOut`. |
| **OPNsense version** | `opnsense-bootstrap` installs only series built on the VM's FreeBSD major version: FreeBSD 15 needs **26.7+**. |
| **Custom Script** | FreeBSD supports only `CustomScriptForLinux` 1.x, which breaks on Python ≥ 3.12 and on `fileUris` with Python ≥ 3.11. That is why the script is `fetch`ed inside `/bin/sh -c`. |
| **Trusted Launch** | FreeBSD marketplace images don't support it. The NVAs are Standard Gen2; the consumer VM uses Trusted Launch. |
| **Addressing** | The trusted subnet hosts **.4 / .5 / .6** are reserved for GLB, primary and secondary. They are written into the OPNsense config at deploy time. |
| **MTU** | GLB requires ≥ 1550. Both NICs run at 4000; vxlan0, vxlan1 and bridge0 run at 1500. Bridge members must share one MTU. |
| **Filtering** | Keep `net.link.bridge.pfil_member=1` (the default). With `0`, everything passes unfiltered. |
| **Bootstrap source** | The NVAs download the template and scripts from dmauser/opnazure at deploy time. Set `OPNAZURE_REF` to a commit to pin them. |
| **Management** | Only HTTPS is exposed (50443/50444). For SSH, use Bastion or a temporary NAT rule ([Exercise 5](#ex5)). |
| **VM agent** | After the NVAs reboot into OPNsense, Azure reports the VM agent as *unresponsive*. `az vm run-command` and Custom Script updates on the NVAs hang, so manage them through the WebGUI or SSH. |

</details>

---

<a id="cleanup"></a>

## 🧹 Cleanup

```bash
az group delete -n "${RG_CONSUMER:-glb-consumer-rg}" --yes --no-wait
az group delete -n "${RG_PROVIDER:-glb-provider-rg}" --yes --no-wait
az group delete -n "${RG_CONSUMER2:-glb-consumer2-rg}" --yes --no-wait   # only if you did Exercise 11

# Optional: wait until both are gone before you redeploy with the same names
az group wait --deleted -n "${RG_CONSUMER:-glb-consumer-rg}"
az group wait --deleted -n "${RG_PROVIDER:-glb-provider-rg}"
```

---

<sub>OPNsense provisioning on Azure comes from [dmauser/opnazure](https://github.com/dmauser/opnazure). Architecture decision records: [docs/architecture](./docs/architecture/). The NVAs are deployed from opnazure's GatewayLoadBalancer scenario. The archived single-NVA template lives in [`archived/`](./archived/) and is no longer maintained.</sub>
