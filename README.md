# DigitalOcean NAT gateway policy routing

`nat-netplan.sh` sends ordinary outbound IPv4 traffic through a VPC NAT gateway on `eth1`. Traffic sourced from the public interface, including replies to public SSH connections, uses the original gateway on `eth0`. The script preserves routes to DigitalOcean metadata and directly connected VPC networks.

## Requirements

Use a traditional Ubuntu Droplet with static IPv4 on `eth0` and `eth1`, Netplan with systemd-networkd, and a NAT gateway in the Droplet's VPC. The script expects a single Netplan file at `/etc/netplan/50-cloud-init.yaml`, the original public default route, and no conflicting policy rules or custom static routes. The outbound IP test requires curl.

## Enable and verify

Copy the script to the Droplet. From a private SSH session in the same VPC or the DigitalOcean Recovery Console, preview the configuration and start a trial.

```bash
sudo bash nat-netplan.sh check
sudo bash nat-netplan.sh enable
```

These commands use the VPC's default NAT gateway. To select a specific gateway, pass its **Routing table IP** as the last argument to both commands.

Type `trial` when prompted. Keep your private SSH or console session open and avoid rebooting during the five-minute trial. On the Droplet, check the outbound public IPv4 address.

```bash
bash nat-netplan.sh test
```

The command queries `api.ipify.org`. Compare the reported address with the NAT gateway's **public IP** in the DigitalOcean control panel. From your computer, open a fresh SSH connection to the Droplet's public IP. If the Droplet serves private clients, verify the relevant service from another Droplet in the same VPC.

If the checks pass, run `sudo bash nat-netplan.sh confirm` before the trial expires to keep the configuration across reboots. If a check fails, leave the trial unconfirmed so the script restores the original configuration.

## Command reference

| Command | Purpose |
| --- | --- |
| `sudo bash nat-netplan.sh check [NAT_ROUTING_IP]` | Validate and display the candidate configuration without applying it. |
| `sudo bash nat-netplan.sh enable [NAT_ROUTING_IP]` | Start a five-minute trial with automatic rollback. |
| `bash nat-netplan.sh test` | Print the outbound public IPv4 address. |
| `sudo bash nat-netplan.sh status` | Show the managed state, live IPv4 routes, and policy rules. |
| `sudo bash nat-netplan.sh confirm` | Persist the active trial configuration. |
| `sudo bash nat-netplan.sh disable` | Restore the original configuration, including during a trial. |
| `bash nat-netplan.sh help` | Show built-in help. |
