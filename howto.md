### Command Cheat Sheet

| :----------------------------------------------- | :-------------------------------------------------------- |
| Task 					           | Command 					               |
| :----------------------------------------------- | :-------------------------------------------------------- |
| **Build all 8 VMs (first time)**                 | `sudo ./lab-manager.sh build`                             |
| **Boot 1 VM**                                    | `sudo ./lab-manager.sh start 1`                           |
| **Boot 4, 6, or 8 VMs & auto-clean on Enter**    | `sudo ./lab-manager.sh group 4`                           |
| **Inject single-VM network latency/loss**        | `sudo ./lab-manager.sh fault 2 net-lag` / `net-loss`      |
| **Inject single-VM disk stall/throttling**       | `sudo ./lab-manager.sh fault 3 disk-slow` / `disk-freeze` |
| **Simulate sudden power cut on `vm1`** 	   | `sudo ./lab-manager.sh fault 1 power-cut`                 |
| **Clear all faults on `vm2`**                    | `sudo ./lab-manager.sh fault 2 heal-all`                  |
| **Run a 60s automated chaos campaign**           | `sudo ./lab-manager.sh chaos degraded-node 60`            |
| **Wipe & reset 1 VM (or all) to clean snapshot** | `sudo ./lab-manager.sh reset 1` / `reset all`             |

**live status dashboard command** (`./lab-manager.sh status`) that displays which VMs are running, their IPs, active `tc` network faults, and disk throttles in a single table, let me know!

/opt/qemu/lab/
├── config.sh        # Part 1: Shared paths, VM topology map, bridges, logger
├── network.sh       # Part 2: Ephemeral bridges, TAP interfaces, isolated iptables
├── fault.sh         # Part 3: QEMU monitor & tc netem faults + chaos campaigns
└── lab-manager.sh   # Part 4: Main CLI (build, reset, start, group, fault, chaos)

