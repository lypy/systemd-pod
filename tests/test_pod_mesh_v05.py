"""Hermetic pytest suite for systemd-pod v0.5.0 Anchorless Deterministic Protocol."""

from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import os
import struct
import subprocess
import sys
from ipaddress import IPv6Address
from pathlib import Path
from typing import Any

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
CTL_PATH = REPO_ROOT / "host" / "usr" / "lib" / "systemd" / "pod-mesh-ctl"
RUNTIME_PATH = REPO_ROOT / "host" / "usr" / "lib" / "systemd" / "pod-runtime"


def _load_ctl():
    loader = importlib.machinery.SourceFileLoader("pod_mesh_ctl_v05", str(CTL_PATH))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[loader.name] = mod
    spec.loader.exec_module(mod)
    return mod


ctl = _load_ctl()

N0 = IPv6Address("2001:db8::1")
N1 = IPv6Address("2001:db8::2")
N2 = IPv6Address("2001:db8::3")
N3 = IPv6Address("2001:db8::4")
RR0 = IPv6Address("2001:db8:ff::1")
RR1 = IPv6Address("2001:db8:ff::2")
CLUSTER = [N0, N1, N2]

POD_V6 = IPv6Address("2001:db8:30::10")
CHILD_V6 = IPv6Address("2001:db8:30::11")
NAT0_V6 = IPv6Address("2001:db8:30::640")
NAT1_V6 = IPv6Address("2001:db8:30::641")


def _host_ready(addr: IPv6Address, mem: int = 256, cpu: int = 200) -> ctl.FlowSpecRule:
    return ctl.FlowSpecRule(
        dst=addr,
        src=addr,
        state=ctl.PodWireState.READY,
        svc=ctl.ServiceKind.HOST_CAPACITY,
        mem_16m=mem,
        cpu_pct=cpu,
    )


def _host_drained(addr: IPv6Address) -> ctl.FlowSpecRule:
    return ctl.FlowSpecRule(
        dst=addr,
        src=addr,
        state=ctl.PodWireState.STOPPED,
        svc=ctl.ServiceKind.HOST_CAPACITY,
    )


def _pod(name: str = "pod-mesh-app", v6: IPv6Address = POD_V6, **kw: Any) -> ctl.PodSpec:
    return ctl.PodSpec(name=name, v6=v6, masked=kw.pop("masked", False), **kw)


def _pod_rule(dst: IPv6Address, src: IPv6Address, state: ctl.PodWireState) -> ctl.FlowSpecRule:
    return ctl.FlowSpecRule(
        dst=dst,
        src=src,
        state=state,
        svc=ctl.ServiceKind.POD_RECORD,
    )


def _base_hosts(hosts: list[IPv6Address] = CLUSTER, mem: int = 256, cpu: int = 200) -> list[ctl.FlowSpecRule]:
    return [_host_ready(h, mem=mem, cpu=cpu) for h in hosts]


def _eligible(dst: IPv6Address, hosts: list[IPv6Address] = CLUSTER) -> list[ctl.FlowSpecRule]:
    return [_pod_rule(dst, h, ctl.PodWireState.ELIGIBLE) for h in hosts]


def _parse_bgp_pdus(data: bytes) -> list[tuple[int, bytes]]:
    out: list[tuple[int, bytes]] = []
    pos = 0
    while pos + 19 <= len(data):
        marker, plen, ptype = struct.unpack_from("!16sHB", data, pos)
        assert marker == ctl.BGP_MARKER
        out.append((ptype, data[pos : pos + plen]))
        pos += plen
    assert pos == len(data)
    return out


def _extract_safi133_tuples(
    data: bytes,
) -> list[tuple[bool, IPv6Address, IPv6Address, int, int, int, int]]:
    """Return list of (is_withdraw, dst, src, state, dstp, srcp, pktlen)."""
    out: list[tuple[bool, IPv6Address, IPv6Address, int, int, int, int]] = []
    for ptype, pdu in _parse_bgp_pdus(data):
        if ptype != 2:
            continue
        wlen = struct.unpack_from("!H", pdu, 19)[0]
        alen = struct.unpack_from("!H", pdu, 21 + wlen)[0]
        pos = 23 + wlen
        end = pos + alen
        while pos < end:
            flags, code = pdu[pos], pdu[pos + 1]
            if flags & 0x10:
                attr_len = struct.unpack_from("!H", pdu, pos + 2)[0]
                hdr = 4
            else:
                attr_len = pdu[pos + 2]
                hdr = 3
            val = pdu[pos + hdr : pos + hdr + attr_len]
            pos += hdr + attr_len
            if code in (14, 15) and len(val) >= 3:
                afi, safi = struct.unpack_from("!HB", val, 0)
                if (afi, safi) != (2, 133):
                    continue
                is_w = code == 15
                nlri_off = 3 if is_w else 5
                while nlri_off < len(val):
                    nlen = val[nlri_off]
                    nlri = val[nlri_off + 1 : nlri_off + 1 + nlen]
                    nlri_off += 1 + nlen
                    assert nlen == 53
                    dst = IPv6Address(nlri[3:19])
                    src = IPv6Address(nlri[22:38])
                    _, _, state, _, _, dstp, _, _, srcp, _, _, pktlen = (
                        ctl.FLOWSPEC_NUMERIC_COMPONENTS.unpack(nlri[38:])
                    )
                    out.append((is_w, dst, src, state, dstp, srcp, pktlen))
    return out


def _setup_mesh_env(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    env_lines: list[str],
    pod_units: dict[str, str] | None = None,
) -> tuple[Path, Path, Path]:
    etc_dir = tmp_path / "etc"
    run_dir = tmp_path / "run"
    usr_dir = tmp_path / "usr"
    state_dir = tmp_path / "state"
    for d in (etc_dir, run_dir, usr_dir, state_dir):
        d.mkdir(parents=True, exist_ok=True)
    monkeypatch.setattr(ctl, "UNIT_DIRS", [etc_dir, run_dir, usr_dir])
    monkeypatch.setattr(ctl, "RUN_UNITS_DIR", run_dir)
    monkeypatch.setattr(ctl, "STATE_DIR", state_dir)
    monkeypatch.setattr(ctl, "NOTIFY_SOCK", state_dir / "notify.sock")
    monkeypatch.setattr(ctl, "COMPOSED_FRR_DIR", tmp_path / "frr-composed")
    lines = ["[Service]", *[f"Environment={ln}" for ln in env_lines]]
    (etc_dir / "pod-bgp.service").write_text("\n".join(lines) + "\n", encoding="utf-8")
    if pod_units:
        for uname, content in pod_units.items():
            fname = uname if uname.endswith(".service") else f"{uname}.service"
            (etc_dir / fname).write_text(content, encoding="utf-8")
    return etc_dir, run_dir, state_dir


def _write_lazy_pod_unit(
    etc_dir: Path,
    name: str = "pod-mesh-lazy",
    v6: IPv6Address = POD_V6,
    wake_vips: str = "",
    extra_unit: str = "",
    extra_service: str = "",
) -> None:
    lines = ["[Unit]"]
    if extra_unit:
        lines.append(extra_unit)
    lines.extend([
        "[Service]",
        f"Environment=POD_MESH_V6={v6}",
        "Environment=POD_MESH_STARTUP=sleep",
    ])
    if wake_vips:
        lines.append(f"Environment=POD_MESH_WAKE_VIPS={wake_vips}")
    if extra_service:
        lines.append(extra_service)
    (etc_dir / f"{name}.service").write_text("\n".join(lines) + "\n", encoding="utf-8")


# ---------------------------------------------------------------------------
# 1. Facts-Only Wire Contract, 54 B SAFI 133 NLRI & FRR RIB Parsing
# ---------------------------------------------------------------------------


def test_pod_wire_state_strictly_seven_factual_states_and_clean_state_subdirs():
    expected = {
        "ELIGIBLE": 1,
        "READY": 2,
        "STOPPED": 3,
        "VETOED": 4,
        "OWNED_RUNNING": 6,
        "OWNED_PAUSED": 7,
        "WAKING": 9,
    }
    assert {m.name: int(m.value) for m in ctl.PodWireState} == expected
    assert len(ctl.PodWireState) == 7

    for legacy in ("CLAIM_INTENT", "CLAIM_GRANT", "RELEASED", "SPLIT_VOID"):
        assert not hasattr(ctl.PodWireState, legacy)

    assert ctl.OWNED_WIRE_STATES == frozenset({
        ctl.PodWireState.OWNED_PAUSED,
        ctl.PodWireState.WAKING,
        ctl.PodWireState.OWNED_RUNNING,
        ctl.PodWireState.READY,
    })

    assert ctl._STATE_SUBDIRS == ("stopped", "vetoed", "veto_kind", "ready", "paused", "waking")
    for deleted_dir in (
        "claiming",
        "grants",
        "owned-epoch",
        "released",
        "released-epoch",
        "split-voids",
        "auto-unevict",
        "anchor-boot-ready",
    ):
        assert deleted_dir not in ctl._STATE_SUBDIRS

    for deleted_action in (
        "claim",
        "unclaim",
        "grant",
        "ungrant",
        "release",
        "unrelease",
        "split-void",
        "unsplit-void",
    ):
        assert ctl.build_notify_packet(deleted_action, POD_V6, N0, 256, 200) is None


@pytest.mark.parametrize("state", list(ctl.PodWireState))
@pytest.mark.parametrize("is_withdraw", [False, True])
def test_encode_safi133_nlri_54b_pod_record_roundtrip(state: ctl.PodWireState, is_withdraw: bool):
    # Even if mem/cpu arguments are passed for POD_RECORD, v0.5.0 strictly encodes dstp=1, srcp=0, pktlen=0.
    nlri = ctl.encode_safi133_nlri(POD_V6, N0, state, ctl.ServiceKind.POD_RECORD, mem_16m=99, cpu_pct=88)
    assert len(nlri) == 54
    assert nlri[0] == 53

    upd_ibgp = ctl.build_safi133_update(
        is_withdraw, ctl.ServiceKind.POD_RECORD, POD_V6, N0, state, mem_16m=99, cpu_pct=88, is_ibgp=True
    )
    decoded = _extract_safi133_tuples(upd_ibgp)
    assert decoded == [(is_withdraw, POD_V6, N0, int(state), 1, 0, 0)]

    upd_ebgp = ctl.build_safi133_update(
        is_withdraw,
        ctl.ServiceKind.POD_RECORD,
        POD_V6,
        N0,
        state,
        local_asn=4200000100,
        is_ibgp=False,
    )
    assert _extract_safi133_tuples(upd_ebgp) == [(is_withdraw, POD_V6, N0, int(state), 1, 0, 0)]


def test_encode_safi133_nlri_54b_host_capacity_roundtrip():
    nlri_ready = ctl.encode_safi133_nlri(
        N0, N0, ctl.PodWireState.READY, ctl.ServiceKind.HOST_CAPACITY, mem_16m=512, cpu_pct=400
    )
    assert len(nlri_ready) == 54
    assert nlri_ready[0] == 53
    upd_ready = ctl.build_safi133_update(
        False, ctl.ServiceKind.HOST_CAPACITY, N0, N0, ctl.PodWireState.READY, 512, 400
    )
    assert _extract_safi133_tuples(upd_ready) == [
        (False, N0, N0, int(ctl.PodWireState.READY), 0, 512, 400)
    ]

    upd_drain = ctl.build_safi133_update(
        False, ctl.ServiceKind.HOST_CAPACITY, N0, N0, ctl.PodWireState.STOPPED, 0, 0
    )
    assert _extract_safi133_tuples(upd_drain) == [
        (False, N0, N0, int(ctl.PodWireState.STOPPED), 0, 0, 0)
    ]


def test_parse_frr_vtysh_stream_roundtrip_and_ignores_legacy_protos():
    unicast = {
        "routes": {
            f"{N0}/128": [{"valid": True}],
            f"{N1}/128": [{"valid": True}],
            f"{N2}/128": [{"valid": False}],  # invalid underlay path must be filtered when require_unicast=True
        }
    }
    fs_entries = [
        # Valid host records
        {
            "to": f"{N0}/128",
            "from": f"{N0}/128",
            "proto": f"= {int(ctl.PodWireState.READY)}",
            "dstp": "= 0",
            "srcp": "= 512",
            "pktlen": "= 400",
        },
        {
            "to": f"{N1}/128",
            "from": f"{N1}/128",
            "proto": f"= {int(ctl.PodWireState.STOPPED)}",
            "dstp": "= 0",
            "srcp": "= 0",
            "pktlen": "= 0",
        },
        # Host N2 lacks valid unicast underlay route
        {
            "to": f"{N2}/128",
            "from": f"{N2}/128",
            "proto": f"= {int(ctl.PodWireState.READY)}",
            "dstp": "= 0",
            "srcp": "= 256",
            "pktlen": "= 200",
        },
        # All 7 factual pod states from N0
        *(
            {
                "to": f"{POD_V6}/128",
                "from": f"{N0}/128",
                "proto": f"= {int(st)}",
                "dstp": "= 1",
                "srcp": "= 0",
                "pktlen": "= 0",
            }
            for st in ctl.PodWireState
        ),
        # Unknown legacy v0.4.x proto values (5=CLAIM_INTENT, 8=CLAIM_GRANT, 10=RELEASED, 11=SPLIT_VOID, 99)
        *(
            {
                "to": f"{POD_V6}/128",
                "from": f"{N0}/128",
                "proto": f"= {legacy_proto}",
                "dstp": "= 1",
                "srcp": "= 2",
                "pktlen": "= 7",
            }
            for legacy_proto in (5, 8, 10, 11, 99)
        ),
    ]
    vip_doc = {"prefix": f"{POD_V6}/128", "paths": [{"valid": True}]}
    stream = "\n".join([json.dumps(unicast), json.dumps(fs_entries), json.dumps(vip_doc)])

    u_routes, rules = ctl.parse_frr_vtysh_stream(stream, require_unicast=True)
    assert f"{N0}/128" in u_routes
    host_rules = [r for r in rules if r.svc == ctl.ServiceKind.HOST_CAPACITY]
    pod_rules = [r for r in rules if r.svc == ctl.ServiceKind.POD_RECORD]
    assert {(r.src, r.state, r.mem_16m, r.cpu_pct) for r in host_rules} == {
        (N0, ctl.PodWireState.READY, 512, 400),
        (N1, ctl.PodWireState.STOPPED, 0, 0),
    }
    assert {r.state for r in pod_rules} == set(ctl.PodWireState)
    assert all(r.mem_16m == 0 and r.cpu_pct == 0 for r in pod_rules)

    # require_unicast=False retains N2's record too, still ignoring unknown legacy protos
    _, rules_no_u = ctl.parse_frr_vtysh_stream(json.dumps(fs_entries), require_unicast=False)
    assert any(r.src == N2 and r.svc == ctl.ServiceKind.HOST_CAPACITY for r in rules_no_u)
    assert {r.state for r in rules_no_u if r.svc == ctl.ServiceKind.POD_RECORD} == set(ctl.PodWireState)


