# DNSBL Resolver Placement Experiments

This repository contains the experiment code for the manuscript "Evaluating On-Device Recursive DNS for DNSBL-Based Mail Inspection: Completion, Latency, and Deployment Trade-offs".
It provides the controlled testbed experiments (E1–E3, together with the packet-capture runs used for the latency decomposition) and the live-network cache check (E0).

Requirements: Windows 10/11 with WSL 2 and at least 20 logical CPUs.

## Steps

### 1. Install Ubuntu 22.04 (PowerShell)

Installs the Linux environment in which the testbed runs.

```powershell
wsl --install -d Ubuntu-22.04
```

### 2. Enable systemd (Ubuntu, then PowerShell)

Enables systemd, which the testbed uses to assign CPUs and memory to each host.

```bash
printf '[boot]\nsystemd=true\n' | sudo tee /etc/wsl.conf
```

```powershell
wsl --shutdown
```

### 3. Get the code (Ubuntu)

Downloads this repository to `C:\dnsbl-resolver` so that both Ubuntu and Windows can use it.

```bash
git clone https://github.com/lactucis/Evaluating-On-Device-Recursive-DNS-for-DNSBL-Based-Mail-Inspection.git /mnt/c/dnsbl-resolver
cd /mnt/c/dnsbl-resolver
```

### 4. Install the testbed software (Ubuntu)

Installs BIND 9, Rspamd, tcpdump, and the other tools used by the testbed.

```bash
sudo bash testbed/setup/install.sh
```

### 5. Install BIND for E0 (PowerShell)

Downloads BIND 9.16.37 for Windows, verifies it, and prepares the local resolver used in E0.

```powershell
cd C:\dnsbl-resolver
powershell -ExecutionPolicy Bypass -File e0\setup_e0.ps1
```

### 6. Run the experiments

Checks the testbed, runs E1–E3 (about 3.5 h) and the packet-capture runs (about 35 min), and then summarizes the results (Ubuntu).

```bash
sudo bash testbed/tests/acceptance.sh
sudo bash testbed/experiments/run_all.sh
sudo bash testbed/experiments/run_lpu.sh
bash testbed/experiments/analyze.sh
```

Runs E0, which compares query times through a public resolver and a local resolver (PowerShell).

```powershell
powershell -ExecutionPolicy Bypass -File e0\run_e0.ps1
```

### 7. Check the results

The results are written to the following locations.

| Path | Content |
|---|---|
| `results/<time>_<A\|B\|C>_<run>/` | One run: `messages.csv` (per message), `resources.csv` (CPU and memory), `summary.json` |
| `results/aggregate_conditions.csv` | E1–E3 per condition |
| `results/lpu_summary.csv` | Latency components L, P, U |
| `results/first_seen.csv` | Share of checks for sender addresses not seen before in the run |
| `figures/fig4_*.svg`–`fig6_*.svg` | Result figures |
| `results/e0/<time>/measurements.csv` | E0 query times |
