# nftable-missioncontrol integration

How to run the [nftable-missioncontrol](https://github.com/merfik/nftable-missioncontrol)
control panel against this lab and enrol lab VMs as cluster nodes. This is the
integration that validates cluster-path changes before they ship.

## Topology

| Piece | Where | Notes |
|---|---|---|
| Panel VM `nftmc-panel` | standalone libvirt domain, **outside the lab lifecycle** | overlay on `images/master-debian.qcow2`; 2 vCPU / 2 GiB; NICs: `dc3-oob` + `default` (WAN) |
| Panel assets | `/opt/nft/nftmc-panel-vm/` (outside the lab tree) | overlay, `seed.iso`, domain XML, SSH key, README |
| Node VMs | tier3-dc roster members | `deploy/install.sh --role node`; needs WAN for apt — in tier3-dc only `mmr-a`/`mmr-b` have a WAN NIC |

Panel OOB address: **10.255.0.99** static — deliberately outside the roster
statics (`.11`–`.22`) and the dc3-oob DHCP pool (`.100`–`.199`). The panel VM
is not in any profile roster, so `lab-manager.sh` build/start/stop/destroy/
provision never touch it; its assets, overlay and seed live outside `.state/`.

`mmr-a` needs a RAM bump before the node role (MariaDB + API + nginx do not
fit the 512 MB fabric baseline): `VM_RAM_MB[mmr-a]=1024` in the profile **and**
the live domain (`virsh shutdown` → `setmaxmem`/`setmem --config` → `start`)
until the next lab rebuild.

## Panel network gotcha: `05-dc3-ens3.network`

The baked image ships a netplan catch-all (`match: en*`, DHCP). On `dc3-oob`
a DHCP server *answers*, so networkd wins the race against the seed's ifupdown
static config — ens3 came up with a pool address **and** injected an OOB
default route at metric 100 that outranked the WAN default. Fix (inside the
panel VM, persists in the overlay):

```ini
# /etc/systemd/network/05-dc3-ens3.network  (05- beats netplan's 10-)
[Match]
Name=ens3

[Address]
Address=10.255.0.99/24
```

This is the inverse of the server-guest lesson in `profiles/tier3-dc/guest-fabric.sh`:
on the path networks DHCP *fails*, so ifupdown statics survive the catch-all;
on `dc3-oob` DHCP *succeeds*, so networkd takes ownership. Making networkd the
owner (with the right address) is the stable answer in both directions.

## Node enrolment (mTLS, agentless)

The panel connects outbound to each node's nginx over mutual TLS — no inbound
ports on the panel, no agent on nodes. Certificates: the node issues a
self-signed server cert (DNS SAN) and a client CA that signs the panel's CSR;
the panel pins the node's server SHA-256.

```bash
# 0. panel: make node hostnames resolvable (cert SANs are DNS names, not IPs)
echo "10.255.0.11 mmr-a" | sudo tee -a /etc/hosts   # on the panel VM

# 1. node: install + issue node identity (prints the server pin)
sudo ./deploy/install.sh --role node --yes
sudo ./deploy/cluster.sh node init mmr-a

# 2. panel: register + generate the panel client CSR
sudo ./deploy/cluster.sh main add mmr-a "https://mmr-a" "<pin>"
#    -> /etc/nftmc/cluster/<id>.{key,csr}  (dir is 0700 nftmc: read via sudo cat)

# 3. node: sign the panel CSR (copy <id>.csr over first)
sudo ./deploy/cluster.sh node accept <id>.csr mmr-a
#    -> /etc/nftmc/cluster/incoming/mmr-a.crt

# 4. panel: install the signed cert (copy the .crt back first)
sudo ./deploy/cluster.sh main install-cert <id> mmr-a.crt
sudo ./deploy/cluster.sh main status        # -> online
```

## Verifying end-to-end

```bash
# login, then:
curl -H "Authorization: Bearer $TOKEN" http://<panel>/api/v1/cluster/servers
curl -X POST      -H "Authorization: Bearer $TOKEN" \
     http://<panel>/api/v1/cluster/servers/1/test        # live node probe
# allowlisted proxy call through to the node (module prefixes:
# firewall, network, system, diagnostics, users, audit, metrics):
curl -H "Authorization: Bearer $TOKEN" \
     http://<panel>/api/v1/cluster/servers/1/proxy/system/services
```

## Why this integration matters

Three v0.8.0 regressions were caught *only* by running the panel against live
nodes: a prepared-SELECT fetch bug that broke every DB read (login included),
a `Content-Length: 0` rejection that broke all panel→node calls, and a
`verify.sh` login check that passed on plain-text error bodies. All fixed —
see the nftmc `CHANGELOG.md [0.8.0] Fixed`. Run this setup before shipping
changes to cluster, auth or HTTP code paths.

## Lifecycle notes

- Lab `destroy -y` does not touch the panel VM (roster-only iteration), but
  `net_teardown` removes `dc3-oob`: the panel keeps running (WAN unaffected)
  and loses OOB connectivity until the lab is rebuilt (the rebuild redefines
  `dc3-oob` with the same subnet; the panel's static `.99` needs no
  reservation).
- The panel VM runs the nftmc tree from its `nftmc-src/` copy. After nftmc
  changes: copy the tree over, `cmake --build`, `install` the binary, restart
  `nftmc-api` (the old binary is kept as `nftmc-api.bak`).