def test_build_notify_packet_and_initial_speak_updates_facts_only(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    etc_dir, _, state_dir = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    ctl._ensure_state_dirs()
    _write_lazy_pod_unit(etc_dir, "pod-mesh-lazy", POD_V6, wake_vips=f"{POD_V6}/128,198.51.100.10/32")
    (state_dir / "paused" / "pod-mesh-lazy").write_text(str(POD_V6), encoding="utf-8")

    # Verify build_notify_packet produces strictly factual transitions
    pause_tuples = _extract_safi133_tuples(
        ctl.build_notify_packet("pause", POD_V6, N0, 256, 200) or b""
    )
    assert (False, POD_V6, N0, int(ctl.PodWireState.OWNED_PAUSED), 1, 0, 0) in pause_tuples
    assert (True, POD_V6, N0, int(ctl.PodWireState.OWNED_RUNNING), 1, 0, 0) in pause_tuples
    assert (True, POD_V6, N0, int(ctl.PodWireState.WAKING), 1, 0, 0) in pause_tuples
    assert (True, POD_V6, N0, int(ctl.PodWireState.READY), 1, 0, 0) in pause_tuples

    drain_tuples = _extract_safi133_tuples(
        ctl.build_notify_packet("drain-node", None, N0, 256, 200) or b""
    )
    assert drain_tuples == [
        (False, N0, N0, int(ctl.PodWireState.STOPPED), 0, 0, 0),
        (True, N0, N0, int(ctl.PodWireState.READY), 0, 256, 200),
    ]

    # Verify unicast WAKE_VIP carries Large Community 4294967295:196:10
    wake_lcomm_bytes = struct.pack("!BBBIII", 0xC0, 32, 12, 4294967295, 196, 10)
    wake_v6_pdu = ctl.build_unicast_wake_update(False, f"{POD_V6}/128")
    wake_v4_pdu = ctl.build_unicast_wake_update(False, "198.51.100.10/32")
    assert wake_lcomm_bytes in wake_v6_pdu
    assert wake_lcomm_bytes in wake_v4_pdu

    # Verify _build_initial_speak_updates emits host capacity + ELIGIBLE + OWNED_PAUSED + WAKE_VIP + EORs
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda *_a, **_kw: subprocess.CompletedProcess([], 0, stdout="", stderr=""),
    )
    init_pkts = ctl._build_initial_speak_updates(N0, 512, 400, local_asn=65001, is_ibgp=True)
    safi_tuples = _extract_safi133_tuples(init_pkts)
    assert (False, N0, N0, int(ctl.PodWireState.READY), 0, 512, 400) in safi_tuples
    assert (False, POD_V6, N0, int(ctl.PodWireState.ELIGIBLE), 1, 0, 0) in safi_tuples
    assert (False, POD_V6, N0, int(ctl.PodWireState.OWNED_PAUSED), 1, 0, 0) in safi_tuples
    assert all(st in {int(m) for m in ctl.PodWireState} for _, _, _, st, _, _, _ in safi_tuples)
    assert wake_lcomm_bytes in init_pkts
    assert init_pkts.endswith(ctl.build_safi133_eor() + ctl.build_unicast_eor())


