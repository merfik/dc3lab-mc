"""Allowlisted action registry for DC3 Control.

Every management action is a fixed argv template with typed, validated
parameters. Targets (hosts, networks) must exist in the live snapshot; no
user-supplied string becomes a shell argument.
"""

from __future__ import annotations

from typing import Any

DEFAULT_PROFILE = "tier3-dc"

# Parameter limits
PERCENT_MIN, PERCENT_MAX = 1, 100
LAG_MIN, LAG_MAX = 1, 5000
JITTER_MIN, JITTER_MAX = 0, 1000

# Actions that support a native --dry-run in the lab CLI.
DRY_RUN_NATIVE = {
    "fault.link-down",
    "fault.link-up",
    "fault.net-loss",
    "fault.net-lag",
    "fault.partition",
    "fault.reset",
}


def _hosts(snapshot: dict[str, Any]) -> list[str]:
    return [node.get("id") for node in snapshot.get("nodes", []) if isinstance(node, dict)]


def _managed_networks(snapshot: dict[str, Any]) -> list[str]:
    return [
        net.get("name")
        for net in snapshot.get("networks", [])
        if isinstance(net, dict) and net.get("managed") is True
    ]


def _host_attached_to(host: str, network: str, snapshot: dict[str, Any]) -> bool:
    for node in snapshot.get("nodes", []):
        if not isinstance(node, dict) or node.get("id") != host:
            continue
        for nic in node.get("networks", []):
            if isinstance(nic, dict) and nic.get("name") == network:
                return True
    return False


class ActionError(ValueError):
    """Raised when action parameters are invalid."""


def list_actions() -> list[dict[str, Any]]:
    return [_meta(aid) for aid in sorted(ACTIONS)]


def _meta(aid: str) -> dict[str, Any]:
    action = ACTIONS[aid]
    return {
        "id": aid,
        "label": action["label"],
        "description": action["description"],
        "risk": action["risk"],
        "role": action["role"],
        "dry_run_native": aid in DRY_RUN_NATIVE,
        "confirm": action["confirm"],
        "params": action["params"],
    }


def get_action(aid: str) -> dict[str, Any]:
    if aid not in ACTIONS:
        raise ActionError(f"unknown action: {aid}")
    return ACTIONS[aid]


def validate_params(aid: str, params: dict[str, Any], snapshot: dict[str, Any]) -> dict[str, Any]:
    action = get_action(aid)
    profile = (snapshot.get("lab") or {}).get("profile", DEFAULT_PROFILE)
    cleaned: dict[str, Any] = {"profile": profile}
    hosts = _hosts(snapshot)
    networks = _managed_networks(snapshot)

    for param in action["params"]:
        name = param["name"]
        ptype = param["type"]
        required = param.get("required", True)
        value = params.get(name, param.get("default"))

        if value is None and required:
            raise ActionError(f"missing required parameter: {name}")

        if value is None:
            continue

        if ptype == "string":
            if not isinstance(value, str):
                raise ActionError(f"parameter {name} must be a string")
            if not value.strip():
                raise ActionError(f"parameter {name} must not be empty")
            cleaned[name] = value.strip()

        elif ptype == "integer":
            if not isinstance(value, int) or isinstance(value, bool):
                raise ActionError(f"parameter {name} must be an integer")
            minimum = param.get("minimum")
            maximum = param.get("maximum")
            if minimum is not None and value < minimum:
                raise ActionError(f"parameter {name} must be >= {minimum}")
            if maximum is not None and value > maximum:
                raise ActionError(f"parameter {name} must be <= {maximum}")
            cleaned[name] = value

        elif ptype == "enum":
            if value not in param["values"]:
                raise ActionError(f"parameter {name} must be one of {param['values']}")
            cleaned[name] = value

        elif ptype == "host":
            if value not in hosts:
                raise ActionError(f"unknown host: {value} (known: {', '.join(hosts) or 'none'})")
            cleaned[name] = value

        elif ptype == "network":
            if value not in networks:
                raise ActionError(f"unknown or unmanaged network: {value}")
            cleaned[name] = value

        else:
            raise ActionError(f"unsupported parameter type: {ptype}")

    # Cross-field validation.
    if aid == "fault.link-down" or aid == "fault.link-up":
        host = cleaned.get("host"); network = cleaned.get("network")
        if host and network and not _host_attached_to(host, network, snapshot):
            raise ActionError(f"host {host} is not attached to network {network}")
    if aid == "fault.net-loss" or aid == "fault.net-lag":
        host = cleaned.get("host"); network = cleaned.get("network")
        if host and network and not _host_attached_to(host, network, snapshot):
            raise ActionError(f"host {host} is not attached to network {network}")
    if aid == "fault.partition":
        a = cleaned.get("net_a"); b = cleaned.get("net_b")
        if a and b and a == b:
            raise ActionError("partition networks must be distinct")
        if a and a not in networks:
            raise ActionError(f"unknown or unmanaged network: {a}")
        if b and b not in networks:
            raise ActionError(f"unknown or unmanaged network: {b}")

    return cleaned