def test_zero_bgp_traffic_emitted_during_silent_settle(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod("pod-mesh-app", POD_V6)
    timing = ctl.TimingConfig(settle_ms=2_000)
    st = ctl.ReconcilerState()
    rules = _base_hosts([N0, N1, N2]) + _eligible(POD_V6, [N0, N1, N2])

    for ts in (1_000, 1_500, 2_000, 2_999):
        plan = ctl.compute_reconcile_plan(
            N0, CLUSTER, rules, [pod], st, ts, timing, active_units=set()
        )
        # Strictly ZERO BGP notifications during silent settle (no CLAIM_INTENT / W_CLAIMING!)
        assert plan.notify_actions == []
        sd = {u: a for a, u in plan.systemd_actions}
        assert sd["mesh-elect@pod-mesh-app.target"] == "stop"
        assert st.settle_since_ms == {"pod-mesh-app": 1_000}


# ---------------------------------------------------------------------------
# 2. Configuration, Legacy Compatibility, Core RR & Timing Inequalities
# ---------------------------------------------------------------------------


def test_load_mesh_config_nodes_peers_core_rr_and_legacy_anchors(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    # 1. Flat POD_MESH_NODES only (default lateral peers + v0.5.0 default timers)
    _setup_mesh_env(
        tmp_path / "flat",
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    cfg_flat = ctl.load_mesh_config()
    assert cfg_flat["cluster_nodes"] == [str(N0), str(N1), str(N2)]
    assert cfg_flat["peers"] == [str(N1), str(N2)]
    assert cfg_flat["route_reflectors"] == []
    assert cfg_flat["rr_remote_as"] == "external"
    assert cfg_flat["settle_ms"] == 2_000
    assert cfg_flat["prop_delay_ms"] == 500
    assert cfg_flat["lease_ms"] == 6_000
    assert cfg_flat["watchdog_ms"] == 6_000
    assert cfg_flat["fence_stop_ms"] == 5_000
    assert cfg_flat["takeover_hold_ms"] == 24_000
    assert cfg_flat["bgp_keepalive_sec"] == 2
    assert cfg_flat["bgp_hold_sec"] == 6
    assert cfg_flat["reconcile_lag_ms"] == 1_000
    assert cfg_flat["clock_skew_ppm"] == 500
    assert cfg_flat["fencing_safe"] is True
    assert cfg_flat["settle_safe"] is True
    assert cfg_flat["fencing_min_takeover_hold_ms"] < 24_000

    # 2. Pure Core RR via POD_MESH_ROUTE_REFLECTORS (RRs excluded from cluster_nodes; peers empty)
    _setup_mesh_env(
        tmp_path / "rr",
        monkeypatch,
        [
            f"POD_MESH_SELF_V6={N0}",
            f"POD_MESH_NODES={N0},{N1},{N2}",
            f"POD_MESH_ROUTE_REFLECTORS={RR0},{RR1}",
            "POD_MESH_RR_REMOTE_AS=internal",
        ],
    )
    cfg_rr = ctl.load_mesh_config()
    assert cfg_rr["cluster_nodes"] == [str(N0), str(N1), str(N2)]
    assert cfg_rr["route_reflectors"] == [str(RR0), str(RR1)]
    assert cfg_rr["peers"] == []
    assert cfg_rr["rr_remote_as"] == "internal"

    # 3. POD_MESH_CORE_RR alias + explicit POD_MESH_PEERS
    _setup_mesh_env(
        tmp_path / "core_rr_alias",
        monkeypatch,
        [
            f"POD_MESH_SELF_V6={N0}",
            f"POD_MESH_NODES={N0},{N1},{N2}",
            f"POD_MESH_PEERS={N1},{N2}",
            f"POD_MESH_CORE_RR={RR0},{RR1}",
            "POD_MESH_RR_REMOTE_AS=65500",
        ],
    )
    cfg_alias = ctl.load_mesh_config()
    assert cfg_alias["route_reflectors"] == [str(RR0), str(RR1)]
    assert cfg_alias["peers"] == [str(N1), str(N2)]
    assert cfg_alias["rr_remote_as"] == "65500"

    # 4. Graceful legacy POD_MESH_ANCHORS folding + tombstone ignoring
    _setup_mesh_env(
        tmp_path / "legacy_anchors",
        monkeypatch,
        [
            f"POD_MESH_SELF_V6={N0}",
            f"POD_MESH_ANCHORS={N0},-,{N1},none,null,tombstone,{N2}",
        ],
    )
    cfg_leg = ctl.load_mesh_config()
    assert cfg_leg["cluster_nodes"] == [str(N0), str(N1), str(N2)]
    assert cfg_leg["peers"] == [str(N1), str(N2)]
    assert cfg_leg["route_reflectors"] == []

    # 5. Invalid POD_MESH_RR_REMOTE_AS rejected cleanly
    _setup_mesh_env(
        tmp_path / "bad_rr_as",
        monkeypatch,
        [
            f"POD_MESH_SELF_V6={N0}",
            f"POD_MESH_NODES={N0},{N1},{N2}",
            "POD_MESH_RR_REMOTE_AS=invalid-asn",
        ],
    )
    with pytest.raises(SystemExit, match="POD_MESH_RR_REMOTE_AS"):
        ctl.load_mesh_config()


def test_check_fencing_inequality_max_lease_watchdog_and_sharp_settle_boundary(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
):
    # Default TimingConfig passes both inequalities
    ok_def, min_def, cfg_hold, detail_def = ctl.check_fencing_inequality(ctl.TimingConfig())
    assert ok_def is True
    assert cfg_hold == 24_000.0
    assert min_def < 24_000.0
    assert "UNSAFE" not in detail_def

    # Zero-skew exact fencing boundary:
    # (bgp_hold=6000 + prop_delay=500 + reconcile_lag=1000) + max(lease=6000, watchdog=6000) + fence_stop=5000 = 18500
    t_eq = ctl.TimingConfig(
        settle_ms=1_001,
        prop_delay_ms=500,
        lease_ms=6_000,
        watchdog_ms=6_000,
        fence_stop_ms=5_000,
        takeover_hold_ms=18_500,
        bgp_hold_sec=6,
        reconcile_lag_ms=1_000,
        clock_skew_ppm=0,
    )
    ok_eq, min_eq, _, det_eq = ctl.check_fencing_inequality(t_eq)
    assert min_eq == pytest.approx(18_500.0)
    assert ok_eq is False
    assert "FENCE UNSAFE" in det_eq

    t_pass = ctl.TimingConfig(
        settle_ms=1_001,
        prop_delay_ms=500,
        lease_ms=6_000,
        watchdog_ms=6_000,
        fence_stop_ms=5_000,
        takeover_hold_ms=18_501,
        bgp_hold_sec=6,
        reconcile_lag_ms=1_000,
        clock_skew_ppm=0,
    )
    assert ctl.check_fencing_inequality(t_pass)[0] is True

    # Max(lease_ms, watchdog_ms): raising ONLY watchdog_ms or ONLY lease_ms fails
    t_big_wd = ctl.TimingConfig(lease_ms=6_000, watchdog_ms=12_000, takeover_hold_ms=24_000)
    ok_wd, min_wd, _, det_wd = ctl.check_fencing_inequality(t_big_wd)
    assert ok_wd is False and min_wd > 24_000.0 and "FENCE UNSAFE" in det_wd

    t_big_lease = ctl.TimingConfig(lease_ms=12_000, watchdog_ms=6_000, takeover_hold_ms=24_000)
    ok_ls, min_ls, _, det_ls = ctl.check_fencing_inequality(t_big_lease)
    assert ok_ls is False and min_ls > 24_000.0 and "FENCE UNSAFE" in det_ls

    # Sharp settle_ms > 2 * prop_delay_ms boundary (TLC Discovery #2)
    t_settle_eq = ctl.TimingConfig(prop_delay_ms=500, settle_ms=1_000)
    ok_seq, _, _, det_seq = ctl.check_fencing_inequality(t_settle_eq)
    assert ok_seq is False
    assert "SETTLE UNSAFE" in det_seq
    assert "FENCE UNSAFE" not in det_seq

    t_settle_pass = ctl.TimingConfig(prop_delay_ms=500, settle_ms=1_001)
    assert ctl.check_fencing_inequality(t_settle_pass)[0] is True

    # Unsafe env override in load_mesh_config logs warning and preserves explicit values
    _setup_mesh_env(
        tmp_path / "unsafe_settle",
        monkeypatch,
        [
            f"POD_MESH_SELF_V6={N0}",
            f"POD_MESH_NODES={N0},{N1},{N2}",
            "POD_MESH_PROP_DELAY_MS=500",
            "POD_MESH_SETTLE_MS=1000",
        ],
    )
    cfg_bad = ctl.load_mesh_config()
    assert cfg_bad["settle_ms"] == 1_000
    assert cfg_bad["settle_safe"] is False
    assert cfg_bad["fencing_safe"] is False
    assert "timing inequality violated" in capsys.readouterr().err


@pytest.mark.parametrize("rr_as", ["external", "internal", "65500"])
def test_compose_frr_config_core_rr_peers_gr_disable_and_wake_lcomm(rr_as: str):
    base_frr = (
        "router bgp 65001\n"
        " bgp router-id 10.0.0.1\n"
        " address-family ipv4 unicast\n"
        "  redistribute connected\n"
        " exit-address-family\n"
        "exit\n"
    )
    cfg = {
        "self_v6": str(N0),
        "cluster_nodes": [str(N0), str(N1), str(N2)],
        "route_reflectors": [str(RR0), str(RR1)],
        "peers": [str(N1), str(N2)],
        "rr_remote_as": rr_as,
        "local_speaker_v6": "fd00::2",
        "local_speaker_port": 1791,
        "bmp_listen": "127.0.0.1:1790",
        "self_announce_unicast": True,
    }
    out = ctl.compose_frr_config(base_frr, cfg)

    # Global ToR SAFI 1 GR preserved
    assert " bgp graceful-restart\n" in out
    assert " bgp graceful-restart preserve-fw-state\n" in out

    # Both mesh-rr and mesh-peers disable GR
    assert " neighbor mesh-rr peer-group\n" in out
    assert f" neighbor mesh-rr remote-as {rr_as}\n" in out
    assert " neighbor mesh-rr graceful-restart-disable\n" in out
    assert f" neighbor {RR0} peer-group mesh-rr\n" in out
    assert f" neighbor {RR1} peer-group mesh-rr\n" in out
    if rr_as == "internal":
        assert " neighbor mesh-rr ebgp-multihop" not in out
    else:
        assert " neighbor mesh-rr ebgp-multihop 4\n" in out

    assert " neighbor mesh-peers peer-group\n" in out
    assert " neighbor mesh-peers remote-as external\n" in out
    assert " neighbor mesh-peers graceful-restart-disable\n" in out
    assert f" neighbor {N1} peer-group mesh-peers\n" in out
    assert f" neighbor {N2} peer-group mesh-peers\n" in out

    # WAKE_LCOMM route-map for both IPv6 & IPv4 unicast
    assert f"bgp large-community-list standard lc-mesh-wake permit {ctl.WAKE_LCOMM}\n" in out
    assert "route-map rm-mesh-wake-in permit 10\n match large-community lc-mesh-wake\n set local-preference 10\n" in out
    assert "  neighbor mesh-local route-map rm-mesh-wake-in in\n" in out
    assert " address-family ipv4 unicast\n  neighbor mesh-local activate\n" in out

    # Zero legacy v0.4 anchor/spillover peer-groups
    for legacy_pg in ("mesh-up", "mesh-down", "mesh-lateral", "rm-mesh-fs-relay"):
        assert legacy_pg not in out


def test_bgp_open_omits_safi133_from_gr_capability():
    pdu = ctl.build_bgp_open_and_keepalive(local_asn=4200000100, gr_restart_sec=15, router_id="127.0.0.2")
    pdus = _parse_bgp_pdus(pdu)
    assert [p[0] for p in pdus] == [1, 4]
    open_pdu = pdus[0][1]
    assert ctl.parse_bgp_open(open_pdu) == (4200000100, "127.0.0.2")

    opt_len = open_pdu[28]
    opt = open_pdu[29 : 29 + opt_len]
    pos = 0
    mp_caps: list[tuple[int, int]] = []
    gr_tuples: list[tuple[int, int, int]] = []
    while pos < len(opt):
        ptype, plen = opt[pos], opt[pos + 1]
        pval = opt[pos + 2 : pos + 2 + plen]
        pos += 2 + plen
        if ptype == 2:
            cpos = 0
            while cpos < len(pval):
                ccode, clen = pval[cpos], pval[cpos + 1]
                cval = pval[cpos + 2 : cpos + 2 + clen]
                cpos += 2 + clen
                if ccode == 1 and clen == 4:
                    afi, _, safi = struct.unpack_from("!HBB", cval, 0)
                    mp_caps.append((afi, safi))
                elif ccode == 64:
                    tpos = 2
                    while tpos + 4 <= len(cval):
                        afi, safi, flags = struct.unpack_from("!HBB", cval, tpos)
                        gr_tuples.append((afi, safi, flags))
                        tpos += 4

    assert (2, 133) in mp_caps
    assert (2, 133, 0x80) not in gr_tuples
    assert all((afi, safi) != (2, 133) for afi, safi, _ in gr_tuples)
    assert (2, 1, 0x80) in gr_tuples
    assert (1, 1, 0x80) in gr_tuples


# ---------------------------------------------------------------------------
# 3. Pure Local Silent SETTLE_MS & SilentSettleContinuity
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("startup", ["active", "sleep"])
def test_silent_settle_wakeup_and_direct_promotion(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, startup: str
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod("pod-mesh-app", POD_V6, startup=startup)
    timing = ctl.TimingConfig(settle_ms=2_000, lease_ms=8_000)
    st = ctl.ReconcilerState()
    rules = _base_hosts([N0, N1, N2]) + _eligible(POD_V6, [N0, N1, N2])

    # t=1000: starts local silent settle timer
    p0 = ctl.compute_reconcile_plan(N0, CLUSTER, rules, [pod], st, 1_000, timing, active_units=set())
    assert p0.notify_actions == []
    assert dict((u, a) for a, u in p0.systemd_actions)["mesh-elect@pod-mesh-app.target"] == "stop"
    assert st.settle_since_ms == {"pod-mesh-app": 1_000}
    assert p0.next_wakeup_ms == 2_000

    # t=2400 (600 ms remaining): accurate next_wakeup_ms
    p1 = ctl.compute_reconcile_plan(N0, CLUSTER, rules, [pod], st, 2_400, timing, active_units=set())
    assert p1.notify_actions == []
    assert p1.next_wakeup_ms == 600

    # t=2999 (1 ms remaining): still silent, wakeup floored to 50 ms
    p2 = ctl.compute_reconcile_plan(N0, CLUSTER, rules, [pod], st, 2_999, timing, active_units=set())
    assert p2.notify_actions == []
    assert p2.next_wakeup_ms == 50

    # t=3000 (elapsed == settle_ms): direct promotion!
    p3 = ctl.compute_reconcile_plan(N0, CLUSTER, rules, [pod], st, 3_000, timing, active_units=set())
    sd3 = {u: a for a, u in p3.systemd_actions}
    assert "pod-mesh-app" not in st.settle_since_ms
    assert st.observed_owners["pod-mesh-app"] == N0
    if startup == "active":
        assert p3.notify_actions == [("announce", "pod-mesh-app")]
        assert sd3["mesh-elect@pod-mesh-app.target"] == "start"
    else:
        assert p3.notify_actions == [("pause", "pod-mesh-app")]
        assert sd3["mesh-elect@pod-mesh-app.target"] == "stop"


@pytest.mark.parametrize(
    "interruption",
    ["better_host_undrains", "peer_owned_arrives", "real_vip_appears", "quorum_drops"],
)
def test_silent_settle_continuity_resets_immediately(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, interruption: str
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod("pod-mesh-app", POD_V6)
    timing = ctl.TimingConfig(settle_ms=2_000, lease_ms=6_000)
    st = ctl.ReconcilerState()
    base_rules = (
        [_host_ready(N0, 256, 200), _host_ready(N1, 128, 100), _host_drained(N2)]
        + _eligible(POD_V6, [N0, N1, N2])
    )

    # Start settling at t=1000, reach t=2500 (1500 ms elapsed)
    ctl.compute_reconcile_plan(N0, CLUSTER, base_rules, [pod], st, 1_000, timing, active_units=set())
    ctl.compute_reconcile_plan(N0, CLUSTER, base_rules, [pod], st, 2_500, timing, active_units=set())
    assert st.settle_since_ms == {"pod-mesh-app": 1_000}

    # Interrupt mid-settle at t=2600 -> settle_since_ms MUST reset immediately with zero wire traffic
    if interruption == "better_host_undrains":
        int_rules = (
            [_host_ready(N0, 256, 200), _host_ready(N1, 128, 100), _host_ready(N2, 512, 400)]
            + _eligible(POD_V6, [N0, N1, N2])
        )
        p_int = ctl.compute_reconcile_plan(
            N0, CLUSTER, int_rules, [pod], st, 2_600, timing, active_units=set()
        )
    elif interruption == "peer_owned_arrives":
        int_rules = base_rules + [_pod_rule(POD_V6, N1, ctl.PodWireState.OWNED_PAUSED)]
        p_int = ctl.compute_reconcile_plan(
            N0, CLUSTER, int_rules, [pod], st, 2_600, timing, active_units=set()
        )
    elif interruption == "real_vip_appears":
        p_int = ctl.compute_reconcile_plan(
            N0,
            CLUSTER,
            base_rules,
            [pod],
            st,
            2_600,
            timing,
            real_vip_bundles={"pod-mesh-app"},
            active_units=set(),
        )
    else:  # quorum_drops (within lease grace!)
        iso_rules = [_host_ready(N0, 256, 200)] + _eligible(POD_V6, [N0])
        p_int = ctl.compute_reconcile_plan(
            N0, CLUSTER, iso_rules, [pod], st, 2_600, timing, active_units=set()
        )

    assert p_int.notify_actions == []
    assert st.settle_since_ms == {}

    # Condition clears at t=2700 -> MUST start fresh settle from 2700 (must NOT fire at t=3000!)
    p_resume = ctl.compute_reconcile_plan(
        N0, CLUSTER, base_rules, [pod], st, 2_700, timing, active_units=set()
    )
    assert p_resume.notify_actions == []
    assert st.settle_since_ms == {"pod-mesh-app": 2_700}

    p_early = ctl.compute_reconcile_plan(
        N0, CLUSTER, base_rules, [pod], st, 4_699, timing, active_units=set()
    )
    assert p_early.notify_actions == []

    p_done = ctl.compute_reconcile_plan(
        N0, CLUSTER, base_rules, [pod], st, 4_700, timing, active_units=set()
    )
    assert p_done.notify_actions == [("announce", "pod-mesh-app")]


def test_load_reconciler_state_never_restores_settle_since_ms(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _, _, state_dir = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    ctl._ensure_state_dirs()

    st = ctl.ReconcilerState(
        last_confirmed_quorum_ms=4_000,
        quorum_active=True,
        raw_quorum=True,
        observed_owners={"pod-mesh-app": N1},
        observed_elig_peers={"pod-mesh-app": {N1, N2}},
        ungraceful_lost_ms={"pod-mesh-other": 3_000},
        settle_since_ms={"pod-mesh-app": 2_500},
    )
    ctl.save_reconciler_state(st)

    saved_path = state_dir / "reconciler-state.json"
    saved_obj = json.loads(saved_path.read_text(encoding="utf-8"))
    assert "settle_since_ms" not in saved_obj

    # Even if settle_since_ms is injected manually into the JSON file, load_reconciler_state ignores it
    saved_obj["settle_since_ms"] = {"pod-mesh-app": 2_500}
    saved_path.write_text(json.dumps(saved_obj), encoding="utf-8")

    reloaded = ctl.load_reconciler_state(now_ms=5_000)
    assert reloaded.settle_since_ms == {}
    assert reloaded.last_confirmed_quorum_ms == 4_000
    assert reloaded.quorum_active is True
    assert reloaded.observed_owners == {"pod-mesh-app": N1}
    assert reloaded.observed_elig_peers == {"pod-mesh-app": {N1, N2}}
    assert reloaded.ungraceful_lost_ms == {"pod-mesh-other": 3_000}


# ---------------------------------------------------------------------------
# 4. Multi-Pod Sequential Local place(), Conflicts=, Capacity, No-Preemption & Auto-Levelling
# ---------------------------------------------------------------------------


def test_multipod_nat64_conflicts_simultaneous_and_staggered_cold_boot(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    nat0 = _pod("pod-mesh-nat64-0", NAT0_V6, startup="active", conflicts=("pod-mesh-nat64-1",))
    nat1 = _pod("pod-mesh-nat64-1", NAT1_V6, startup="sleep", conflicts=("pod-mesh-nat64-0",))
    pods = [nat0, nat1]
    timing = ctl.TimingConfig(settle_ms=2_000, prop_delay_ms=500)

    # Headroom ordering: N2 (512/400) > N1 (384/300) > N0 (256/200)
    host_rules = [_host_ready(N0, 256, 200), _host_ready(N1, 384, 300), _host_ready(N2, 512, 400)]
    elig_rules = _eligible(NAT0_V6, CLUSTER) + _eligible(NAT1_V6, CLUSTER)

    states = {h: ctl.ReconcilerState() for h in CLUSTER}
    owned_wire: list[ctl.FlowSpecRule] = []
    # Delayed delivery queue: list of (deliver_at_ms, rule)
    in_flight: list[tuple[int, ctl.FlowSpecRule]] = []

    def _step(ts: int) -> dict[IPv6Address, ctl.ReconcilePlan]:
        nonlocal owned_wire, in_flight
        delivered = [r for d_ts, r in in_flight if d_ts <= ts]
        in_flight = [(d_ts, r) for d_ts, r in in_flight if d_ts > ts]
        owned_wire.extend(delivered)
        rib = host_rules + elig_rules + owned_wire
        plans: dict[IPv6Address, ctl.ReconcilePlan] = {}
        for h in CLUSTER:
            p = ctl.compute_reconcile_plan(h, CLUSTER, rib, pods, states[h], ts, timing, active_units=set())
            plans[h] = p
            for act, uname in p.notify_actions:
                pv6 = NAT0_V6 if uname == "pod-mesh-nat64-0" else NAT1_V6
                st_code = ctl.PodWireState.OWNED_PAUSED if act == "pause" else ctl.PodWireState.OWNED_RUNNING
                in_flight.append((ts + timing.prop_delay_ms, _pod_rule(pv6, h, st_code)))
        return plans

    # Simultaneous cold boot: t=1000..2999 -> N2 settles ONLY nat64-0, N1 settles ONLY nat64-1, N0 neither
    for ts in (1_000, 1_500, 2_999):
        plans = _step(ts)
        assert all(p.notify_actions == [] for p in plans.values())
        assert set(states[N2].settle_since_ms) == {"pod-mesh-nat64-0"}
        assert set(states[N1].settle_since_ms) == {"pod-mesh-nat64-1"}
        assert states[N0].settle_since_ms == {}

    # t=3000: N2 promotes nat64-0 (active -> announce), N1 promotes nat64-1 (lazy -> pause)
    plans_go = _step(3_000)
    assert plans_go[N2].notify_actions == [("announce", "pod-mesh-nat64-0")]
    assert plans_go[N1].notify_actions == [("pause", "pod-mesh-nat64-1")]
    assert plans_go[N0].notify_actions == []

    # After propagation (t=3500): single owner per pod, zero Conflicts= violation, zero double starts
    plans_post = _step(3_500)
    assert all(p.notify_actions == [] for p in plans_post.values())
    nat0_owners = {r.src for r in owned_wire if r.dst == NAT0_V6}
    nat1_owners = {r.src for r in owned_wire if r.dst == NAT1_V6}
    assert nat0_owners == {N2}
    assert nat1_owners == {N1}
    assert nat0_owners.isdisjoint(nat1_owners)

    # Staggered async join: N0+N1 start settling with N2 offline, then N2 joins at t=1600 (< 3000)
    st_n1 = ctl.ReconcilerState()
    rules_no_n2 = [_host_ready(N0, 256, 200), _host_ready(N1, 384, 300)] + _eligible(NAT0_V6, [N0, N1]) + _eligible(NAT1_V6, [N0, N1])
    ctl.compute_reconcile_plan(N1, CLUSTER, rules_no_n2, pods, st_n1, 1_000, timing, active_units=set())
    assert set(st_n1.settle_since_ms) == {"pod-mesh-nat64-0"}  # N1 initially settles nat64-0
    # N2's HOST_CAPACITY + ELIGIBLE arrive at t=2100 -> N1 immediately drops nat64-0 settle and shifts to nat64-1
    p_shift = ctl.compute_reconcile_plan(N1, CLUSTER, host_rules + elig_rules, pods, st_n1, 2_100, timing, active_units=set())
    assert p_shift.notify_actions == []
    assert "pod-mesh-nat64-0" not in st_n1.settle_since_ms
    assert st_n1.settle_since_ms == {"pod-mesh-nat64-1": 2_100}


@pytest.mark.parametrize("owned_state", [ctl.PodWireState.OWNED_RUNNING, ctl.PodWireState.OWNED_PAUSED])
def test_tight_capacity_and_capacity_jitter_no_preemption(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, owned_state: ctl.PodWireState
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N2}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod_a = _pod("pod-mesh-a", IPv6Address("2001:db8:30::701"), req_mem_16m=48, req_cpu_pct=120, weight=200)
    pod_b = _pod("pod-mesh-b", IPv6Address("2001:db8:30::702"), req_mem_16m=32, req_cpu_pct=80, weight=100)
    pod_c = _pod("pod-mesh-c", IPv6Address("2001:db8:30::703"), req_mem_16m=64, req_cpu_pct=200, weight=50)
    timing = ctl.TimingConfig(settle_ms=2_000)

    # Tight budget: N2 has 64/160 (fits pod_a=48/120, rem=16/40 -> cannot fit pod_b=32/80!),
    # N1 has 48/120 (fits pod_b), N0 has 32/80 (cannot fit pod_c=64/200).
    hosts = [_host_ready(N0, 32, 80), _host_ready(N1, 48, 120), _host_ready(N2, 64, 160)]
    elig = _eligible(pod_a.v6) + _eligible(pod_b.v6) + _eligible(pod_c.v6)
    st_n2 = ctl.ReconcilerState()
    ctl.compute_reconcile_plan(N2, CLUSTER, hosts + elig, [pod_a, pod_b, pod_c], st_n2, 1_000, timing, active_units=set())
    assert set(st_n2.settle_since_ms) == {"pod-mesh-a"}  # pod_b deferred to N1; pod_c unplaceable

    # CapacityJitter: static pod-emacs drops N2's advertised RAM/CPU to 16/40 (< pod_a's 48/120)
    # while pod_a is ALREADY owned on N2 (active OR paused) -> ZERO pre-emption!
    hosts_jitter = [_host_ready(N0, 256, 200), _host_ready(N1, 256, 200), _host_ready(N2, 16, 40)]
    rules_owned = hosts_jitter + elig + [_pod_rule(pod_a.v6, N2, owned_state)]
    active_u = {"pod-mesh-a"} if owned_state == ctl.PodWireState.OWNED_RUNNING else set()
    p_n2 = ctl.compute_reconcile_plan(N2, CLUSTER, rules_owned, [pod_a], st_n2, 4_000, timing, active_units=active_u)
    assert p_n2.fence_units == []
    assert not any(act == "withdraw" for act, _ in p_n2.notify_actions)
    sd_n2 = {u: a for a, u in p_n2.systemd_actions}
    if owned_state == ctl.PodWireState.OWNED_RUNNING:
        assert sd_n2["mesh-elect@pod-mesh-a.target"] == "start"
    else:
        assert sd_n2["mesh-elect@pod-mesh-a.target"] == "stop"

    # Peer N0 also respects N2's ownership despite N2's dipped capacity
    st_n0 = ctl.ReconcilerState()
    p_n0 = ctl.compute_reconcile_plan(N0, CLUSTER, rules_owned, [pod_a], st_n0, 4_000, timing, active_units=set())
    assert p_n0.notify_actions == []
    assert st_n0.settle_since_ms == {}


def test_dynamic_host3_join_no_preemption_and_auto_levelling(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N2}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod_a = _pod("pod-mesh-a", IPv6Address("2001:db8:30::801"), req_mem_16m=32, req_cpu_pct=50, weight=200)
    pod_b = _pod("pod-mesh-b", IPv6Address("2001:db8:30::802"), req_mem_16m=32, req_cpu_pct=50, weight=100)
    pod_c = _pod("pod-mesh-c", IPv6Address("2001:db8:30::803"), req_mem_16m=32, req_cpu_pct=50, weight=50)
    timing = ctl.TimingConfig(settle_ms=2_000)

    # Host N2 joins dynamically with 4x headroom while pod_a is owned on N0 and pod_b on N1
    hosts_all = [_host_ready(N0, 256, 200), _host_ready(N1, 256, 200), _host_ready(N2, 1024, 800)]
    rules_join = (
        hosts_all
        + _eligible(pod_a.v6)
        + _eligible(pod_b.v6)
        + _eligible(pod_c.v6)
        + [
            _pod_rule(pod_a.v6, N0, ctl.PodWireState.READY),
            _pod_rule(pod_b.v6, N1, ctl.PodWireState.OWNED_PAUSED),
        ]
    )

    # Existing pods stay pinned on N0 & N1 (NoPreemptionOnRejoin); unowned pod_c lands on N2!
    st_n2 = ctl.ReconcilerState()
    ctl.compute_reconcile_plan(N2, CLUSTER, rules_join, [pod_a, pod_b, pod_c], st_n2, 1_000, timing, active_units=set())
    assert set(st_n2.settle_since_ms) == {"pod-mesh-c"}
    p_c = ctl.compute_reconcile_plan(N2, CLUSTER, rules_join, [pod_a, pod_b, pod_c], st_n2, 3_000, timing, active_units=set())
    assert p_c.notify_actions == [("announce", "pod-mesh-c")]

    # N0 still owns pod_a without pre-emption
    st_n0 = ctl.ReconcilerState()
    p_n0 = ctl.compute_reconcile_plan(N0, CLUSTER, rules_join, [pod_a, pod_b, pod_c], st_n0, 3_000, timing, active_units={"pod-mesh-a"})
    assert {u: a for a, u in p_n0.systemd_actions}["mesh-elect@pod-mesh-a.target"] == "start"
    assert p_n0.notify_actions == []

    # When N0 voluntarily evicts pod_a (N0 stays live with VETOED), pod_a auto-levels onto least-loaded N2!
    rules_evicted = (
        hosts_all
        + _eligible(pod_a.v6, [N1, N2])
        + _eligible(pod_b.v6)
        + _eligible(pod_c.v6)
        + [
            _pod_rule(pod_a.v6, N0, ctl.PodWireState.VETOED),
            _pod_rule(pod_b.v6, N1, ctl.PodWireState.OWNED_PAUSED),
            _pod_rule(pod_c.v6, N2, ctl.PodWireState.OWNED_RUNNING),
        ]
    )
    ctl.compute_reconcile_plan(N2, CLUSTER, rules_evicted, [pod_a, pod_b, pod_c], st_n2, 4_000, timing, active_units={"pod-mesh-c"})
    assert st_n2.settle_since_ms == {"pod-mesh-a": 4_000}
    p_rebal = ctl.compute_reconcile_plan(N2, CLUSTER, rules_evicted, [pod_a, pod_b, pod_c], st_n2, 6_000, timing, active_units={"pod-mesh-c"})
    assert p_rebal.notify_actions == [("announce", "pod-mesh-a")]


def test_colocated_bindsto_bundle_capacity_deduction_and_placement(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N1}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    root = _pod("pod-mesh-root", POD_V6, req_mem_16m=32, req_cpu_pct=100, weight=100)
    child = _pod(
        "pod-mesh-child",
        CHILD_V6,
        req_mem_16m=32,
        req_cpu_pct=100,
        weight=150,
        colocate="pod-mesh-root",
    )
    bundles = ctl.build_pod_bundles([root, child])
    assert len(bundles) == 1
    assert bundles[0].bundle_id == "pod-mesh-root"
    assert bundles[0].total_mem_16m == 64
    assert bundles[0].total_cpu_pct == 200
    assert bundles[0].weight == 150

    timing = ctl.TimingConfig(settle_ms=2_000)
    # N2 has 48/150 (fits each member individually, NOT the 64/200 bundle!) -> N1 (128/300) wins
    hosts = [_host_ready(N0, 64, 200), _host_ready(N1, 128, 300), _host_ready(N2, 48, 150)]
    elig = _eligible(POD_V6, CLUSTER) + _eligible(CHILD_V6, CLUSTER)

    st_n2 = ctl.ReconcilerState()
    ctl.compute_reconcile_plan(N2, CLUSTER, hosts + elig, [root, child], st_n2, 1_000, timing, active_units=set())
    assert st_n2.settle_since_ms == {}

    st_n1 = ctl.ReconcilerState()
    ctl.compute_reconcile_plan(N1, CLUSTER, hosts + elig, [root, child], st_n1, 1_000, timing, active_units=set())
    assert st_n1.settle_since_ms == {"pod-mesh-root": 1_000}
    p_go = ctl.compute_reconcile_plan(N1, CLUSTER, hosts + elig, [root, child], st_n1, 3_000, timing, active_units=set())
    assert p_go.notify_actions == [("announce", "pod-mesh-root"), ("announce", "pod-mesh-child")]
    sd = {u: a for a, u in p_go.systemd_actions}
    assert sd["mesh-elect@pod-mesh-root.target"] == "start"
    assert sd["mesh-elect@pod-mesh-child.target"] == "start"

    # Partial eligibility: if N1 lacks ELIGIBLE on child, N1 cannot win -> N0 wins
    elig_partial = _eligible(POD_V6, CLUSTER) + _eligible(CHILD_V6, [N0, N2])
    st_n1_part = ctl.ReconcilerState()
    ctl.compute_reconcile_plan(N1, CLUSTER, hosts + elig_partial, [root, child], st_n1_part, 4_000, timing, active_units=set())
    assert st_n1_part.settle_since_ms == {}


# ---------------------------------------------------------------------------
# 5. Orthogonal Ownership & All 4 Socket-Activation Administrator Details
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    "owned_state",
    [
        ctl.PodWireState.OWNED_PAUSED,
        ctl.PodWireState.WAKING,
        ctl.PodWireState.OWNED_RUNNING,
        ctl.PodWireState.READY,
    ],
)
def test_orthogonal_ownership_all_four_substates_identical(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, owned_state: ctl.PodWireState
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    nat0 = _pod("pod-mesh-nat64-0", NAT0_V6, req_mem_16m=128, req_cpu_pct=150, conflicts=("pod-mesh-nat64-1",))
    nat1 = _pod("pod-mesh-nat64-1", NAT1_V6, req_mem_16m=128, req_cpu_pct=150, conflicts=("pod-mesh-nat64-0",))
    pod_cap = _pod("pod-mesh-cap", POD_V6, req_mem_16m=128, req_cpu_pct=150)
    timing = ctl.TimingConfig(settle_ms=2_000)

    # N0 owns nat0 in `owned_state` with 192/200 total -> after deducting 128/150, rem=64/50 (cannot fit pod_cap!)
    # N1 has 512/400 (much higher headroom) -> must NOT pre-empt nat0; settles pod_cap first ("pod-mesh-cap" < "pod-mesh-nat64-1"),
    # after which N2 (100% free fractional headroom 2.0 > N1's 1.375) settles nat1!
    hosts = [_host_ready(N0, 192, 200), _host_ready(N1, 512, 400), _host_ready(N2, 128, 150)]
    rules = (
        hosts
        + _eligible(NAT0_V6)
        + _eligible(NAT1_V6)
        + _eligible(POD_V6)
        + [_pod_rule(NAT0_V6, N0, owned_state)]
    )

    # On N0: cannot settle conflicting nat1 OR capacity-exceeding pod_cap
    st_n0 = ctl.ReconcilerState()
    p_n0 = ctl.compute_reconcile_plan(N0, CLUSTER, rules, [nat0, nat1, pod_cap], st_n0, 1_000, timing, active_units=set())
    assert "pod-mesh-nat64-1" not in st_n0.settle_since_ms
    assert "pod-mesh-cap" not in st_n0.settle_since_ms
    assert p_n0.notify_actions == []

    # On N1: must NOT settle nat0 (no pre-emption), DOES settle pod_cap
    st_n1 = ctl.ReconcilerState()
    ctl.compute_reconcile_plan(N1, CLUSTER, rules, [nat0, nat1, pod_cap], st_n1, 1_000, timing, active_units=set())
    assert "pod-mesh-nat64-0" not in st_n1.settle_since_ms
    assert set(st_n1.settle_since_ms) == {"pod-mesh-cap"}

    # On N2: must NOT settle nat0 (no pre-emption), DOES settle nat1 (fractional headroom spreading)
    st_n2 = ctl.ReconcilerState()
    ctl.compute_reconcile_plan(N2, CLUSTER, rules, [nat0, nat1, pod_cap], st_n2, 1_000, timing, active_units=set())
    assert "pod-mesh-nat64-0" not in st_n2.settle_since_ms
    assert set(st_n2.settle_since_ms) == {"pod-mesh-nat64-1"}


def test_admin_detail1_safi1_real_vip_interlock_vs_wake_vip(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N1}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    # 1. parse_safi1_real_vips handles all FRR large-community JSON formats, IPv6 & IPv4
    safi1_docs = [
        # Untagged valid IPv6 REAL_VIP (uncompressed form -> canonicalized)
        {"prefix": "2001:0db8:0030::10/128", "paths": [{"valid": True, "locPrf": 100}]},
        # Valid IPv6 WAKE_VIP (dict string format) -> MUST be ignored
        {
            "prefix": "2001:db8:30::20/128",
            "paths": [{"valid": True, "locPrf": 10, "largeCommunity": {"string": ctl.WAKE_LCOMM}}],
        },
        # Valid IPv6 WAKE_VIP (dict list format) -> MUST be ignored
        {
            "prefix": "2001:db8:30::21/128",
            "paths": [{"valid": True, "largeCommunities": {"list": ["65000:1:2", ctl.WAKE_LCOMM]}}],
        },
        # Valid IPv6 WAKE_VIP (raw string & raw list formats) -> MUST be ignored
        {
            "prefix": "2001:db8:30::22/128",
            "paths": [
                {"valid": True, "largeCommunity": f"65000:1:1 {ctl.WAKE_LCOMM}"},
                {"valid": True, "largeCommunities": [ctl.WAKE_LCOMM]},
                {"valid": False},  # invalid untagged path must not count!
            ],
        },
        # Mixed prefix: has BOTH WAKE_VIP (LP 10) AND valid untagged REAL_VIP (LP 100) -> MUST be detected!
        {
            "prefix": "198.51.100.10/32",
            "paths": [
                {"valid": True, "locPrf": 10, "largeCommunity": {"list": [ctl.WAKE_LCOMM]}},
                {"valid": True, "locPrf": 100},
            ],
        },
        # Table-style {"routes": ...} doc
        {
            "routes": {
                "198.51.100.11/32": [{"valid": True, "largeCommunity": ctl.WAKE_LCOMM}],
                "198.51.100.12/32": [{"valid": True}],
            }
        },
    ]
    raw_stream = "\n".join(json.dumps(d) for d in safi1_docs)
    real_vips = ctl.parse_safi1_real_vips(raw_stream)
    assert real_vips == {"2001:db8:30::10/128", "198.51.100.10/32", "198.51.100.12/32"}

    # 2. real_vip_bundles_from_vips maps primary v6 AND IPv4/IPv6 wake_vips (including child members)
    root = _pod("pod-mesh-root", IPv6Address("2001:db8:30::99"), wake_vips=("198.51.100.10/32",))
    child = _pod("pod-mesh-child", POD_V6, colocate="pod-mesh-root")
    other = _pod("pod-mesh-other", IPv6Address("2001:db8:30::20"), wake_vips=("2001:db8:30::20/128",))
    bundles = ctl.build_pod_bundles([root, child, other])
    assert ctl.real_vip_bundles_from_vips({"2001:db8:30::10/128"}, bundles) == {"pod-mesh-root"}
    assert ctl.real_vip_bundles_from_vips({"198.51.100.10/32"}, bundles) == {"pod-mesh-root"}
    assert ctl.real_vip_bundles_from_vips({"2001:db8:30::20/128"}, bundles) == {"pod-mesh-other"}

    # 3. BmpCrash interlock: SAFI 133 OWNED vanished, but untagged REAL_VIP persists -> blocks N1 forever
    pod = _pod("pod-mesh-app", POD_V6, startup="sleep", wake_vips=(f"{POD_V6}/128",))
    timing = ctl.TimingConfig(settle_ms=2_000, takeover_hold_ms=24_000)
    st = ctl.ReconcilerState()
    rules_no_owner = _base_hosts([N1, N2]) + _eligible(POD_V6, [N1, N2])

    for ts in (1_000, 26_000, 50_000):
        p_blk = ctl.compute_reconcile_plan(
            N1,
            CLUSTER,
            rules_no_owner,
            [pod],
            st,
            ts,
            timing,
            real_vip_bundles=ctl.real_vip_bundles_from_vips(
                ctl.parse_safi1_real_vips({"prefix": f"{POD_V6}/128", "paths": [{"valid": True}]}),
                ctl.build_pod_bundles([pod]),
            ),
            active_units=set(),
        )
        assert p_blk.notify_actions == []
        assert st.settle_since_ms == {}

    # Contrast: stale WAKE_VIP (with WAKE_LCOMM) NEVER blocks failover!
    stale_wake_vips = ctl.parse_safi1_real_vips(
        {"prefix": f"{POD_V6}/128", "paths": [{"valid": True, "largeCommunity": {"list": [ctl.WAKE_LCOMM]}}]}
    )
    assert stale_wake_vips == set()
    rv_bundles = ctl.real_vip_bundles_from_vips(stale_wake_vips, ctl.build_pod_bundles([pod]))
    assert rv_bundles == set()
    ctl.compute_reconcile_plan(N1, CLUSTER, rules_no_owner, [pod], st, 51_000, timing, real_vip_bundles=rv_bundles, active_units=set())
    p_failover = ctl.compute_reconcile_plan(N1, CLUSTER, rules_no_owner, [pod], st, 53_000, timing, real_vip_bundles=rv_bundles, active_units=set())
    assert p_failover.notify_actions == [("pause", "pod-mesh-app")]

    # 4. _fetch_bgpd_outputs primary and fallback paths extract real_vips cleanly
    mock_out = "\n".join([
        json.dumps({"routes": {f"{N1}/128": [{"valid": True}]}}),
        json.dumps([
            {"to": f"{N1}/128", "from": f"{N1}/128", "proto": "= 2", "dstp": "= 0", "srcp": "= 256", "pktlen": "= 200"}
        ]),
        json.dumps({"prefix": f"{POD_V6}/128", "paths": [{"valid": True}]}),
    ])
    monkeypatch.setattr(ctl, "query_bgpd_vty_socket", lambda *_a, **_kw: mock_out)
    _, rules_f, rv_f = ctl._fetch_bgpd_outputs("pod-bgp", pods=[pod])
    assert len(rules_f) == 1
    assert rv_f == {f"{POD_V6}/128"}


def test_admin_detail2_make_before_break_pause_and_ready_ordering(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    etc_dir, _, state_dir = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    _write_lazy_pod_unit(etc_dir, "pod-mesh-lazy", POD_V6, wake_vips=f"{POD_V6}/128")
    ctl._ensure_state_dirs()

    events: list[str] = []

    def _rec_routes(meta: ctl.PodSpec, *, install: bool) -> None:
        events.append(f"routes:{'install' if install else 'remove'}:{meta.name}")

    def _rec_fw(pods=None) -> None:
        events.append("fw:sync")

    def _rec_dgram(msg: str) -> None:
        events.append(f"dgram:{msg}")

    def _rec_subproc(cmd: list[str], **_kw: Any) -> subprocess.CompletedProcess[str]:
        events.append(f"subproc:{' '.join(cmd)}")
        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

    monkeypatch.setattr(ctl, "_batch_failed_mesh_units", lambda: set())
    monkeypatch.setattr(ctl, "_sync_pod_wake_routes", _rec_routes)
    monkeypatch.setattr(ctl, "sync_wake_firewall", _rec_fw)
    monkeypatch.setattr(ctl, "_send_notify_dgram", _rec_dgram)
    monkeypatch.setattr(ctl.subprocess, "run", _rec_subproc)

    # 1. Make-before-break idle exit (READY -> OWNED_PAUSED):
    #    Install table 196 + NFLOG + advertise OWNED_PAUSED/WAKE_VIP BEFORE stopping mesh-elect@!
    (state_dir / "ready" / "pod-mesh-lazy").write_text(str(POD_V6), encoding="utf-8")
    ctl.cmd_notify("pause", "pod-mesh-lazy")
    assert (state_dir / "paused" / "pod-mesh-lazy").is_file()
    assert not (state_dir / "ready" / "pod-mesh-lazy").exists()
    assert events == [
        "routes:install:pod-mesh-lazy",
        "fw:sync",
        f"dgram:pause pod-mesh-lazy {POD_V6}",
        "subproc:/bin/systemctl stop --no-block mesh-elect@pod-mesh-lazy.target",
    ]

    # 2. Make-before-break wake-to-ready (OWNED_RUNNING -> READY):
    #    Advertise READY + withdraw WAKE_VIP BEFORE removing table 196!
    events.clear()
    (state_dir / "waking" / "pod-mesh-lazy").write_text(str(POD_V6), encoding="utf-8")
    ctl.cmd_notify("ready", "pod-mesh-lazy")
    assert (state_dir / "ready" / "pod-mesh-lazy").is_file()
    assert not (state_dir / "waking" / "pod-mesh-lazy").exists()
    assert not (state_dir / "paused" / "pod-mesh-lazy").exists()
    assert events == [
        f"dgram:ready pod-mesh-lazy {POD_V6}",
        "routes:remove:pod-mesh-lazy",
        "fw:sync",
    ]

    # 3. Clean idle exit via withdraw (SERVICE_RESULT=success, EXIT_CODE=exited) transitions directly to pause
    events.clear()
    monkeypatch.setenv("SERVICE_RESULT", "success")
    monkeypatch.setenv("EXIT_CODE", "exited")
    monkeypatch.setattr(ctl, "_targets_active_without_stop_job", lambda *_a: True)
    ctl.cmd_notify("withdraw", "pod-mesh-lazy")
    assert (state_dir / "paused" / "pod-mesh-lazy").is_file()
    assert events[0] == "routes:install:pod-mesh-lazy"
    assert f"dgram:pause pod-mesh-lazy {POD_V6}" in events

    # With allow_idle_pause=False (or failure exit), withdraw truly withdraws instead of pausing
    events.clear()
    ctl.cmd_notify("withdraw", "pod-mesh-lazy", allow_idle_pause=False)
    assert not (state_dir / "paused" / "pod-mesh-lazy").exists()
    assert f"dgram:withdraw pod-mesh-lazy {POD_V6}" in events


@pytest.mark.parametrize("substate", ["paused", "waking", "running", "ready"])
@pytest.mark.parametrize(
    "reason,sticky,expected_kind",
    [
        ("voluntary", False, "voluntary"),
        ("health", False, "health"),
        ("voluntary", True, "sticky"),
    ],
)
def test_admin_detail2_evict_from_all_four_substates(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    substate: str,
    reason: str,
    sticky: bool,
    expected_kind: str,
):
    etc_dir, _, state_dir = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    _write_lazy_pod_unit(etc_dir, "pod-mesh-lazy", POD_V6, wake_vips=f"{POD_V6}/128")
    ctl._ensure_state_dirs()

    if substate == "paused":
        (state_dir / "paused" / "pod-mesh-lazy").write_text(str(POD_V6), encoding="utf-8")
    elif substate == "waking":
        (state_dir / "waking" / "pod-mesh-lazy").write_text(str(POD_V6), encoding="utf-8")
    elif substate == "ready":
        (state_dir / "ready" / "pod-mesh-lazy").write_text(str(POD_V6), encoding="utf-8")

    events: list[str] = []
    monkeypatch.setattr(
        ctl, "_sync_pod_wake_routes", lambda meta, *, install: events.append(f"routes:{install}:{meta.name}")
    )
    monkeypatch.setattr(ctl, "sync_wake_firewall", lambda pods=None: events.append("fw"))
    monkeypatch.setattr(ctl, "_send_notify_dgram", lambda msg: events.append(f"dgram:{msg}"))
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda cmd, **_kw: (
            events.append(f"subproc:{' '.join(cmd)}"),
            subprocess.CompletedProcess(cmd, 0, stdout="", stderr=""),
        )[1],
    )

    ctl.cmd_evict("pod-mesh-lazy", sticky=sticky, reason=reason)

    # Markers cleaned from all 4 sub-states; vetoed + veto_kind written
    assert not (state_dir / "paused" / "pod-mesh-lazy").exists()
    assert not (state_dir / "waking" / "pod-mesh-lazy").exists()
    assert not (state_dir / "ready" / "pod-mesh-lazy").exists()
    assert (state_dir / "vetoed" / "pod-mesh-lazy").read_text(encoding="utf-8").strip() == str(POD_V6)
    assert (state_dir / "veto_kind" / "pod-mesh-lazy").read_text(encoding="utf-8").strip() == expected_kind

    # Table 196 flushed, blocking stop BEFORE withdraw, runtime mask applied
    assert "routes:False:pod-mesh-lazy" in events
    assert f"dgram:veto pod-mesh-lazy {POD_V6}" in events
    assert "subproc:/bin/systemctl mask --runtime pod-mesh-lazy.service" in events
    stop_cmd = "subproc:/bin/systemctl stop mesh-elect@pod-mesh-lazy.target pod-mesh-lazy.service"
    withdraw_evt = f"dgram:withdraw pod-mesh-lazy {POD_V6}"
    assert stop_cmd in events
    assert withdraw_evt in events
    assert events.index(stop_cmd) < events.index(withdraw_evt)


def test_admin_detail2_drain_node_from_paused_and_mid_waking(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    etc_dir, _, state_dir = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    wake_v6 = IPv6Address("2001:db8:30::51")
    _write_lazy_pod_unit(etc_dir, "pod-mesh-paused", POD_V6, wake_vips=f"{POD_V6}/128")
    _write_lazy_pod_unit(etc_dir, "pod-mesh-waking", wake_v6, wake_vips=f"{wake_v6}/128")
    ctl._ensure_state_dirs()
    (state_dir / "paused" / "pod-mesh-paused").write_text(str(POD_V6), encoding="utf-8")
    (state_dir / "waking" / "pod-mesh-waking").write_text(str(wake_v6), encoding="utf-8")

    events: list[str] = []
    monkeypatch.setattr(
        ctl, "_sync_pod_wake_routes", lambda meta, *, install: events.append(f"routes:{install}:{meta.name}")
    )
    monkeypatch.setattr(ctl, "sync_wake_firewall", lambda pods=None: events.append("fw"))
    monkeypatch.setattr(ctl, "_send_notify_dgram", lambda msg: events.append(f"dgram:{msg}"))
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda cmd, **_kw: (
            events.append(f"subproc:{' '.join(cmd)}"),
            subprocess.CompletedProcess(cmd, 0, stdout="", stderr=""),
        )[1],
    )

    ctl.cmd_notify("drain-node", "local")

    assert (state_dir / "drained").is_file()
    assert not (state_dir / "paused" / "pod-mesh-paused").exists()
    assert not (state_dir / "waking" / "pod-mesh-waking").exists()
    assert "routes:False:pod-mesh-paused" in events
    assert "routes:False:pod-mesh-waking" in events
    assert "dgram:drain-node local" in events
    assert f"dgram:withdraw pod-mesh-paused {POD_V6}" in events
    assert f"dgram:withdraw pod-mesh-waking {wake_v6}" in events

    # Regression check for #152/#153 mid-WAKING safety:
    # drain-node < withdraw(paused) < blocking stop(waking) < withdraw(waking)
    drain_idx = events.index("dgram:drain-node local")
    paused_w_idx = events.index(f"dgram:withdraw pod-mesh-paused {POD_V6}")
    waking_w_idx = events.index(f"dgram:withdraw pod-mesh-waking {wake_v6}")
    stop_idx = next(
        i for i, e in enumerate(events)
        if e.startswith("subproc:/bin/systemctl stop ") and "mesh-elect@pod-mesh-waking.target" in e
    )
    assert "--no-block" not in events[stop_idx]
    assert "pod-mesh-waking.service" in events[stop_idx]
    assert drain_idx < paused_w_idx < stop_idx < waking_w_idx

    # SIGKILL fallback when blocking stop times out during mid-WAKING drain-node
    events.clear()
    (state_dir / "waking" / "pod-mesh-waking").write_text(str(wake_v6), encoding="utf-8")
    (state_dir / "ready" / "pod-mesh-waking").write_text(str(wake_v6), encoding="utf-8")
    first_stop = {"done": False}

    def _timeout_once_run(cmd: list[str], **_kw: Any) -> subprocess.CompletedProcess[str]:
        events.append(f"subproc:{' '.join(cmd)}")
        if cmd[:2] == ["/bin/systemctl", "stop"] and not first_stop["done"]:
            first_stop["done"] = True
            raise subprocess.TimeoutExpired(cmd, 45)
        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

    monkeypatch.setattr(ctl.subprocess, "run", _timeout_once_run)
    ctl.cmd_notify("drain-node", "local")
    kill_idx = next(
        i for i, e in enumerate(events)
        if e.startswith("subproc:/bin/systemctl kill --signal=SIGKILL") and "pod-mesh-waking.service" in e
    )
    assert not (state_dir / "ready" / "pod-mesh-waking").exists()
    assert kill_idx < events.index(f"dgram:withdraw pod-mesh-waking {wake_v6}")


def test_admin_detail2_fence_local_pods_flushes_wake_routes_even_when_paused_or_waking(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    etc_dir, _, state_dir = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    w_v6 = IPv6Address("2001:db8:30::61")
    r_v6 = IPv6Address("2001:db8:30::62")
    _write_lazy_pod_unit(etc_dir, "pod-mesh-p", POD_V6, wake_vips=f"{POD_V6}/128")
    _write_lazy_pod_unit(etc_dir, "pod-mesh-w", w_v6, wake_vips=f"{w_v6}/128")
    _write_lazy_pod_unit(etc_dir, "pod-mesh-r", r_v6, wake_vips=f"{r_v6}/128")
    ctl._ensure_state_dirs()
    (state_dir / "paused" / "pod-mesh-p").write_text(str(POD_V6), encoding="utf-8")
    (state_dir / "waking" / "pod-mesh-w").write_text(str(w_v6), encoding="utf-8")
    (state_dir / "ready" / "pod-mesh-r").write_text(str(r_v6), encoding="utf-8")

    cmds: list[list[str]] = []
    dgrams: list[str] = []
    fw_calls = 0

    def _rec_run(cmd: list[str], **_kw: Any) -> subprocess.CompletedProcess[str]:
        cmds.append(cmd)
        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

    monkeypatch.setattr(ctl.subprocess, "run", _rec_run)
    monkeypatch.setattr(ctl, "_send_notify_dgram", dgrams.append)
    monkeypatch.setattr(ctl, "sync_wake_firewall", lambda pods=None: nonlocal_inc())

    def nonlocal_inc() -> None:
        nonlocal fw_calls
        fw_calls += 1

    ctl.fence_local_pods(["*"], fence_stop_ms=5_000)

    # Markers flushed for PAUSED, WAKING, and READY
    assert not (state_dir / "paused" / "pod-mesh-p").exists()
    assert not (state_dir / "waking" / "pod-mesh-w").exists()
    assert not (state_dir / "ready" / "pod-mesh-r").exists()
    assert fw_calls == 1

    # Table 196 flushed for IPv4 & IPv6, containers stopped & SIGKILL'd
    assert any(c[-4:] == ["route", "flush", "table", "196"] and "-4" in c for c in cmds)
    assert any(c[-4:] == ["route", "flush", "table", "196"] and "-6" in c for c in cmds)
    assert any(c[:2] == ["/bin/systemctl", "stop"] and "mesh-quorum.target" in c for c in cmds)
    assert any(c[:3] == ["/bin/systemctl", "kill", "--signal=SIGKILL"] for c in cmds)
    assert set(dgrams) == {
        f"withdraw pod-mesh-p {POD_V6}",
        f"withdraw pod-mesh-w {w_v6}",
        f"withdraw pod-mesh-r {r_v6}",
    }

    # Quorum-loss plan triggers wildcard fence after lease_ms (even for locally PAUSED pod)
    (state_dir / "paused" / "pod-mesh-p").write_text(str(POD_V6), encoding="utf-8")
    pod_p = _pod("pod-mesh-p", POD_V6, startup="sleep")
    timing = ctl.TimingConfig(lease_ms=6_000)
    st = ctl.ReconcilerState(last_confirmed_quorum_ms=1_000, quorum_active=True, raw_quorum=True)
    iso_rules = [_host_ready(N0)]

    p_grace = ctl.compute_reconcile_plan(N0, CLUSTER, iso_rules, [pod_p], st, 6_999, timing)
    assert p_grace.fence_units == []
    assert p_grace.next_wakeup_ms == 50

    p_fence = ctl.compute_reconcile_plan(N0, CLUSTER, iso_rules, [pod_p], st, 7_000, timing)
    assert p_fence.fence_units == ["*"]
    assert ("stop", "mesh-quorum.target") in p_fence.systemd_actions
    assert ("withdraw", "pod-mesh-p") in p_fence.notify_actions
    assert st.quorum_active is False


@pytest.mark.parametrize(
    "last_owner_state",
    [
        ctl.PodWireState.OWNED_PAUSED,
        ctl.PodWireState.WAKING,
        ctl.PodWireState.OWNED_RUNNING,
        ctl.PodWireState.READY,
    ],
)
def test_admin_detail3_uniform_takeover_hold_for_all_owned_substates(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, last_owner_state: ctl.PodWireState
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N1}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod("pod-mesh-lazy", POD_V6, startup="sleep")
    timing = ctl.TimingConfig(settle_ms=2_000, takeover_hold_ms=24_000)
    st = ctl.ReconcilerState()

    # Step 1: N1 observes N0 owning pod in `last_owner_state`
    rules_owned = _base_hosts([N0, N1, N2]) + _eligible(POD_V6, [N0, N1, N2]) + [
        _pod_rule(POD_V6, N0, last_owner_state)
    ]
    ctl.compute_reconcile_plan(N1, CLUSTER, rules_owned, [pod], st, 1_000, timing, active_units=set())
    assert st.observed_owners["pod-mesh-lazy"] == N0

    # Step 2: N0 vanishes ungracefully -> MUST arm full TAKEOVER_HOLD (even for OWNED_PAUSED!)
    rules_lost = _base_hosts([N1, N2]) + _eligible(POD_V6, [N1, N2])
    p_lost = ctl.compute_reconcile_plan(N1, CLUSTER, rules_lost, [pod], st, 2_000, timing, active_units=set())
    assert p_lost.notify_actions == []
    assert st.ungraceful_lost_ms["pod-mesh-lazy"] == 2_000
    assert st.settle_since_ms == {}

    # 1 ms before TAKEOVER_HOLD expires -> still held, no settle
    p_mid = ctl.compute_reconcile_plan(N1, CLUSTER, rules_lost, [pod], st, 25_999, timing, active_units=set())
    assert p_mid.notify_actions == []
    assert st.settle_since_ms == {}

    # At TAKEOVER_HOLD expiry (t=26000) -> hold clears, silent SETTLE_MS starts
    p_exp = ctl.compute_reconcile_plan(N1, CLUSTER, rules_lost, [pod], st, 26_000, timing, active_units=set())
    assert p_exp.notify_actions == []
    assert "pod-mesh-lazy" not in st.ungraceful_lost_ms
    assert st.settle_since_ms == {"pod-mesh-lazy": 26_000}

    # After SETTLE_MS (t=28000) -> promotes cleanly to OWNED_PAUSED
    p_go = ctl.compute_reconcile_plan(N1, CLUSTER, rules_lost, [pod], st, 28_000, timing, active_units=set())
    assert p_go.notify_actions == [("pause", "pod-mesh-lazy")]


def test_admin_detail3_needs_hold_on_loss_unowned_and_clean_withdrawal_zero_hold(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N1}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod("pod-mesh-app", POD_V6)
    timing = ctl.TimingConfig(settle_ms=2_000, takeover_hold_ms=24_000)

    # 1. NeedsHoldOnLoss (TLC Discovery #1): eligible non-VETOED HOST_READY peer N0 vanishes while unowned
    st = ctl.ReconcilerState()
    rules_all = _base_hosts([N0, N1, N2]) + _eligible(POD_V6, [N0, N1, N2])
    ctl.compute_reconcile_plan(N1, CLUSTER, rules_all, [pod], st, 1_000, timing, active_units=set())
    assert N0 in st.observed_elig_peers["pod-mesh-app"]

    rules_n0_gone = _base_hosts([N1, N2]) + _eligible(POD_V6, [N1, N2])
    p_loss = ctl.compute_reconcile_plan(N1, CLUSTER, rules_n0_gone, [pod], st, 2_000, timing, active_units=set())
    assert p_loss.notify_actions == []
    assert st.ungraceful_lost_ms["pod-mesh-app"] == 2_000
    assert st.settle_since_ms == {}

    # 2. Negative control: vanished peer was VETOED (or drained) -> NO TAKEOVER_HOLD armed!
    st_veto = ctl.ReconcilerState()
    rules_n0_vetoed = rules_all + [_pod_rule(POD_V6, N0, ctl.PodWireState.VETOED)]
    ctl.compute_reconcile_plan(N1, CLUSTER, rules_n0_vetoed, [pod], st_veto, 1_000, timing, active_units=set())
    assert N0 not in st_veto.observed_elig_peers["pod-mesh-app"]
    ctl.compute_reconcile_plan(N1, CLUSTER, rules_n0_gone, [pod], st_veto, 2_000, timing, active_units=set())
    assert "pod-mesh-app" not in st_veto.ungraceful_lost_ms
    assert st_veto.settle_since_ms == {"pod-mesh-app": 1_000}

    # 3. Clean withdrawal while owner stays in live_hosts (drained) -> 0 ms hold, only SETTLE_MS!
    st_clean = ctl.ReconcilerState()
    rules_n0_owner = rules_all + [_pod_rule(POD_V6, N0, ctl.PodWireState.OWNED_PAUSED)]
    ctl.compute_reconcile_plan(N1, CLUSTER, rules_n0_owner, [pod], st_clean, 1_000, timing, active_units=set())
    assert st_clean.observed_owners["pod-mesh-app"] == N0

    rules_n0_drained_withdrawn = (
        [_host_drained(N0), _host_ready(N1), _host_ready(N2)] + _eligible(POD_V6, [N1, N2])
    )
    p_c0 = ctl.compute_reconcile_plan(N1, CLUSTER, rules_n0_drained_withdrawn, [pod], st_clean, 2_000, timing, active_units=set())
    assert "pod-mesh-app" not in st_clean.ungraceful_lost_ms
    assert st_clean.settle_since_ms == {"pod-mesh-app": 2_000}
    assert p_c0.notify_actions == []

    p_c1 = ctl.compute_reconcile_plan(N1, CLUSTER, rules_n0_drained_withdrawn, [pod], st_clean, 4_000, timing, active_units=set())
    assert p_c1.notify_actions == [("announce", "pod-mesh-app")]


@pytest.mark.parametrize(
    "peer_state",
    [ctl.PodWireState.OWNED_PAUSED, ctl.PodWireState.WAKING, ctl.PodWireState.OWNED_RUNNING],
)
def test_admin_detail4_health_veto_no_ping_pong_vs_voluntary_and_sticky(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, peer_state: ctl.PodWireState
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod_vetoed = _pod("pod-mesh-lazy", POD_V6, startup="sleep", masked=True)
    timing = ctl.TimingConfig()
    rules_peer = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.VETOED),
            _pod_rule(POD_V6, N1, peer_state),
        ]
    )

    # veto_kind == "health": MUST NOT auto-unevict on OWNED_PAUSED / WAKING / OWNED_RUNNING!
    p_health = ctl.compute_reconcile_plan(
        N0,
        CLUSTER,
        rules_peer,
        [pod_vetoed],
        ctl.ReconcilerState(),
        1_000,
        timing,
        veto_kinds={"pod-mesh-lazy": "health"},
        active_units=set(),
    )
    assert p_health.auto_unevict_units == []

    # veto_kind == "voluntary": DOES auto-unevict on ANY peer OWNED sub-state (including OWNED_PAUSED)!
    p_vol = ctl.compute_reconcile_plan(
        N0,
        CLUSTER,
        rules_peer,
        [pod_vetoed],
        ctl.ReconcilerState(),
        1_000,
        timing,
        veto_kinds={"pod-mesh-lazy": "voluntary"},
        active_units=set(),
    )
    assert p_vol.auto_unevict_units == ["pod-mesh-lazy"]

    # veto_kind == "sticky": NEVER auto-unevicts!
    p_sticky = ctl.compute_reconcile_plan(
        N0,
        CLUSTER,
        rules_peer,
        [pod_vetoed],
        ctl.ReconcilerState(),
        1_000,
        timing,
        veto_kinds={"pod-mesh-lazy": "sticky"},
        active_units=set(),
    )
    assert p_sticky.auto_unevict_units == []


def test_admin_detail4_broken_lazy_pod_all_three_hosts_terminate_without_ping_pong(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    timing = ctl.TimingConfig(settle_ms=2_000)
    hosts = _base_hosts(CLUSTER)
    states = {h: ctl.ReconcilerState() for h in CLUSTER}
    vetoed: set[IPv6Address] = set()
    fail_counts = {h: 0 for h in CLUSTER}
    ts = 1_000

    # Broken lazy pod wakes & fails health on N0, then N1, then N2: each host must fail AT MOST ONCE
    # and never auto-unevict on peer OWNED_PAUSED -> converges cleanly to all-VETOED!
    for expected_victim in (N0, N1, N2):
        # Unowned eligible peers settle
        elig = [_pod_rule(POD_V6, h, ctl.PodWireState.ELIGIBLE) for h in CLUSTER if h not in vetoed]
        vetos = [_pod_rule(POD_V6, h, ctl.PodWireState.VETOED) for h in vetoed]
        rules = hosts + elig + vetos
        for step_ts in (ts, ts + 2_000):
            for h in CLUSTER:
                pod_h = _pod("pod-mesh-lazy", POD_V6, startup="sleep", masked=(h in vetoed))
                vk = {"pod-mesh-lazy": "health"} if h in vetoed else {}
                p = ctl.compute_reconcile_plan(
                    h, CLUSTER, rules, [pod_h], states[h], step_ts, timing, veto_kinds=vk, active_units=set()
                )
                assert p.auto_unevict_units == []
                if step_ts == ts + 2_000 and h == expected_victim:
                    assert p.notify_actions == [("pause", "pod-mesh-lazy")]
        # Victim owns in OWNED_PAUSED (never reaches READY!): already-vetoed peers MUST NOT auto-unevict!
        rules_paused = rules + [_pod_rule(POD_V6, expected_victim, ctl.PodWireState.OWNED_PAUSED)]
        for h in vetoed:
            pod_h = _pod("pod-mesh-lazy", POD_V6, startup="sleep", masked=True)
            p_chk = ctl.compute_reconcile_plan(
                h,
                CLUSTER,
                rules_paused,
                [pod_h],
                states[h],
                ts + 2_100,
                timing,
                veto_kinds={"pod-mesh-lazy": "health"},
                active_units=set(),
            )
            assert p_chk.auto_unevict_units == []
        # Victim wakes, fails health probe, becomes HEALTH-vetoed
        fail_counts[expected_victim] += 1
        vetoed.add(expected_victim)
        ts += 3_000

    # All 3 hosts are now VETOED: zero promotions, zero auto-unevicts, every host failed strictly once!
    assert fail_counts == {N0: 1, N1: 1, N2: 1}
    rules_all_vetoed = hosts + [_pod_rule(POD_V6, h, ctl.PodWireState.VETOED) for h in CLUSTER]
    for h in CLUSTER:
        pod_h = _pod("pod-mesh-lazy", POD_V6, startup="sleep", masked=True)
        p_end = ctl.compute_reconcile_plan(
            h,
            CLUSTER,
            rules_all_vetoed,
            [pod_h],
            states[h],
            ts + 5_000,
            timing,
            veto_kinds={"pod-mesh-lazy": "health"},
            active_units=set(),
        )
        assert p_end.auto_unevict_units == []
        assert p_end.notify_actions == []


def test_admin_detail4_health_veto_clears_on_peer_ready_and_reconcile_once_and_cmd_health(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    etc_dir, _, state_dir = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    _write_lazy_pod_unit(
        etc_dir,
        "pod-mesh-lazy",
        POD_V6,
        extra_service=(
            "Environment=POD_MESH_HEALTH_CMD=/bin/false\n"
            "Environment=POD_MESH_HEALTH_INTERVAL_MS=200\n"
            "Environment=POD_MESH_HEALTH_STARTUP_GRACE_MS=100\n"
            "Environment=POD_MESH_HEALTH_FAIL_THRESHOLD=2"
        ),
    )
    ctl._ensure_state_dirs()
    (state_dir / "vetoed" / "pod-mesh-lazy").write_text(str(POD_V6), encoding="utf-8")
    (state_dir / "veto_kind" / "pod-mesh-lazy").write_text("health", encoding="utf-8")

    pod_vetoed = _pod("pod-mesh-lazy", POD_V6, startup="sleep", masked=True)
    rules_peer_ready = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.VETOED),
            _pod_rule(POD_V6, N1, ctl.PodWireState.READY),
        ]
    )

    # 1. health clears once peer reaches READY; sticky STILL does not clear
    p_ok = ctl.compute_reconcile_plan(
        N0,
        CLUSTER,
        rules_peer_ready,
        [pod_vetoed],
        ctl.ReconcilerState(),
        1_000,
        ctl.TimingConfig(),
        veto_kinds={"pod-mesh-lazy": "health"},
        active_units=set(),
    )
    assert p_ok.auto_unevict_units == ["pod-mesh-lazy"]

    p_st = ctl.compute_reconcile_plan(
        N0,
        CLUSTER,
        rules_peer_ready,
        [pod_vetoed],
        ctl.ReconcilerState(),
        1_000,
        ctl.TimingConfig(),
        veto_kinds={"pod-mesh-lazy": "sticky"},
        active_units=set(),
    )
    assert p_st.auto_unevict_units == []

    # 2. End-to-end reconcile_once unmasks, deletes veto_kind + vetoed, emits unveto + eligible
    notifies: list[tuple[str, str]] = []
    subprocs: list[list[str]] = []
    monkeypatch.setattr(ctl, "_fetch_bgpd_outputs", lambda *_a, **_kw: ({}, rules_peer_ready, set()))
    monkeypatch.setattr(ctl, "discover_all_mesh_pods", lambda: [pod_vetoed])
    monkeypatch.setattr(ctl, "_list_active_mesh_units", lambda: set())
    monkeypatch.setattr(ctl, "cmd_notify", lambda act, unit, *_a, **_kw: notifies.append((act, unit)))
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda cmd, **_kw: (
            subprocs.append(cmd),
            subprocess.CompletedProcess(cmd, 0, stdout="", stderr=""),
        )[1],
    )

    ctl.reconcile_once(ctl.ReconcilerState())
    assert not (state_dir / "veto_kind" / "pod-mesh-lazy").exists()
    assert not (state_dir / "vetoed" / "pod-mesh-lazy").exists()
    assert ("unveto", "pod-mesh-lazy") in notifies
    assert ("eligible", "pod-mesh-lazy") in notifies
    assert any(c == ["/bin/systemctl", "unmask", "--runtime", "pod-mesh-lazy.service"] for c in subprocs)

    # 3. cmd_health calls cmd_evict(..., reason="health") on failure threshold
    evict_calls: list[tuple[str, str]] = []
    probe_results = iter([True, False, False])
    monkeypatch.setattr(ctl, "run_health_probe", lambda *_a, **_kw: next(probe_results))
    monkeypatch.setattr(ctl, "_is_clean_idle_shutdown", lambda *_a: False)
    monkeypatch.setattr(ctl, "_sd_notify", lambda *_a: None)
    monkeypatch.setattr(ctl, "cmd_evict", lambda u, sticky=False, reason="voluntary": evict_calls.append((u, reason)))

    class _InstantEvent:
        def __init__(self) -> None:
            self._set = False

        def is_set(self) -> bool:
            return self._set

        def set(self) -> None:
            self._set = True

        def wait(self, timeout: float | None = None) -> bool:
            return self._set

    monkeypatch.setattr(ctl.threading, "Event", _InstantEvent)
    ctl.cmd_health("pod-mesh-lazy")
    assert evict_calls == [("pod-mesh-lazy", "health")]


# ---------------------------------------------------------------------------
# 6. WatchdogSec=6s, cmd_bootstrap, cmd_fence_watchdog, BmpCrash Recovery, Tie-Break & Status
# ---------------------------------------------------------------------------


def test_cmd_bootstrap_generates_v05_watchdog_and_health_stepdown_units(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _, run_dir, _ = _setup_mesh_env(
        tmp_path / "default",
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    monkeypatch.setattr(ctl, "sync_mesh_firewall", lambda _cfg: None)
    monkeypatch.setattr(ctl, "_ensure_wake_ip_rules", lambda: None)
    monkeypatch.setattr(ctl, "sync_wake_firewall", lambda pods=None: None)
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda cmd, **_kw: subprocess.CompletedProcess(cmd, 0, stdout="", stderr=""),
    )

    ctl.cmd_bootstrap()

    bmp_unit = (run_dir / "mesh-bmp.service").read_text(encoding="utf-8")
    assert "Type=notify\n" in bmp_unit
    assert "NotifyAccess=main\n" in bmp_unit
    assert "WatchdogSec=6s\n" in bmp_unit
    assert "ExecStopPost=/usr/lib/systemd/pod-runtime mesh-fence-watchdog\n" in bmp_unit
    assert "Restart=always\n" in bmp_unit

    stepdown_unit = (run_dir / "mesh-stepdown@.service").read_text(encoding="utf-8")
    assert "ExecStart=/usr/lib/systemd/pod-runtime mesh-evict --reason health %i\n" in stepdown_unit

    dropin = (run_dir / "pod-mesh-.service.d" / "10-mesh.conf").read_text(encoding="utf-8")
    assert "OnFailure=mesh-stepdown@%N.service\n" in dropin

    # Custom watchdog_ms rounds up cleanly to integer WatchdogSec
    _, run_dir2, _ = _setup_mesh_env(
        tmp_path / "custom_wd",
        monkeypatch,
        [
            f"POD_MESH_SELF_V6={N0}",
            f"POD_MESH_NODES={N0},{N1},{N2}",
            "POD_MESH_WATCHDOG_MS=8500",
        ],
    )
    ctl.cmd_bootstrap()
    assert "WatchdogSec=9s\n" in (run_dir2 / "mesh-bmp.service").read_text(encoding="utf-8")


def test_should_pet_watchdog_and_has_local_owned_or_wake(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _, _, state_dir = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    ctl._ensure_state_dirs()

    # Empty host: ALWAYS pets regardless of quorum state (never suicide-loops while booting/fenced)
    assert ctl.should_pet_watchdog(ctl.ReconcilerState(quorum_active=False, raw_quorum=False), False) is True
    assert ctl.should_pet_watchdog(ctl.ReconcilerState(quorum_active=True, raw_quorum=False), False) is True

    # Owning pods or wake routes:
    # - Active + raw quorum -> pets
    assert ctl.should_pet_watchdog(ctl.ReconcilerState(quorum_active=True, raw_quorum=True), True) is True
    # - Lost raw quorum during lease grace -> STOPS petting immediately so WatchdogSec ticks in parallel!
    assert ctl.should_pet_watchdog(ctl.ReconcilerState(quorum_active=True, raw_quorum=False), True) is False
    # - Lost quorum_active -> STOPS petting
    assert ctl.should_pet_watchdog(ctl.ReconcilerState(quorum_active=False, raw_quorum=False), True) is False

    # has_local_owned_or_wake checks paused/waking/ready dirs AND active_units
    assert ctl.has_local_owned_or_wake(active_units=set()) is False
    assert ctl.has_local_owned_or_wake(active_units={"pod-mesh-app"}) is True
    for sub in ("paused", "waking", "ready"):
        marker = state_dir / sub / "pod-mesh-lazy"
        marker.write_text(str(POD_V6), encoding="utf-8")
        assert ctl.has_local_owned_or_wake(active_units=set()) is True
        marker.unlink()
        assert ctl.has_local_owned_or_wake(active_units=set()) is False


@pytest.mark.parametrize("res", ["watchdog", "timeout", "signal", "core-dump", "oom-kill"])
def test_cmd_fence_watchdog_unclean_triggers_fence(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, res: str
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}", "POD_MESH_FENCE_STOP_MS=4200"],
    )
    fenced: list[tuple[list[str], int]] = []
    monkeypatch.setattr(ctl, "fence_local_pods", lambda units, ms: fenced.append((units, ms)))
    monkeypatch.setenv("SERVICE_RESULT", res)

    assert ctl.cmd_fence_watchdog(force=False) is True
    assert fenced == [(["*"], 4_200)]


def test_cmd_fence_watchdog_hitless_on_success_and_force_override(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    fenced: list[tuple[list[str], int]] = []
    monkeypatch.setattr(ctl, "fence_local_pods", lambda units, ms: fenced.append((units, ms)))

    # Planned restart (SERVICE_RESULT=success) exits hitlessly without fencing
    monkeypatch.setenv("SERVICE_RESULT", "success")
    assert ctl.cmd_fence_watchdog(force=False) is False
    assert fenced == []

    # --force always fences even when SERVICE_RESULT=success
    assert ctl.cmd_fence_watchdog(force=True) is True
    assert fenced == [(["*"], ctl.DEFAULT_FENCE_STOP_MS)]

    # Static check: pod-runtime shell wrapper exposes mesh-fence-watchdog dispatch
    rt_text = RUNTIME_PATH.read_text(encoding="utf-8")
    assert "mesh-fence-watchdog" in rt_text


def test_cleanup_stale_wake_routes_for_ready_units_and_hitless_bmp_adoption(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    etc_dir, _, state_dir = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    _write_lazy_pod_unit(etc_dir, "pod-mesh-lazy", POD_V6, wake_vips=f"{POD_V6}/128")
    ctl._ensure_state_dirs()

    # TLC Discovery #4: mid-idle-exit crash left BOTH ready/ and paused/ (or waking/) for active READY pod,
    # plus OrphanStopContainer left ready/ for an already-stopped pod.
    (state_dir / "ready" / "pod-mesh-lazy").write_text(str(POD_V6), encoding="utf-8")
    (state_dir / "paused" / "pod-mesh-lazy").write_text(str(POD_V6), encoding="utf-8")
    (state_dir / "waking" / "pod-mesh-lazy").write_text(str(POD_V6), encoding="utf-8")
    (state_dir / "ready" / "pod-mesh-orphan").write_text(str(CHILD_V6), encoding="utf-8")

    removed_routes: list[str] = []
    ready_notifies: list[tuple[str, str]] = []
    fw_synced = 0

    monkeypatch.setattr(
        ctl, "_sync_pod_wake_routes", lambda meta, *, install: removed_routes.append(meta.name) if not install else None
    )
    monkeypatch.setattr(ctl, "cmd_notify", lambda act, unit, *_a, **_kw: ready_notifies.append((act, unit)))

    def _inc_fw(pods=None) -> None:
        nonlocal fw_synced
        fw_synced += 1

    monkeypatch.setattr(ctl, "sync_wake_firewall", _inc_fw)

    cleaned = ctl.cleanup_stale_wake_routes_for_ready_units(active_units={"pod-mesh-lazy"})
    assert cleaned == ["pod-mesh-lazy"]
    assert not (state_dir / "paused" / "pod-mesh-lazy").exists()
    assert not (state_dir / "waking" / "pod-mesh-lazy").exists()
    assert (state_dir / "ready" / "pod-mesh-lazy").is_file()
    assert not (state_dir / "ready" / "pod-mesh-orphan").exists()  # OrphanStopContainer cleaned!
    assert removed_routes == ["pod-mesh-lazy"]
    assert ready_notifies == [("ready", "pod-mesh-lazy")]
    assert fw_synced == 1

    # Hitless BmpRestart adoption: running local container stays pinned before SAFI 133 echoes,
    # even while its own REAL_VIP is present in real_vip_bundles!
    pod = _pod("pod-mesh-lazy", POD_V6, startup="sleep")
    rules_no_safi133_owner = _base_hosts([N0, N1, N2]) + _eligible(POD_V6, [N0, N1, N2])
    p_adopt = ctl.compute_reconcile_plan(
        N0,
        CLUSTER,
        rules_no_safi133_owner,
        [pod],
        ctl.ReconcilerState(),
        1_000,
        ctl.TimingConfig(),
        real_vip_bundles={"pod-mesh-lazy"},
        active_units={"pod-mesh-lazy"},
    )
    assert {u: a for a, u in p_adopt.systemd_actions}["mesh-elect@pod-mesh-lazy.target"] == "start"
    assert p_adopt.fence_units == []


def test_defensive_dual_owned_tie_break_yield(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N1}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod("pod-mesh-app", POD_V6)
    timing = ctl.TimingConfig()

    # Case 1: Both N0 and N1 advertise OWNED_RUNNING (neither READY) -> lower host_id (N0) wins!
    rules_both_run = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.OWNED_RUNNING),
            _pod_rule(POD_V6, N1, ctl.PodWireState.OWNED_RUNNING),
        ]
    )
    p_loser = ctl.compute_reconcile_plan(
        N1, CLUSTER, rules_both_run, [pod], ctl.ReconcilerState(), 1_000, timing, active_units={"pod-mesh-app"}
    )
    assert p_loser.fence_units == ["pod-mesh-app"]
    assert {u: a for a, u in p_loser.systemd_actions}["mesh-elect@pod-mesh-app.target"] == "stop"

    p_winner = ctl.compute_reconcile_plan(
        N0, CLUSTER, rules_both_run, [pod], ctl.ReconcilerState(), 1_000, timing, active_units={"pod-mesh-app"}
    )
    assert p_winner.fence_units == []
    assert {u: a for a, u in p_winner.systemd_actions}["mesh-elect@pod-mesh-app.target"] == "start"

    # Case 2: READY strictly beats non-READY even with higher host_id (N1 READY beats N0 OWNED_RUNNING)
    rules_n1_ready = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.OWNED_RUNNING),
            _pod_rule(POD_V6, N1, ctl.PodWireState.READY),
        ]
    )
    p_n0_loses = ctl.compute_reconcile_plan(
        N0, CLUSTER, rules_n1_ready, [pod], ctl.ReconcilerState(), 1_000, timing, active_units={"pod-mesh-app"}
    )
    assert p_n0_loses.fence_units == ["pod-mesh-app"]
    assert {u: a for a, u in p_n0_loses.systemd_actions}["mesh-elect@pod-mesh-app.target"] == "stop"

    p_n1_wins = ctl.compute_reconcile_plan(
        N1, CLUSTER, rules_n1_ready, [pod], ctl.ReconcilerState(), 1_000, timing, active_units={"pod-mesh-app"}
    )
    assert p_n1_wins.fence_units == []
    assert {u: a for a, u in p_n1_wins.systemd_actions}["mesh-elect@pod-mesh-app.target"] == "start"

    # Case 3: Dual-OWNED loser in OWNED_PAUSED withdraws cleanly without container fence
    rules_both_paused = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.OWNED_PAUSED),
            _pod_rule(POD_V6, N1, ctl.PodWireState.OWNED_PAUSED),
        ]
    )
    p_paused_loser = ctl.compute_reconcile_plan(
        N1, CLUSTER, rules_both_paused, [pod], ctl.ReconcilerState(), 1_000, timing, active_units=set()
    )
    assert p_paused_loser.fence_units == []
    assert ("withdraw", "pod-mesh-app") in p_paused_loser.notify_actions


def test_marshal_cluster_status_and_cli_subcommands(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    p_ready = IPv6Address("2001:db8:30::1")
    p_paused = IPv6Address("2001:db8:30::2")
    p_waking = IPv6Address("2001:db8:30::3")
    p_rvip = IPv6Address("2001:db8:30::4")
    p_unowned = IPv6Address("2001:db8:30::5")

    rules = [
        _host_ready(N0, 512, 400),
        _host_drained(N1),
        # N2 offline
        *_eligible(p_ready, [N0, N1]),
        _pod_rule(p_ready, N0, ctl.PodWireState.READY),
        *_eligible(p_paused, [N0, N1]),
        _pod_rule(p_paused, N0, ctl.PodWireState.OWNED_PAUSED),
        *_eligible(p_waking, [N0, N1]),
        _pod_rule(p_waking, N0, ctl.PodWireState.WAKING),
        *_eligible(p_rvip, [N0, N1]),
        *_eligible(p_unowned, [N0, N1]),
    ]
    report = ctl.marshal_cluster_status(
        N0,
        CLUSTER,
        rules,
        real_vips={f"{p_ready}/128", f"{p_rvip}/128"},
        timers={"settle_ms": 2_000, "fencing_safe": True},
    )
    assert report["observer"] == str(N0)
    assert report["quorum"] is True
    assert report["live_hosts"] == 2
    assert report["total_hosts"] == 3
    hosts_by_addr = {h["host"]: h for h in report["hosts"]}
    assert hosts_by_addr[str(N0)] == {"host": str(N0), "status": "ready", "mem_mb": 8192, "cpu_pct": 400}
    assert hosts_by_addr[str(N1)] == {"host": str(N1), "status": "drained", "mem_mb": 0, "cpu_pct": 0}
    assert hosts_by_addr[str(N2)] == {"host": str(N2), "status": "offline", "mem_mb": 0, "cpu_pct": 0}

    pods_by_v6 = {p["v6"]: p for p in report["pods"]}
    assert pods_by_v6[str(p_ready)]["phase"] == "ready"
    assert pods_by_v6[str(p_ready)]["real_vip"] is True
    assert pods_by_v6[str(p_paused)]["phase"] == "paused"
    assert pods_by_v6[str(p_waking)]["phase"] == "waking"
    assert pods_by_v6[str(p_rvip)]["phase"] == "real-vip-held"
    assert pods_by_v6[str(p_rvip)]["real_vip"] is True
    assert pods_by_v6[str(p_rvip)]["owner"] == "-"
    assert pods_by_v6[str(p_unowned)]["phase"] == "unowned"
    assert pods_by_v6[str(p_unowned)]["real_vip"] is False

    # CLI main() parsing for evict (--reason health|voluntary, --sticky) & fence-watchdog (--force)
    calls: list[tuple[Any, ...]] = []
    monkeypatch.setattr(
        ctl, "cmd_evict", lambda t, sticky=False, reason="voluntary": calls.append(("evict", t, sticky, reason))
    )
    monkeypatch.setattr(ctl, "cmd_fence_watchdog", lambda force=False: calls.append(("fw", force)))

    monkeypatch.setattr(sys, "argv", ["pod-mesh-ctl", "evict", "--reason", "health", "pod-mesh-app"])
    ctl.main()
    monkeypatch.setattr(sys, "argv", ["pod-mesh-ctl", "evict", "--sticky", "--reason=voluntary", "pod-mesh-app"])
    ctl.main()
    monkeypatch.setattr(sys, "argv", ["pod-mesh-ctl", "fence-watchdog"])
    ctl.main()
    monkeypatch.setattr(sys, "argv", ["pod-mesh-ctl", "fence-watchdog", "--force"])
    ctl.main()
    assert calls == [
        ("evict", "pod-mesh-app", False, "health"),
        ("evict", "pod-mesh-app", True, "voluntary"),
        ("fw", False),
        ("fw", True),
    ]

    monkeypatch.setattr(sys, "argv", ["pod-mesh-ctl", "evict", "--reason", "bogus", "pod-mesh-app"])
    with pytest.raises(SystemExit, match="Invalid --reason"):
        ctl.main()


# ---------------------------------------------------------------------------
# 7. Review-Audit Regression Tests (#157 / #158)
# ---------------------------------------------------------------------------


def test_regression_fetch_bgpd_outputs_fallback_no_wake_vip_poisoning_and_non_json_tolerance(
    monkeypatch: pytest.MonkeyPatch,
):
    pod_wake = _pod("pod-mesh-wake", POD_V6, startup="sleep", wake_vips=(f"{POD_V6}/128",))
    pod_live = _pod("pod-mesh-live", CHILD_V6, startup="sleep", wake_vips=(f"{CHILD_V6}/128", "198.51.100.10/32"))

    # 1. Direct parse_safi1_real_vips tolerates non-JSON FRR diagnostics (`% Network not in table`)
    #    and honours include_routes=False.
    mixed_diag = "\n".join([
        "% Network not in table",
        json.dumps({"prefix": f"{POD_V6}/128", "paths": [{"valid": True, "largeCommunity": {"list": [ctl.WAKE_LCOMM]}}]}),
        "% Unknown command: show bgp ipv4 unicast 198.51.100.10/32 json",
        json.dumps({"prefix": f"{CHILD_V6}/128", "paths": [{"valid": True, "locPrf": 100}]}),
        json.dumps({"routes": {f"{POD_V6}/128": [{"valid": True}]}}),
    ])
    assert ctl.parse_safi1_real_vips(mixed_diag, include_routes=False) == {f"{CHILD_V6}/128"}
    assert ctl.parse_safi1_real_vips(mixed_diag, include_routes=True) == {f"{POD_V6}/128", f"{CHILD_V6}/128"}

    # 2. _fetch_bgpd_outputs fallback: `show bgp ipv6 unicast json` omits largeCommunity for WAKE_VIP!
    #    Fallback MUST NOT treat summary `routes` doc as REAL_VIP, and VIP query uses ignore_cmd_errors=True
    #    while tolerating `% Network not in table` without wiping SAFI 133 rules.
    vty_calls: list[tuple[list[str], bool]] = []
    fs_json = json.dumps([
        {"to": f"{N0}/128", "from": f"{N0}/128", "proto": "= 2", "dstp": "= 0", "srcp": "= 256", "pktlen": "= 200"},
    ])
    # Summary table lists POD_V6 WITHOUT largeCommunity (exact FRR bgpd behavior!)
    summary_u6 = json.dumps({
        "routes": {
            f"{N0}/128": [{"valid": True}],
            f"{POD_V6}/128": [{"valid": True}],
        }
    })

    def _mock_vty(_pod: str, cmds: list[str], *, ignore_cmd_errors: bool = False, **_kw: Any) -> str:
        vty_calls.append((list(cmds), ignore_cmd_errors))
        if cmds[0].startswith("show bgp ipv6 unicast prefix-list"):
            raise OSError("prefix-list not configured")
        if cmds[0] == "show bgp ipv6 unicast json":
            return f"{summary_u6}\n{fs_json}"
        # Per-prefix VIP query: POD_V6 carries WAKE_LCOMM, 198.51.100.10 returns FRR diagnostic, CHILD_V6 is REAL_VIP
        return "\n".join([
            json.dumps({"prefix": f"{POD_V6}/128", "paths": [{"valid": True, "largeCommunity": {"list": [ctl.WAKE_LCOMM]}}]}),
            json.dumps({"prefix": f"{CHILD_V6}/128", "paths": [{"valid": True, "locPrf": 100}]}),
            "% Network not in table",
        ])

    monkeypatch.setattr(ctl, "query_bgpd_vty_socket", _mock_vty)
    _, rules, real_vips = ctl._fetch_bgpd_outputs("pod-bgp", pods=[pod_wake, pod_live])
    assert len(rules) == 1 and rules[0].src == N0
    assert real_vips == {f"{CHILD_V6}/128"}  # WAKE_VIP NOT poisoned by summary table!
    assert vty_calls[-1][1] is True  # vip_cmds queried with ignore_cmd_errors=True

    # 3. VIP query raising OSError/ValueError MUST NEVER wipe SAFI 133 rules (no spurious quorum loss!)
    def _mock_vty_vip_fail(_pod: str, cmds: list[str], *, ignore_cmd_errors: bool = False, **_kw: Any) -> str:
        if ignore_cmd_errors:
            raise OSError("vtysh VIP query failed")
        return f"{summary_u6}\n{fs_json}"

    monkeypatch.setattr(ctl, "query_bgpd_vty_socket", _mock_vty_vip_fail)
    _, rules2, real_vips2 = ctl._fetch_bgpd_outputs("pod-bgp", pods=[pod_wake])
    assert len(rules2) == 1 and rules2[0].src == N0
    assert real_vips2 is None


def test_regression_withdraw_preserves_already_armed_make_before_break_pause(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    etc_dir, _, state_dir = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    _write_lazy_pod_unit(etc_dir, "pod-mesh-lazy", POD_V6, wake_vips=f"{POD_V6}/128")
    ctl._ensure_state_dirs()

    events: list[str] = []
    monkeypatch.setattr(ctl, "_batch_failed_mesh_units", lambda: set())
    monkeypatch.setattr(
        ctl, "_sync_pod_wake_routes", lambda meta, *, install: events.append(f"routes:{install}:{meta.name}")
    )
    monkeypatch.setattr(ctl, "sync_wake_firewall", lambda pods=None: events.append("fw"))
    monkeypatch.setattr(ctl, "_send_notify_dgram", lambda msg: events.append(f"dgram:{msg}"))
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda cmd, **_kw: subprocess.CompletedProcess(cmd, 0, stdout="", stderr=""),
    )

    # Direct `cmd_notify("pause", ...)` arms paused/ + table 196 + OWNED_PAUSED/WAKE_VIP and stops mesh-elect@.
    ctl.cmd_notify("pause", "pod-mesh-lazy")
    assert (state_dir / "paused" / "pod-mesh-lazy").is_file()
    (state_dir / "ready" / "pod-mesh-lazy").write_text(str(POD_V6), encoding="utf-8")

    # ExecStopPost then runs `mesh-notify withdraw` with SERVICE_RESULT=success while mesh-elect@ is stopping
    # (so _targets_active_without_stop_job is True ONLY for ("mesh-quorum.target",), False when mesh-elect@ included!).
    events.clear()
    monkeypatch.setenv("SERVICE_RESULT", "success")
    monkeypatch.setenv("EXIT_CODE", "exited")
    monkeypatch.setattr(
        ctl,
        "_targets_active_without_stop_job",
        lambda *targets: targets == ("mesh-quorum.target",),
    )

    ctl.cmd_notify("withdraw", "pod-mesh-lazy")
    assert (state_dir / "paused" / "pod-mesh-lazy").is_file()
    assert not (state_dir / "ready" / "pod-mesh-lazy").exists()
    assert events == []  # Did NOT remove table 196 or withdraw OWNED_PAUSED / WAKE_VIP!

    # Negative control 1: allow_idle_pause=False tears down paused state & withdraws
    ctl.cmd_notify("withdraw", "pod-mesh-lazy", allow_idle_pause=False)
    assert not (state_dir / "paused" / "pod-mesh-lazy").exists()
    assert "routes:False:pod-mesh-lazy" in events
    assert f"dgram:withdraw pod-mesh-lazy {POD_V6}" in events

    # Negative control 2: quorum lost -> withdraw tears down paused state even on SERVICE_RESULT=success
    events.clear()
    (state_dir / "paused" / "pod-mesh-lazy").write_text(str(POD_V6), encoding="utf-8")
    monkeypatch.setattr(ctl, "_targets_active_without_stop_job", lambda *_targets: False)
    ctl.cmd_notify("withdraw", "pod-mesh-lazy")
    assert not (state_dir / "paused" / "pod-mesh-lazy").exists()
    assert f"dgram:withdraw pod-mesh-lazy {POD_V6}" in events


def test_regression_compute_reconcile_plan_fails_closed_when_active_units_is_none(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _, _, state_dir = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N1}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    ctl._ensure_state_dirs()
    pod = _pod("pod-mesh-app", POD_V6, startup="sleep")
    timing = ctl.TimingConfig()

    # 1. Dual-OWNED loser when active_units=None MUST fence and MUST NOT emit bare withdraw
    rules_dual_paused = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.OWNED_PAUSED),
            _pod_rule(POD_V6, N1, ctl.PodWireState.OWNED_PAUSED),
        ]
    )
    p_dual = ctl.compute_reconcile_plan(
        N1, CLUSTER, rules_dual_paused, [pod], ctl.ReconcilerState(), 1_000, timing, active_units=None
    )
    assert p_dual.fence_units == ["pod-mesh-app"]
    assert ("withdraw", "pod-mesh-app") not in p_dual.notify_actions

    # 2. Drained self-owner when active_units=None MUST NOT emit premature withdraw
    rules_self_drained = (
        [_host_ready(N0), _host_drained(N1), _host_ready(N2)]
        + _eligible(POD_V6, [N0, N1, N2])
        + [_pod_rule(POD_V6, N1, ctl.PodWireState.OWNED_PAUSED)]
    )
    p_drain = ctl.compute_reconcile_plan(
        N1,
        CLUSTER,
        rules_self_drained,
        [pod],
        ctl.ReconcilerState(),
        1_000,
        timing,
        local_drained=True,
        active_units=None,
    )
    assert ("withdraw", "pod-mesh-app") not in p_drain.notify_actions
    assert {u: a for a, u in p_drain.systemd_actions}["mesh-elect@pod-mesh-app.target"] == "stop"

    # 3. Orphaned paused/waking cleanup on drained/vetoed unowned host MUST fail closed when active_units=None
    (state_dir / "paused" / "pod-mesh-app").write_text(str(POD_V6), encoding="utf-8")
    rules_unowned_drained = [_host_ready(N0), _host_drained(N1), _host_ready(N2)] + _eligible(POD_V6, [N0, N2])
    p_orphan = ctl.compute_reconcile_plan(
        N1,
        CLUSTER,
        rules_unowned_drained,
        [pod],
        ctl.ReconcilerState(),
        1_000,
        timing,
        local_drained=True,
        active_units=None,
    )
    assert ("withdraw", "pod-mesh-app") not in p_orphan.notify_actions

    # 4. Auto-unevict MUST fail closed when active_units=None (even if peer is READY!)
    pod_vetoed = _pod("pod-mesh-app", POD_V6, startup="sleep", masked=True)
    rules_peer_ready = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N2])
        + [
            _pod_rule(POD_V6, N1, ctl.PodWireState.VETOED),
            _pod_rule(POD_V6, N0, ctl.PodWireState.READY),
        ]
    )
    for vk in ("health", "voluntary"):
        p_au = ctl.compute_reconcile_plan(
            N1,
            CLUSTER,
            rules_peer_ready,
            [pod_vetoed],
            ctl.ReconcilerState(),
            1_000,
            timing,
            veto_kinds={"pod-mesh-app": vk},
            active_units=None,
        )
        assert p_au.auto_unevict_units == []