def build_argv(aid: str, cleaned: dict[str, Any]) -> list[str]:
    profile = cleaned.pop("profile")
    action = ACTIONS[aid]
    return action["argv_builder"](profile, cleaned)


ACTIONS: dict[str, dict[str, Any]] = {}


def _register(aid, *, label, description, risk, role, confirm, params, argv_builder):
    ACTIONS[aid] = {
        "label": label,
        "description": description,
        "risk": risk,
        "role": role,
        "confirm": confirm,
        "params": params,
        "argv_builder": argv_builder,
    }


_register(
    "vm.start",
    label="Start node",
    description="Start a stopped lab VM (lab-manager.sh start).",
    risk="medium",
    role="operator",
    confirm=True,
    params=[
        {"name": "host", "type": "host", "required": True},
    ],
    argv_builder=lambda profile, p: ["lab-manager.sh", "--profile", profile, "--host", p["host"], "start"],
)

_register(
    "vm.stop",
    label="Stop node",
    description="Gracefully stop a running lab VM (lab-manager.sh stop).",
    risk="medium",
    role="operator",
    confirm=True,
    params=[
        {"name": "host", "type": "host", "required": True},
    ],
    argv_builder=lambda profile, p: ["lab-manager.sh", "--profile", profile, "--host", p["host"], "stop"],
)

_register(
    "vm.reboot",
    label="Reboot node",
    description="Reboot a running lab VM; starts stopped ones (lab-manager.sh reboot).",
    risk="medium",
    role="operator",
    confirm=True,
    params=[
        {"name": "host", "type": "host", "required": True},
    ],
    argv_builder=lambda profile, p: ["lab-manager.sh", "--profile", profile, "--host", p["host"], "reboot"],
)

_register(
    "fault.link-down",
    label="Link down",
    description="Force a guest NIC link down on a network (fault.sh link-down).",
    risk="low",
    role="operator",
    confirm=True,
    params=[
        {"name": "host", "type": "host", "required": True},
        {"name": "network", "type": "network", "required": True},
    ],
    argv_builder=lambda profile, p: ["fault.sh", "--profile", profile, "link-down", p["host"], "--net", p["network"]],
)

_register(
    "fault.link-up",
    label="Link up",
    description="Restore a guest NIC link (fault.sh link-up).",
    risk="low",
    role="operator",
    confirm=True,
    params=[
        {"name": "host", "type": "host", "required": True},
        {"name": "network", "type": "network", "required": True},
    ],
    argv_builder=lambda profile, p: ["fault.sh", "--profile", profile, "link-up", p["host"], "--net", p["network"]],
)

_register(
    "fault.net-loss",
    label="Packet loss",
    description="Add packet loss to a host NIC via netem (fault.sh net-loss).",
    risk="low",
    role="operator",
    confirm=True,
    params=[
        {"name": "host", "type": "host", "required": True},
        {"name": "network", "type": "network", "required": True},
        {"name": "percent", "type": "integer", "required": True, "minimum": PERCENT_MIN, "maximum": PERCENT_MAX},
    ],
    argv_builder=lambda profile, p: ["fault.sh", "--profile", profile, "net-loss", p["host"], str(p["percent"]), "--net", p["network"]],
)

_register(
    "fault.net-lag",
    label="Network delay",
    description="Add delay to a host NIC via netem (fault.sh net-lag).",
    risk="low",
    role="operator",
    confirm=True,
    params=[
        {"name": "host", "type": "host", "required": True},
        {"name": "network", "type": "network", "required": True},
        {"name": "ms", "type": "integer", "required": True, "minimum": LAG_MIN, "maximum": LAG_MAX},
        {"name": "jitter_ms", "type": "integer", "required": False, "minimum": JITTER_MIN, "maximum": JITTER_MAX, "default": 0},
    ],
    argv_builder=lambda profile, p: [
        "fault.sh", "--profile", profile, "net-lag", p["host"], str(p["ms"]),
        str(p.get("jitter_ms", 0)), "--net", p["network"],
    ],
)

_register(
    "fault.partition",
    label="Path partition",
    description="Drop traffic between two managed bridges (fault.sh partition).",
    risk="medium",
    role="operator",
    confirm=True,
    params=[
        {"name": "net_a", "type": "network", "required": True},
        {"name": "net_b", "type": "network", "required": True},
    ],
    argv_builder=lambda profile, p: ["fault.sh", "--profile", profile, "partition", p["net_a"], p["net_b"]],
)

_register(
    "fault.reset",
    label="Reset faults",
    description="Remove all injected faults and limits (fault.sh reset).",
    risk="high",
    role="operator",
    confirm=True,
    params=[],
    argv_builder=lambda profile, p: ["fault.sh", "--profile", profile, "reset"],
)