@pytest.mark.parametrize(
    "env_key,expected",
    [
        ("", "0"),
        ("POD_MESH_NODES", "1"),
        ("POD_MESH_PEERS", "1"),
        ("POD_MESH_ROUTE_REFLECTORS", "1"),
        ("POD_MESH_CORE_RR", "1"),
        ("POD_MESH_ANCHORS", "1"),
    ],
)
def test_regression_pod_runtime_mesh_enabled_all_topology_vars_and_usage(
    env_key: str, expected: str
):
    rt_text = RUNTIME_PATH.read_text(encoding="utf-8")
    assert "mesh-evict [--sticky] [--reason health|voluntary] <unit>" in rt_text
    assert "mesh-fence-watchdog [--force]" in rt_text

    # Extract and execute the exact MESH_ENABLED shell guard from pod-runtime
    lines = rt_text.splitlines()
    start = next(i for i, ln in enumerate(lines) if ln.strip() == "MESH_ENABLED=0")
    snippet = "\n".join(lines[start : start + 4]) + "\nprintf '%s' \"$MESH_ENABLED\"\n"
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin")}
    if env_key:
        env[env_key] = str(N1)
    res = subprocess.run(["/bin/sh", "-c", snippet], env=env, capture_output=True, text=True, check=True)
    assert res.stdout == expected


def test_regression_compose_frr_numeric_ibgp_rr_asn_omits_ebgp_multihop():
    base_frr = "router bgp 65001\n bgp router-id 10.0.0.1\nexit\n"
    cfg_same_asn = {
        "self_v6": str(N0),
        "cluster_nodes": [str(N0), str(N1), str(N2)],
        "route_reflectors": [str(RR0), str(RR1)],
        "rr_remote_as": "65001",  # numeric ASN == host_asn -> iBGP!
        "local_speaker_v6": "fd00::2",
        "local_speaker_port": 1791,
        "bmp_listen": "127.0.0.1:1790",
    }
    out_same = ctl.compose_frr_config(base_frr, cfg_same_asn)
    assert " neighbor mesh-rr remote-as 65001\n" in out_same
    assert " neighbor mesh-rr graceful-restart-disable\n" in out_same
    assert " neighbor mesh-rr ebgp-multihop" not in out_same

    cfg_diff_asn = dict(cfg_same_asn, rr_remote_as="65500")
    out_diff = ctl.compose_frr_config(base_frr, cfg_diff_asn)
    assert " neighbor mesh-rr remote-as 65500\n" in out_diff
    assert " neighbor mesh-rr ebgp-multihop 4\n" in out_diff



def test_real_vip_fail_closed_on_vty_error_or_budget_exhaustion(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod("pod-mesh-app", POD_V6, wake_vips=(f"{POD_V6}/128", "198.51.100.55/32"))
    base_stream = "\n".join([
        json.dumps({"routes": {f"{N0}/128": [{"valid": True}]}}),
        json.dumps([
            {"to": f"{N0}/128", "from": f"{N0}/128", "proto": "= 2", "dstp": "= 0", "srcp": "= 256", "pktlen": "= 200"}
        ]),
    ])

    # 1. TimeoutError/OSError on VIP query returns real_vips=None (not empty set)
    for exc in (TimeoutError("vip timeout"), OSError("vty closed")):
        def _query(_pod: str, cmds: list[str], **_kw: Any) -> str:
            if any("show bgp " in c and " unicast " in c and "json" in c and "prefix-list" not in c for c in cmds):
                raise exc
            return base_stream

        monkeypatch.setattr(ctl, "query_bgpd_vty_socket", _query)
        _, rules_out, rv_out = ctl._fetch_bgpd_outputs("pod-bgp", pods=[pod], timeout=5.0)
        assert len(rules_out) == 1
        assert rv_out is None

    # 2. Exhausted remaining timeout budget returns real_vips=None without querying VIPs
    clock = [0.0]
    vip_called = []

    def _monotonic() -> float:
        return clock[0]

    def _slow_query(_pod: str, cmds: list[str], **_kw: Any) -> str:
        if any("flowspec" in c for c in cmds):
            clock[0] = 4.98
            return base_stream
        vip_called.append(cmds)
        return ""

    monkeypatch.setattr(ctl.time, "monotonic", _monotonic)
    monkeypatch.setattr(ctl, "query_bgpd_vty_socket", _slow_query)
    _, rules_budget, rv_budget = ctl._fetch_bgpd_outputs("pod-bgp", pods=[pod], timeout=5.0)
    assert len(rules_budget) == 1
    assert rv_budget is None
    assert vip_called == []

    # 3. compute_reconcile_plan fails closed on unowned bundles when real_vip_ok=False,
    #    clears settle_since_ms, and still runs Pass 0 self-fencing past lease_ms.
    timing = ctl.TimingConfig(settle_ms=2_000, lease_ms=6_000, takeover_hold_ms=24_000)
    st = ctl.ReconcilerState()
    rules_q = _base_hosts([N0, N1, N2]) + _eligible(POD_V6, [N0, N1, N2])
    st.settle_since_ms["pod-mesh-app"] = 1_000
    plan_hold = ctl.compute_reconcile_plan(
        N0,
        CLUSTER,
        rules_q,
        [pod],
        st,
        10_000,
        timing,
        real_vip_bundles=set(),
        real_vip_ok=False,
        active_units=set(),
    )
    assert plan_hold.notify_actions == []
    assert "pod-mesh-app" not in st.settle_since_ms
    assert plan_hold.fence_units == []

    # Pass 0 still self-fences when quorum is lost beyond lease_ms even with real_vip_ok=False
    st.quorum_active = True
    st.last_confirmed_quorum_ms = 10_000
    plan_fence = ctl.compute_reconcile_plan(
        N0,
        CLUSTER,
        [],
        [pod],
        st,
        17_000,
        timing,
        real_vip_bundles=set(),
        real_vip_ok=False,
        active_units=set(),
    )
    assert plan_fence.fence_units == ["*"]
    assert ("stop", "mesh-quorum.target") in plan_fence.systemd_actions


def test_marshal_cluster_status_wake_vips_and_unavailable(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    p_main = IPv6Address("2001:db8:30::40")
    p_child = IPv6Address("2001:db8:30::41")
    p_other = IPv6Address("2001:db8:30::42")
    root = _pod("pod-mesh-root", p_main, wake_vips=("198.51.100.40/32",))
    child = _pod("pod-mesh-child", p_child, colocate="pod-mesh-root")
    other = _pod("pod-mesh-other", p_other, wake_vips=(f"{p_other}/128",))

    rules = [
        _host_ready(N0, 512, 400),
        _host_ready(N1, 512, 400),
        *_eligible(p_main, [N0, N1]),
        *_eligible(p_child, [N0, N1]),
        *_eligible(p_other, [N0, N1]),
    ]
    report = ctl.marshal_cluster_status(
        N0,
        CLUSTER,
        rules,
        real_vips={"198.51.100.40/32"},
        pods=[root, child, other],
    )
    assert report["real_vip_ok"] is True
    by_v6 = {p["v6"]: p for p in report["pods"]}
    assert by_v6[str(p_main)]["real_vip"] is True
    assert by_v6[str(p_main)]["phase"] == "real-vip-held"
    assert by_v6[str(p_child)]["real_vip"] is True
    assert by_v6[str(p_child)]["phase"] == "real-vip-held"
    assert by_v6[str(p_other)]["real_vip"] is False
    assert by_v6[str(p_other)]["phase"] == "unowned"

    report_unavail = ctl.marshal_cluster_status(
        N0,
        CLUSTER,
        rules,
        real_vips=None,
        pods=[root, child, other],
    )
    assert report_unavail["real_vip_ok"] is False
    by_v6_u = {p["v6"]: p for p in report_unavail["pods"]}
    assert by_v6_u[str(p_main)]["real_vip"] is None
    assert by_v6_u[str(p_main)]["phase"] == "real-vip-unavailable"
    assert by_v6_u[str(p_other)]["phase"] == "real-vip-unavailable"


def test_cmd_unevict_calls_daemon_reload(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    cmds: list[list[str]] = []
    monkeypatch.setattr(ctl.subprocess, "run", lambda cmd, **_kw: cmds.append(list(cmd)))
    monkeypatch.setattr(ctl, "cmd_notify", lambda *_a, **_kw: None)
    monkeypatch.setattr(ctl, "_resolve_unit_v6", lambda _u: str(POD_V6))
    ctl.cmd_unevict("pod-mesh-app")
    assert ["/bin/systemctl", "unmask", "--runtime", "pod-mesh-app.service"] in cmds
    assert ["/bin/systemctl", "daemon-reload"] in cmds
    assert cmds.index(["/bin/systemctl", "daemon-reload"]) > cmds.index(
        ["/bin/systemctl", "unmask", "--runtime", "pod-mesh-app.service"]
    )


def test_stale_runtime_mask_without_veto_kind_auto_unevicts_on_ready_only(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f'POD_MESH_SELF_V6={N0}', f'POD_MESH_NODES={N0},{N1},{N2}'],
    )
    pod = _pod('pod-mesh-app', POD_V6, masked=True, persistent_masked=False)
    timing = ctl.TimingConfig()
    rules_paused = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.VETOED),
            _pod_rule(POD_V6, N1, ctl.PodWireState.OWNED_PAUSED),
        ]
    )
    p_paused = ctl.compute_reconcile_plan(
        N0,
        CLUSTER,
        rules_paused,
        [pod],
        ctl.ReconcilerState(),
        1_000,
        timing,
        veto_kinds={},
        active_units=set(),
    )
    assert p_paused.auto_unevict_units == []

    rules_ready = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.VETOED),
            _pod_rule(POD_V6, N1, ctl.PodWireState.READY),
        ]
    )
    p_ready = ctl.compute_reconcile_plan(
        N0,
        CLUSTER,
        rules_ready,
        [pod],
        ctl.ReconcilerState(),
        1_000,
        timing,
        veto_kinds={},
        active_units=set(),
    )
    assert p_ready.auto_unevict_units == ['pod-mesh-app']


def test_persistent_mask_without_veto_kind_never_auto_unevicts(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f'POD_MESH_SELF_V6={N0}', f'POD_MESH_NODES={N0},{N1},{N2}'],
    )
    etc_dir = tmp_path / 'etc-systemd'
    run_dir = tmp_path / 'run-systemd'
    etc_dir.mkdir()
    run_dir.mkdir()
    monkeypatch.setattr(ctl, 'RUN_UNITS_DIR', run_dir)
    monkeypatch.setattr(ctl, 'UNIT_DIRS', [etc_dir, run_dir])
    (etc_dir / 'pod-mesh-persist.service').symlink_to('/dev/null')
    (run_dir / 'pod-mesh-runtime.service').symlink_to('/dev/null')
    assert ctl.is_unit_masked_locally('pod-mesh-persist') is True
    assert ctl.is_unit_persistent_masked_locally('pod-mesh-persist') is True
    assert ctl.is_unit_masked_locally('pod-mesh-runtime') is True
    assert ctl.is_unit_persistent_masked_locally('pod-mesh-runtime') is False

    pod = _pod('pod-mesh-persist', POD_V6, masked=True, persistent_masked=True)
    rules_ready = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.VETOED),
            _pod_rule(POD_V6, N1, ctl.PodWireState.READY),
        ]
    )
    p_ready = ctl.compute_reconcile_plan(
        N0,
        CLUSTER,
        rules_ready,
        [pod],
        ctl.ReconcilerState(),
        1_000,
        ctl.TimingConfig(),
        veto_kinds={},
        active_units=set(),
    )
    assert p_ready.auto_unevict_units == []
    p_vk_health = ctl.compute_reconcile_plan(
        N0,
        CLUSTER,
        rules_ready,
        [pod],
        ctl.ReconcilerState(),
        1_000,
        ctl.TimingConfig(),
        veto_kinds={'pod-mesh-persist': 'health'},
        active_units=set(),
    )
    assert p_vk_health.auto_unevict_units == []


def test_explicit_sticky_veto_never_auto_unevicts_on_ready(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f'POD_MESH_SELF_V6={N0}', f'POD_MESH_NODES={N0},{N1},{N2}'],
    )
    pod = _pod('pod-mesh-app', POD_V6, masked=True, persistent_masked=False)
    rules_ready = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.VETOED),
            _pod_rule(POD_V6, N1, ctl.PodWireState.READY),
        ]
    )
    p_sticky = ctl.compute_reconcile_plan(
        N0,
        CLUSTER,
        rules_ready,
        [pod],
        ctl.ReconcilerState(),
        1_000,
        ctl.TimingConfig(),
        veto_kinds={'pod-mesh-app': 'sticky'},
        active_units=set(),
    )
    assert p_sticky.auto_unevict_units == []


def test_pod_runtime_cleanup_network_noop_in_init_net():
    repo_root = Path(__file__).resolve().parent.parent
    pod_runtime = repo_root / 'host/usr/lib/systemd/pod-runtime'
    defaults_conf = repo_root / 'host/etc/systemd/system/pod-.service.d/10-defaults.conf'
    assert 'ExecStopPost=-/usr/lib/systemd/pod-runtime cleanup-network' in defaults_conf.read_text()
    proc = subprocess.run(
        ['/bin/sh', str(pod_runtime), 'cleanup-network'],
        capture_output=True,
        text=True,
        check=False,
        timeout=10,
    )
    assert proc.returncode == 0, proc.stderr
    assert proc.stdout == ''
