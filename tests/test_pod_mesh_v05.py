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
        is_withdraw, ctl.ServiceKind.POD_RECORD, POD_V6, N0, state, mem_16m=99, cpu_pct=88
    )
    decoded = _extract_safi133_tuples(upd_ibgp)
    assert decoded == [(is_withdraw, POD_V6, N0, int(state), 1, 0, 0)]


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
    init_pkts = ctl._build_initial_speak_updates(N0, 512, 400)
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

    # 3. Explicit POD_MESH_PEERS + POD_MESH_ROUTE_REFLECTORS + numeric RR ASN
    _setup_mesh_env(
        tmp_path / "rr_and_peers",
        monkeypatch,
        [
            f"POD_MESH_SELF_V6={N0}",
            f"POD_MESH_NODES={N0},{N1},{N2}",
            f"POD_MESH_PEERS={N1},{N2}",
            f"POD_MESH_ROUTE_REFLECTORS={RR0},{RR1}",
            "POD_MESH_RR_REMOTE_AS=65500",
        ],
    )
    cfg_both = ctl.load_mesh_config()
    assert cfg_both["route_reflectors"] == [str(RR0), str(RR1)]
    assert cfg_both["peers"] == [str(N1), str(N2)]
    assert cfg_both["rr_remote_as"] == "65500"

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
    assert "  no neighbor mesh-rr activate\n" in out
    assert "  no neighbor mesh-peers activate\n" in out
    assert "rm-mesh-u6" not in out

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
    ["better_host_undrains", "peer_owned_arrives", "quorum_drops"],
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
    "reason,expected_kind",
    [
        ("voluntary", "voluntary"),
        ("health", "health"),
    ],
)
def test_admin_detail2_evict_from_all_four_substates(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    substate: str,
    reason: str,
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
            subprocess.CompletedProcess(cmd, 3 if (len(cmd) >= 2 and cmd[1] == "is-active") else 0, stdout="", stderr=""),
        )[1],
    )

    ctl.cmd_evict("pod-mesh-lazy", reason=reason)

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
    stop_cmd = "subproc:/bin/systemctl stop mesh-elect@pod-mesh-lazy.target"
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
    (state_dir / "ready" / "pod-mesh-paused").write_text(str(POD_V6), encoding="utf-8")
    (state_dir / "waking" / "pod-mesh-waking").write_text(str(wake_v6), encoding="utf-8")
    (state_dir / "ready" / "pod-mesh-waking").write_text(str(wake_v6), encoding="utf-8")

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
    assert "fw" in events
    assert not (state_dir / "ready" / "pod-mesh-paused").exists()
    assert (state_dir / "ready" / "pod-mesh-waking").exists()
    assert f"dgram:withdraw pod-mesh-paused {POD_V6}" in events
    assert not any(e.startswith("dgram:withdraw pod-mesh-waking") for e in events)

    drain_idx = events.index("dgram:drain-node local")
    assert drain_idx < events.index(f"dgram:withdraw pod-mesh-paused {POD_V6}")
    assert not any(e.startswith("subproc:/bin/systemctl stop ") for e in events)
    assert not any(e.startswith("subproc:/bin/systemctl kill ") for e in events)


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
def test_admin_detail4_health_veto_no_ping_pong_vs_voluntary(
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

    # 1. health clears once peer reaches READY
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

    # 2. End-to-end reconcile_once unmasks, deletes veto_kind + vetoed, emits unveto + eligible
    notifies: list[tuple[str, str]] = []
    subprocs: list[list[str]] = []
    monkeypatch.setattr(ctl, "_fetch_bgpd_outputs", lambda *_a, **_kw: ({}, rules_peer_ready))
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

    # 3. cmd_health triggers mesh-stepdown@ via systemctl --no-block (never cmd_evict in-process)
    subprocs.clear()
    evict_calls: list[tuple[str, str]] = []
    probe_results = iter([True, False, False])
    monkeypatch.setattr(ctl, "run_health_probe", lambda *_a, **_kw: next(probe_results))
    monkeypatch.setattr(ctl, "_is_clean_idle_shutdown", lambda *_a: False)
    monkeypatch.setattr(ctl, "_sd_notify", lambda *_a: None)
    monkeypatch.setattr(ctl, "cmd_evict", lambda u, reason="voluntary": evict_calls.append((u, reason)))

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
    assert evict_calls == []
    assert subprocs == [["/bin/systemctl", "start", "--no-block", "mesh-stepdown@pod-mesh-lazy.service"]]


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

    # Case 3 (Option A): Dual-OWNED loser in OWNED_PAUSED unconditionally fences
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
    assert p_paused_loser.fence_units == ["pod-mesh-app"]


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
        timers={"settle_ms": 2_000, "fencing_safe": True},
    )
    assert report["observer"] == str(N0)
    assert report["quorum"] is True
    assert report["live_hosts"] == 2
    assert report["total_hosts"] == 3
    assert "real_vip_ok" not in report
    hosts_by_addr = {h["host"]: h for h in report["hosts"]}
    assert hosts_by_addr[str(N0)] == {"host": str(N0), "status": "ready", "mem_mb": 8192, "cpu_pct": 400}
    assert hosts_by_addr[str(N1)] == {"host": str(N1), "status": "drained", "mem_mb": 0, "cpu_pct": 0}
    assert hosts_by_addr[str(N2)] == {"host": str(N2), "status": "offline", "mem_mb": 0, "cpu_pct": 0}

    pods_by_v6 = {p["v6"]: p for p in report["pods"]}
    assert pods_by_v6[str(p_ready)]["phase"] == "ready"
    assert pods_by_v6[str(p_paused)]["phase"] == "paused"
    assert pods_by_v6[str(p_waking)]["phase"] == "waking"
    assert pods_by_v6[str(p_rvip)]["phase"] == "unowned"
    assert pods_by_v6[str(p_rvip)]["owner"] == "-"
    assert pods_by_v6[str(p_unowned)]["phase"] == "unowned"
    for entry in report["pods"]:
        assert "real_vip" not in entry

    # CLI main() parsing for evict (--reason health|voluntary) & fence-watchdog (--force)
    calls: list[tuple[Any, ...]] = []
    monkeypatch.setattr(
        ctl, "cmd_evict", lambda t, reason="voluntary": calls.append(("evict", t, reason))
    )
    monkeypatch.setattr(ctl, "cmd_fence_watchdog", lambda force=False: calls.append(("fw", force)))

    monkeypatch.setattr(sys, "argv", ["pod-mesh-ctl", "evict", "--reason", "health", "pod-mesh-app"])
    ctl.main()
    monkeypatch.setattr(sys, "argv", ["pod-mesh-ctl", "evict", "--reason=voluntary", "pod-mesh-app"])
    ctl.main()
    monkeypatch.setattr(sys, "argv", ["pod-mesh-ctl", "fence-watchdog"])
    ctl.main()
    monkeypatch.setattr(sys, "argv", ["pod-mesh-ctl", "fence-watchdog", "--force"])
    ctl.main()
    assert calls == [
        ("evict", "pod-mesh-app", "health"),
        ("evict", "pod-mesh-app", "voluntary"),
        ("fw", False),
        ("fw", True),
    ]

    monkeypatch.setattr(sys, "argv", ["pod-mesh-ctl", "evict", "--sticky", "pod-mesh-app"])
    with pytest.raises(SystemExit, match="Unknown evict option: --sticky"):
        ctl.main()

    monkeypatch.setattr(sys, "argv", ["pod-mesh-ctl", "evict", "--reason", "bogus", "pod-mesh-app"])
    with pytest.raises(SystemExit, match="Invalid --reason"):
        ctl.main()


# ---------------------------------------------------------------------------
# 7. Review-Audit Regression Tests (#157 / #158)
# ---------------------------------------------------------------------------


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

    # With already-paused short-circuit removed, withdraw while mesh-elect@ is stopping tears down paused state
    events.clear()
    monkeypatch.setenv("SERVICE_RESULT", "success")
    monkeypatch.setenv("EXIT_CODE", "exited")
    monkeypatch.setattr(
        ctl,
        "_targets_active_without_stop_job",
        lambda *targets: targets == ("mesh-quorum.target",),
    )

    ctl.cmd_notify("withdraw", "pod-mesh-lazy")
    assert not (state_dir / "paused" / "pod-mesh-lazy").exists()
    assert not (state_dir / "ready" / "pod-mesh-lazy").exists()
    assert "routes:False:pod-mesh-lazy" in events
    assert f"dgram:withdraw pod-mesh-lazy {POD_V6}" in events

    # Normal clean stop on active sleep pod (both quorum and mesh-elect@ active) transitions into pause
    events.clear()
    monkeypatch.setattr(ctl, "_targets_active_without_stop_job", lambda *_targets: True)
    ctl.cmd_notify("withdraw", "pod-mesh-lazy")
    assert (state_dir / "paused" / "pod-mesh-lazy").is_file()
    assert "routes:True:pod-mesh-lazy" in events
    assert f"dgram:pause pod-mesh-lazy {POD_V6}" in events

    # Negative control: quorum lost -> withdraw tears down paused state even on SERVICE_RESULT=success
    events.clear()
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
    assert "mesh-evict [--reason health|voluntary] <unit>" in rt_text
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


def test_cmd_unevict_refuses_persistent_mask_and_still_masked(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    etc_dir, run_dir, state_dir = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    assert ctl._VETO_KINDS == frozenset({"health", "voluntary"})
    ctl._ensure_state_dirs()

    # 1. Persistent /etc mask refuses BEFORE unlinking state or calling systemctl/notify
    (etc_dir / "pod-mesh-app.service").symlink_to("/dev/null")
    (state_dir / "veto_kind" / "pod-mesh-app").write_text("voluntary", encoding="utf-8")
    (state_dir / "vetoed" / "pod-mesh-app").write_text(str(POD_V6), encoding="utf-8")

    notifies: list[tuple[str, str, str]] = []
    subprocs: list[list[str]] = []
    monkeypatch.setattr(ctl, "cmd_notify", lambda act, u, v6="": notifies.append((act, u, v6)))
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda cmd, **_kw: (
            subprocs.append(cmd),
            subprocess.CompletedProcess(cmd, 0, stdout="", stderr=""),
        )[1],
    )

    with pytest.raises(SystemExit, match="persistently masked under /etc/systemd/system/"):
        ctl.cmd_unevict("pod-mesh-app")
    assert (state_dir / "veto_kind" / "pod-mesh-app").exists()
    assert (state_dir / "vetoed" / "pod-mesh-app").exists()
    assert notifies == []
    assert subprocs == []

    # 2. Runtime mask that remains masked after unmask --runtime refuses to emit unveto/eligible
    (etc_dir / "pod-mesh-app.service").unlink()
    _write_lazy_pod_unit(tmp_path / "usr", "pod-mesh-app", POD_V6, wake_vips=f"{POD_V6}/128")
    (run_dir / "pod-mesh-app.service").symlink_to("/dev/null")

    with pytest.raises(SystemExit, match="still masked"):
        ctl.cmd_unevict("pod-mesh-app")
    assert notifies == []
    assert any(c == ["/bin/systemctl", "unmask", "--runtime", "pod-mesh-app.service"] for c in subprocs)

    # 3. Clean runtime-masked unit unmasks and emits unveto + eligible
    (run_dir / "pod-mesh-app.service").unlink()
    (state_dir / "veto_kind" / "pod-mesh-app").write_text("voluntary", encoding="utf-8")
    (state_dir / "vetoed" / "pod-mesh-app").write_text(str(POD_V6), encoding="utf-8")
    ctl.cmd_unevict("pod-mesh-app")
    assert not (state_dir / "veto_kind" / "pod-mesh-app").exists()
    assert not (state_dir / "vetoed" / "pod-mesh-app").exists()
    assert [(a, u) for a, u, _ in notifies] == [
        ("unveto", "pod-mesh-app"),
        ("eligible", "pod-mesh-app"),
    ]


def test_cmd_evict_rejects_invalid_reason(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    with pytest.raises(ValueError, match="Invalid evict reason"):
        ctl.cmd_evict("pod-mesh-app", reason="sticky")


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


# ---------------------------------------------------------------------------
# 7. Phase 2 Option A, 6 live bug fixes, transition logging & idle caching tests
# ---------------------------------------------------------------------------


def test_cmd_fence_watchdog_exit_code_triggers_fence_while_success_does_not(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    fenced: list[list[str] | None] = []
    monkeypatch.setattr(ctl, "fence_local_pods", lambda units, _ms=5000: fenced.append(units))

    assert "exit-code" in ctl._UNCLEAN_SERVICE_RESULTS
    for res in sorted(ctl._UNCLEAN_SERVICE_RESULTS):
        fenced.clear()
        monkeypatch.setenv("SERVICE_RESULT", res)
        assert ctl.cmd_fence_watchdog() is True
        assert fenced == [["*"]]

    fenced.clear()
    monkeypatch.setenv("SERVICE_RESULT", "success")
    assert ctl.cmd_fence_watchdog() is False
    assert fenced == []


def test_compose_frr_config_disables_ipv4_unicast_on_mesh_peers_and_rr():
    base_frr = (
        "router bgp 4200000100\n"
        " bgp router-id 185.169.244.20\n"
        " address-family ipv4 unicast\n"
        "  redistribute connected\n"
        " exit-address-family\n"
        "exit\n"
    )
    cfg = {
        "self_v6": str(N0),
        "cluster_nodes": [str(N0), str(N1), str(N2)],
        "route_reflectors": [str(RR0)],
        "peers": [str(N1), str(N2)],
        "rr_remote_as": "external",
    }
    out = ctl.compose_frr_config(base_frr, cfg)
    blocks = out.split(" address-family ipv4 unicast\n")
    assert len(blocks) == 3  # base block + mesh block
    mesh_v4_block = blocks[2].split(" exit-address-family\n")[0]
    assert "  neighbor mesh-local activate\n" in mesh_v4_block
    assert "  no neighbor mesh-rr activate\n" in mesh_v4_block
    assert "  no neighbor mesh-peers activate\n" in mesh_v4_block


def test_cmd_health_boot_poll_steady_poll_strips_notify_socket_and_no_busctl(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    etc_dir, _, state_dir = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    _write_lazy_pod_unit(etc_dir, "pod-mesh-ca", POD_V6, wake_vips=f"{POD_V6}/128", extra_service="Environment=POD_MESH_HEALTH_APPS=bgpd")
    ctl._ensure_state_dirs()

    fake_sock = str(tmp_path / "sd.sock")
    monkeypatch.setenv("NOTIFY_SOCKET", fake_sock)

    sd_calls: list[tuple[str, str]] = []
    monkeypatch.setattr(
        ctl,
        "_sd_notify",
        lambda payload: sd_calls.append((payload, ctl._NOTIFY_SOCKET_OVERRIDE or "")),
    )
    monkeypatch.setattr(ctl, "cmd_notify", lambda *_a, **_kw: None)

    popen_cmds: list[Any] = []
    orig_popen = ctl.subprocess.Popen

    def _spy_popen(cmd: Any, *args: Any, **kwargs: Any) -> Any:
        popen_cmds.append(cmd)
        return orig_popen(cmd, *args, **kwargs)

    monkeypatch.setattr(ctl.subprocess, "Popen", _spy_popen)

    probe_env_seen: list[bool] = []
    # Boot fail -> Boot ok (becomes ready) -> Steady ok -> Stop
    results = iter([False, True, True])
    waits: list[float] = []

    class _SeqEvent:
        def __init__(self) -> None:
            self._set = False

        def is_set(self) -> bool:
            return self._set

        def set(self) -> None:
            self._set = True

        def wait(self, timeout: float | None = None) -> bool:
            waits.append(float(timeout or 0.0))
            if len(waits) >= 3:
                self._set = True
            return self._set

    def _fake_probe(*_a: Any, **_kw: Any) -> bool:
        probe_env_seen.append("NOTIFY_SOCKET" in os.environ)
        return next(results)

    monkeypatch.setattr(ctl, "run_health_probe", _fake_probe)
    monkeypatch.setattr(ctl, "_is_clean_idle_shutdown", lambda *_a: False)
    monkeypatch.setattr(ctl.threading, "Event", _SeqEvent)

    ctl.cmd_health("pod-mesh-ca")

    # Boot poll is 0.1s while not yet ready, then 5.0s steady state once ready
    assert waits == [0.1, 5.0, 5.0]
    # NOTIFY_SOCKET stripped from child env on every probe, yet preserved for _sd_notify
    assert probe_env_seen == [False, False, False]
    assert sd_calls[0][0].startswith("READY=1\nWATCHDOG_USEC=")
    assert all(sock == fake_sock for _, sock in sd_calls)
    # Zero busctl subprocesses ever spawned
    assert popen_cmds == []
    assert not hasattr(ctl, "_dbus_pump")


def test_has_local_owned_or_wake_fails_closed_when_list_active_is_none(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    ctl._ensure_state_dirs()

    monkeypatch.setattr(ctl, "_list_active_mesh_units", lambda: None)
    assert ctl.has_local_owned_or_wake() is True

    monkeypatch.setattr(ctl, "_list_active_mesh_units", lambda: set())
    assert ctl.has_local_owned_or_wake() is False

    monkeypatch.setattr(ctl, "_list_active_mesh_units", lambda: {"pod-mesh-app"})
    assert ctl.has_local_owned_or_wake() is True


def test_transition_only_logging_reconcile_and_notify_dgram_error(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
):
    _, _, state_dir = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    ctl._ensure_state_dirs()
    pod = _pod("pod-mesh-app", POD_V6)
    timing = ctl.TimingConfig(settle_ms=1_000, lease_ms=6_000, takeover_hold_ms=2_000)
    st = ctl.ReconcilerState()
    rules_q = _base_hosts([N0, N1, N2]) + _eligible(POD_V6, [N0, N1, N2])

    # 1. Quorum gained -> logged
    ctl.compute_reconcile_plan(N0, CLUSTER, rules_q, [pod], st, 1_000, timing, active_units=set())
    err1 = capsys.readouterr().err
    assert "quorum gained" in err1

    # 2. Steady-state repeat (still settling) -> ZERO output
    ctl.compute_reconcile_plan(N0, CLUSTER, rules_q, [pod], st, 1_500, timing, active_units=set())
    assert capsys.readouterr().err == ""

    # 3. Promotion -> logged
    ctl.compute_reconcile_plan(N0, CLUSTER, rules_q, [pod], st, 2_100, timing, active_units=set())
    assert "promoting pod-mesh-app" in capsys.readouterr().err

    # 4. Quorum loss -> grace lease logged once, silent during grace, then hard loss logged
    iso = [_host_ready(N0)] + _eligible(POD_V6, [N0])
    ctl.compute_reconcile_plan(N0, CLUSTER, iso, [pod], st, 3_000, timing, active_units=set())
    assert "grace lease started" in capsys.readouterr().err
    ctl.compute_reconcile_plan(N0, CLUSTER, iso, [pod], st, 4_000, timing, active_units=set())
    assert capsys.readouterr().err == ""
    ctl.compute_reconcile_plan(N0, CLUSTER, iso, [pod], st, 10_000, timing, active_units=set())
    assert "hard quorum loss" in capsys.readouterr().err

    # 5. TAKEOVER_HOLD started (owner vanished) -> silent while held -> cleared on expiry
    st2 = ctl.ReconcilerState(quorum_active=True, raw_quorum=True, last_confirmed_quorum_ms=1_000)
    rules_n2_owns = _base_hosts([N0, N1, N2]) + _eligible(POD_V6, [N0, N1, N2]) + [
        _pod_rule(POD_V6, N2, ctl.PodWireState.OWNED_RUNNING)
    ]
    ctl.compute_reconcile_plan(N0, CLUSTER, rules_n2_owns, [pod], st2, 1_000, timing, active_units=set())
    capsys.readouterr()
    rules_n2_gone = _base_hosts([N0, N1]) + _eligible(POD_V6, [N0, N1])
    ctl.compute_reconcile_plan(N0, CLUSTER, rules_n2_gone, [pod], st2, 2_000, timing, active_units=set())
    assert "takeover hold started for pod-mesh-app" in capsys.readouterr().err
    ctl.compute_reconcile_plan(N0, CLUSTER, rules_n2_gone, [pod], st2, 2_500, timing, active_units=set())
    assert capsys.readouterr().err == ""
    ctl.compute_reconcile_plan(N0, CLUSTER, rules_n2_gone, [pod], st2, 4_500, timing, active_units=set())
    assert "takeover hold cleared for pod-mesh-app" in capsys.readouterr().err

    # 6. _send_notify_dgram logs OSError instead of silently passing
    sock_path = state_dir / "notify.sock"
    sock_path.write_text("not-a-socket", encoding="utf-8")
    ctl._send_notify_dgram("eligible pod-mesh-app")
    assert "notify dgram send failed" in capsys.readouterr().err


def test_reconcile_cache_skips_redundant_systemd_actions_and_state_saves(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    ctl._ensure_state_dirs()
    pod = _pod("pod-mesh-app", POD_V6)
    rules = _base_hosts([N0, N1, N2]) + _eligible(POD_V6, [N0, N1, N2]) + [
        _pod_rule(POD_V6, N0, ctl.PodWireState.READY),
    ]

    discover_calls = 0
    save_calls = 0
    systemctl_calls: list[list[str]] = []
    now_clock = {"ms": 10_000}

    monkeypatch.setattr(ctl, "mono_ms", lambda: now_clock["ms"])
    monkeypatch.setattr(ctl, "_fetch_bgpd_outputs", lambda *_a, **_kw: ({}, rules))
    monkeypatch.setattr(ctl, "_list_active_mesh_units", lambda: {"pod-mesh-app"})
    monkeypatch.setattr(ctl, "_batch_failed_mesh_units", lambda: set())
    monkeypatch.setattr(ctl, "is_unit_masked_locally", lambda _u: False)
    monkeypatch.setattr(ctl, "is_unit_persistent_masked_locally", lambda _u: False)

    def _spy_discover() -> list[ctl.PodSpec]:
        nonlocal discover_calls
        discover_calls += 1
        return [pod]

    def _spy_save(_st: ctl.ReconcilerState) -> None:
        nonlocal save_calls
        save_calls += 1

    def _spy_run(cmd: list[str], **_kw: Any) -> subprocess.CompletedProcess[str]:
        if cmd and cmd[0] == "/bin/systemctl":
            systemctl_calls.append(cmd)
        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

    monkeypatch.setattr(ctl, "discover_all_mesh_pods", _spy_discover)
    monkeypatch.setattr(ctl, "save_reconciler_state", _spy_save)
    monkeypatch.setattr(ctl.subprocess, "run", _spy_run)

    cache = ctl.ReconcileCache()
    st = ctl.ReconcilerState()

    # Tick 1: populates cache, saves state, executes systemctl --no-block
    ctl.reconcile_once(st, cache=cache)
    assert discover_calls == 1
    assert save_calls == 1
    assert len(systemctl_calls) == 1

    # Tick 2 (+2s, unchanged): skips discover, skips save, skips systemctl
    now_clock["ms"] = 12_000
    ctl.reconcile_once(st, cache=cache)
    assert discover_calls == 1
    assert save_calls == 1
    assert len(systemctl_calls) == 1

    # Tick 3 (+31s, unchanged semantic state): periodic save fires, systemctl still skipped
    now_clock["ms"] = 41_000
    ctl.reconcile_once(st, cache=cache)
    assert discover_calls == 1
    assert save_calls == 2
    assert len(systemctl_calls) == 1

    # Event resets last_systemd_actions -> systemctl fires again
    cache.last_systemd_actions = None
    now_clock["ms"] = 42_000
    ctl.reconcile_once(st, cache=cache)
    assert discover_calls == 1
    assert len(systemctl_calls) == 2

    # Unit dir inotify invalidates static_pods -> discover fires again
    cache.static_pods = None
    now_clock["ms"] = 43_000
    ctl.reconcile_once(st, cache=cache)
    assert discover_calls == 2


def test_bmp_hardening_fd3_pre_withdraw_timeout_fence_flush_and_consume_bool(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    # 1. _open_bmp_listen_socket uses socket.socket(fileno=3), NOT socket.fromfd
    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    ctl._ensure_state_dirs()
    monkeypatch.setenv("LISTEN_FDS", "1")
    monkeypatch.setenv("LISTEN_PID", str(os.getpid()))
    created: list[dict[str, Any]] = []

    class _FakeSock:
        def __init__(self, *args: Any, **kwargs: Any) -> None:
            created.append({"args": args, "kwargs": kwargs})
            self.nonblock = False

        def setblocking(self, flag: bool) -> None:
            self.nonblock = not flag

    monkeypatch.setattr(ctl.socket, "socket", _FakeSock)
    s = ctl._open_bmp_listen_socket("127.0.0.1:1790")
    assert created == [{"args": (), "kwargs": {"fileno": 3}}]
    assert s.nonblock is True
    assert not hasattr(ctl, "consume_bmp_buffer")

    # 2. cmd_pre_withdraw passes timeout=30 and handles TimeoutExpired cleanly
    hook = tmp_path / "hook.sh"
    hook.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    hook.chmod(0o755)
    monkeypatch.setenv("POD_MESH_PRE_WITHDRAW_HOOK", str(hook))
    seen_timeouts: list[Any] = []

    def _timeout_run(cmd: list[str], **kw: Any) -> subprocess.CompletedProcess[str]:
        seen_timeouts.append(kw.get("timeout"))
        raise subprocess.TimeoutExpired(cmd, 30)

    monkeypatch.setattr(ctl.subprocess, "run", _timeout_run)
    ctl.cmd_pre_withdraw("pod-mesh-app")
    assert seen_timeouts == [30]

    # 3. fence_local_pods survives TimeoutExpired/OSError on ip route flush table 196
    monkeypatch.setattr(ctl, "discover_all_mesh_pods", lambda: [])
    monkeypatch.setattr(ctl, "sync_wake_firewall", lambda *_a, **_kw: None)
    monkeypatch.setattr(ctl, "_send_notify_dgram", lambda *_a: None)
    stop_cmds: list[list[str]] = []

    def _flush_err_run(cmd: list[str], **_kw: Any) -> subprocess.CompletedProcess[str]:
        if "flush" in cmd:
            raise subprocess.TimeoutExpired(cmd, 5)
        stop_cmds.append(cmd)
        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

    monkeypatch.setattr(ctl.subprocess, "run", _flush_err_run)
    ctl.fence_local_pods(["*"], 2_000)
    assert any(c[:2] == ["/bin/systemctl", "stop"] for c in stop_cmds)

    # 4. consume_bmp_events returns bool (True on PEER_UP, False on STATISTICS_REPORT)
    buf = bytearray()
    peer_up = struct.pack("!BIB", 3, 6, int(ctl.BmpMessageType.PEER_UP))
    stats = struct.pack("!BIB", 3, 6, int(ctl.BmpMessageType.STATISTICS_REPORT))
    buf.extend(stats)
    assert ctl.consume_bmp_events(buf) is False
    buf.extend(peer_up)
    assert ctl.consume_bmp_events(buf) is True
    assert len(buf) == 0


def test_drain_node_dual_marker_and_reconcile_once_defers_withdraw_after_fence(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    etc_dir, _, state_dir = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    wake_v6 = IPv6Address("2001:db8:30::52")
    _write_lazy_pod_unit(etc_dir, "pod-mesh-dual", wake_v6, wake_vips=f"{wake_v6}/128")
    ctl._ensure_state_dirs()
    (state_dir / "waking" / "pod-mesh-dual").write_text(str(wake_v6), encoding="utf-8")
    (state_dir / "paused" / "pod-mesh-dual").write_text(str(wake_v6), encoding="utf-8")
    (state_dir / "ready" / "pod-mesh-dual").write_text(str(wake_v6), encoding="utf-8")

    drain_events: list[str] = []
    monkeypatch.setattr(
        ctl, "_sync_pod_wake_routes", lambda meta, *, install: drain_events.append(f"routes:{install}:{meta.name}")
    )
    monkeypatch.setattr(ctl, "sync_wake_firewall", lambda pods=None: drain_events.append("fw"))
    monkeypatch.setattr(ctl, "_send_notify_dgram", lambda msg: drain_events.append(f"dgram:{msg}"))
    ctl.cmd_notify("drain-node", "local")

    assert not (state_dir / "waking" / "pod-mesh-dual").exists()
    assert not (state_dir / "paused" / "pod-mesh-dual").exists()
    assert (state_dir / "ready" / "pod-mesh-dual").exists()
    assert drain_events.count("routes:False:pod-mesh-dual") == 1
    assert drain_events.count("fw") == 1
    assert "dgram:drain-node local" in drain_events
    assert not any(e.startswith("dgram:withdraw pod-mesh-dual") for e in drain_events)

    # Case 1: reconcile_once with local_drained=True and quorum lost defers withdraw until after fence_local_pods.
    order: list[str] = []
    pod = ctl.PodSpec(
        name="pod-mesh-dual",
        v6=wake_v6,
        weight=100,
        startup="sleep",
        masked=False,
        wake_vips=(f"{wake_v6}/128",),
    )
    monkeypatch.setattr(ctl, "discover_all_mesh_pods", lambda: [pod])
    monkeypatch.setattr(
        ctl,
        "_fetch_bgpd_outputs",
        lambda _cfg, timeout=5.0, require_unicast=True: (
            "",
            [_host_ready(N0), _pod_rule(wake_v6, N0, ctl.PodWireState.WAKING)],
        ),
    )
    monkeypatch.setattr(ctl, "load_local_veto_kinds", lambda: {})
    monkeypatch.setattr(ctl, "_list_active_mesh_units", lambda: {"pod-mesh-dual"})
    monkeypatch.setattr(ctl, "save_reconciler_state", lambda _st: None)
    monkeypatch.setattr(
        ctl,
        "fence_local_pods",
        lambda units, _budget: order.append(f"fence:{','.join(units)}"),
    )
    monkeypatch.setattr(
        ctl,
        "cmd_notify",
        lambda act, unit_pref, explicit_v6="", *, allow_idle_pause=True: order.append(
            f"notify:{act}:{unit_pref}:idle={allow_idle_pause}"
        ),
    )
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda cmd, **_kw: (
            order.append(f"subproc:{' '.join(cmd)}"),
            subprocess.CompletedProcess(cmd, 0, stdout="", stderr=""),
        )[1],
    )

    st = ctl.ReconcilerState(quorum_active=True, raw_quorum=True, last_confirmed_quorum_ms=ctl.mono_ms())
    ctl.reconcile_once(st)
    assert "fence:*" in order
    assert "notify:withdraw:pod-mesh-dual:idle=False" in order
    assert order.index("fence:*") < order.index("notify:withdraw:pod-mesh-dual:idle=False")

    # Case 2: reconcile_once with local_drained=True, quorum active, and active waking unit stops
    # mesh-elect@.target and leaves withdraw to ExecStopPost.
    order.clear()
    monkeypatch.setattr(
        ctl,
        "_fetch_bgpd_outputs",
        lambda _cfg, timeout=5.0, require_unicast=True: (
            "",
            [
                _host_drained(N0),
                _host_ready(N1),
                _host_ready(N2),
                _pod_rule(wake_v6, N0, ctl.PodWireState.WAKING),
            ],
        ),
    )
    st2 = ctl.ReconcilerState(quorum_active=True, raw_quorum=True, last_confirmed_quorum_ms=ctl.mono_ms())
    ctl.reconcile_once(st2)
    assert any(item.startswith("subproc:/bin/systemctl --no-block stop ") and "mesh-elect@pod-mesh-dual.target" in item.split() for item in order)
    assert not any(item.startswith("notify:withdraw:pod-mesh-dual") for item in order)


def test_cmd_bmp_strips_notify_socket_and_exits_cleanly_on_sigterm(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    import signal as _signal
    import socket
    import threading
    import time as _time

    _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}", "POD_MESH_BMP_LISTEN=127.0.0.1:0"],
    )
    fake_notify = str(tmp_path / "notify.sock")
    monkeypatch.setenv("NOTIFY_SOCKET", fake_notify)
    monkeypatch.setattr(ctl, "_NOTIFY_SOCKET_OVERRIDE", None)

    orig_sigterm = _signal.getsignal(_signal.SIGTERM)
    orig_sigint = _signal.getsignal(_signal.SIGINT)
    seen_env_in_reconcile: list[str | None] = []
    seen_override_in_reconcile: list[str | None] = []
    sd_events: list[str] = []
    closed_resources: list[str] = []

    class _DummyNflog:
        def __init__(self) -> None:
            self._r, self._w = os.pipe()
            os.set_blocking(self._r, False)

        def fileno(self) -> int:
            return self._r

        def close(self) -> None:
            closed_resources.append("nflog")
            os.close(self._r)
            os.close(self._w)

    ino_r, ino_w = os.pipe()
    os.set_blocking(ino_r, False)
    orig_os_close = os.close

    def _track_close(fd: int) -> None:
        if fd == ino_r:
            closed_resources.append("ino_fd")
        orig_os_close(fd)

    monkeypatch.setattr(os, "close", _track_close)
    monkeypatch.setattr(ctl, "cleanup_stale_wake_routes_for_ready_units", lambda: 0)
    monkeypatch.setattr(ctl, "load_reconciler_state", lambda _now: ctl.ReconcilerState())
    monkeypatch.setattr(ctl, "has_local_owned_or_wake", lambda: False)
    monkeypatch.setattr(ctl, "_sd_notify", lambda msg: sd_events.append(msg))
    monkeypatch.setattr(ctl, "_open_nflog_wake_socket", lambda: _DummyNflog())
    monkeypatch.setattr(
        ctl,
        "_open_inotify_watches",
        lambda dirs: (ino_r, [1]) if any("stopped" in str(d) for d in dirs) else None,
    )

    def _fake_reconcile(_state: ctl.ReconcilerState, *, cache: ctl.ReconcileCache | None = None) -> int:
        seen_env_in_reconcile.append(os.environ.get("NOTIFY_SOCKET"))
        seen_override_in_reconcile.append(ctl._NOTIFY_SOCKET_OVERRIDE)
        return 3_000

    monkeypatch.setattr(ctl, "reconcile_once", _fake_reconcile)

    # Also verify a connected client socket is closed in finally.
    listen_holder: list[socket.socket] = []
    real_open = ctl._open_bmp_listen_socket

    def _capture_open(ep: str) -> socket.socket:
        s = real_open(ep)
        listen_holder.append(s)
        return s

    monkeypatch.setattr(ctl, "_open_bmp_listen_socket", _capture_open)

    def _send_sigterm() -> None:
        for _ in range(50):
            if listen_holder:
                break
            _time.sleep(0.01)
        if listen_holder:
            addr = listen_holder[0].getsockname()
            with socket.create_connection(addr, timeout=1.0) as cli:
                _time.sleep(0.03)
                os.kill(os.getpid(), _signal.SIGTERM)
                _time.sleep(0.03)
                del cli

    t = threading.Thread(target=_send_sigterm, daemon=True)
    t0 = _time.monotonic()
    t.start()
    try:
        ctl.cmd_bmp()
    finally:
        t.join(timeout=2.0)
        orig_os_close(ino_w)
    elapsed = _time.monotonic() - t0

    assert elapsed < 1.5
    assert seen_env_in_reconcile == [None]
    assert seen_override_in_reconcile == [fake_notify]
    assert "READY=1" in sd_events
    assert "nflog" in closed_resources
    assert "ino_fd" in closed_resources
    assert os.environ.get("NOTIFY_SOCKET") == fake_notify
    assert ctl._NOTIFY_SOCKET_OVERRIDE is None
    assert _signal.getsignal(_signal.SIGTERM) is orig_sigterm
    assert _signal.getsignal(_signal.SIGINT) is orig_sigint


def test_cmd_health_triggers_non_blocking_stepdown_on_failure_and_startup_grace(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    etc_dir, _, _ = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    _write_lazy_pod_unit(
        etc_dir,
        "pod-mesh-lazy",
        POD_V6,
        wake_vips=f"{POD_V6}/128",
        extra_service=(
            "Environment=POD_MESH_HEALTH_APPS=bgpd\n"
            "Environment=POD_MESH_HEALTH_FAIL_THRESHOLD=2\n"
            "Environment=POD_MESH_HEALTH_STARTUP_GRACE_MS=500\n"
        ),
    )
    ctl._ensure_state_dirs()

    subprocs: list[tuple[list[str], float | None]] = []
    evict_calls: list[tuple[str, str]] = []
    monkeypatch.setattr(ctl, "_is_clean_idle_shutdown", lambda *_a: False)
    monkeypatch.setattr(ctl, "_sd_notify", lambda *_a: None)
    monkeypatch.setattr(ctl, "cmd_notify", lambda *_a, **_kw: None)
    monkeypatch.setattr(ctl, "cmd_evict", lambda u, reason="voluntary": evict_calls.append((u, reason)))
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda cmd, **kw: (
            subprocs.append((list(cmd), kw.get("timeout"))),
            subprocess.CompletedProcess(cmd, 0, stdout="", stderr=""),
        )[1],
    )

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

    # Case 1: consec_failures >= fail_threshold
    probe_results = iter([True, False, False])
    monkeypatch.setattr(ctl, "run_health_probe", lambda *_a, **_kw: next(probe_results))
    ctl.cmd_health("pod-mesh-lazy")
    assert evict_calls == []
    assert subprocs == [
        (["/bin/systemctl", "start", "--no-block", "mesh-stepdown@pod-mesh-lazy.service"], 5)
    ]

    # Case 2: startup_grace_ms timeout before ever becoming ready
    subprocs.clear()
    ticks = iter([1000, 1100, 1600])
    monkeypatch.setattr(ctl, "mono_ms", lambda: next(ticks))
    monkeypatch.setattr(ctl, "run_health_probe", lambda *_a, **_kw: False)
    ctl.cmd_health("pod-mesh-lazy")
    assert evict_calls == []
    assert subprocs == [
        (["/bin/systemctl", "start", "--no-block", "mesh-stepdown@pod-mesh-lazy.service"], 5)
    ]

    # Case 3: helper catches OSError / TimeoutExpired without crashing
    def _raise_timeout(*_a: Any, **_kw: Any) -> Any:
        raise subprocess.TimeoutExpired(cmd=["systemctl"], timeout=5)

    monkeypatch.setattr(ctl.subprocess, "run", _raise_timeout)
    ctl._trigger_health_stepdown("pod-mesh-lazy")


def test_pod_runtime_setup_network_applies_sysctls_before_link_up(tmp_path: Path):
    rt_text = RUNTIME_PATH.read_text()
    start = rt_text.index('setup_network() {')
    end = rt_text.index('# ---- Pod image inspection ----', start)
    func_src = rt_text[start:end]
    nl_tok = chr(10)
    bs_tok = chr(92)
    harness = nl_tok.join([
        '#!/bin/sh',
        'set -eu',
        "nl='",
        "'",
        f'us=$(printf "{bs_tok}037")',
        f'RUN_DIR="{tmp_path}"',
        'priv_net=1',
        f'SPEC_NET_IFS=$(printf "eth0%seth0%sfab0%s34%s%s10.0.0.2/30%s10.0.0.1{bs_tok}neth1%seth1%sfab1%s34%s%s%s" "$us" "$us" "$us" "$us" "$us" "$us" "$us" "$us" "$us" "$us" "$us" "$us")',
        "SPEC_SYSCTL='net.ipv6.conf.default.accept_dad=0",
        'net.ipv6.conf.eth0.accept_dad=0',
        "net.ipv6.conf.eth1.accept_dad=0'",
        f'LOG="{tmp_path}/calls.log"',
        ': > "$LOG"',
        'readlink() { case "$1" in /proc/self/ns/net) echo net:[2] ;; /proc/1/ns/net) echo net:[1] ;; esac; }',
        'create_pod_vlan() { echo "vlan:$1:$2:$3" >> "$LOG"; }',
        'ip() { echo "ip:$*" >> "$LOG"; }',
        'sysctl() { echo "sysctl:$*" >> "$LOG"; }',
        'die() { echo "DIE:$*" >&2; exit 1; }',
        func_src,
        'USER_NS_ACTIVE=0',
        'setup_network',
        'echo ---USERNS--- >> "$LOG"',
        'USER_NS_ACTIVE=1',
        'setup_network',
        f'printf "%s{bs_tok}n" "$STAGE1_NET_SCRIPT" > "{tmp_path}/stage1.sh"',
    ]) + nl_tok
    script = tmp_path / 'harness.sh'
    script.write_text(harness)
    proc = subprocess.run(['/bin/sh', str(script)], capture_output=True, text=True, check=False)
    assert proc.returncode == 0, proc.stderr

    calls = (tmp_path / 'calls.log').read_text().splitlines()
    host_calls = calls[: calls.index('---USERNS---')]
    idx_vlan0 = host_calls.index('vlan:fab0:eth0:34')
    idx_vlan1 = host_calls.index('vlan:fab1:eth1:34')
    idx_sc_def = host_calls.index('sysctl:-q -w net.ipv6.conf.default.accept_dad=0')
    idx_sc_e0 = host_calls.index('sysctl:-q -w net.ipv6.conf.eth0.accept_dad=0')
    idx_sc_e1 = host_calls.index('sysctl:-q -w net.ipv6.conf.eth1.accept_dad=0')
    idx_up0 = host_calls.index('ip:link set dev eth0 up')
    idx_up1 = host_calls.index('ip:link set dev eth1 up')
    assert max(idx_vlan0, idx_vlan1) < min(idx_sc_def, idx_sc_e0, idx_sc_e1)
    assert max(idx_sc_def, idx_sc_e0, idx_sc_e1) < min(idx_up0, idx_up1)

    stage1 = (tmp_path / 'stage1.sh').read_text()
    s1_wait0 = stage1.index('/sys/class/net/eth0')
    s1_wait1 = stage1.index('/sys/class/net/eth1')
    s1_sc_def = stage1.index("/usr/sbin/sysctl -q -w 'net.ipv6.conf.default.accept_dad=0'")
    s1_sc_e0 = stage1.index("/usr/sbin/sysctl -q -w 'net.ipv6.conf.eth0.accept_dad=0'")
    s1_sc_e1 = stage1.index("/usr/sbin/sysctl -q -w 'net.ipv6.conf.eth1.accept_dad=0'")
    s1_up0 = stage1.index('/bin/ip link set dev eth0 up')
    s1_up1 = stage1.index('/bin/ip link set dev eth1 up')
    assert max(s1_wait0, s1_wait1) < min(s1_sc_def, s1_sc_e0, s1_sc_e1)
    assert max(s1_sc_def, s1_sc_e0, s1_sc_e1) < min(s1_up0, s1_up1)


def test_open_nflog_wake_socket_immediate_flush(monkeypatch) -> None:
    """Verify NFLOG wake socket disables batching (TIMEOUT=0, QTHRESH=1)."""
    import socket as _socket
    import struct as _struct

    sent_msgs: list[bytes] = []
    sock_opts: list[tuple[int, int, int]] = []
    blocking_calls: list[bool] = []

    class _FakeNflogSocket:
        def settimeout(self, _val: float) -> None:
            pass

        def bind(self, _addr: object) -> None:
            pass

        def sendall(self, data: bytes) -> None:
            sent_msgs.append(data)

        def recv(self, _n: int) -> bytes:
            return _struct.pack("=IHHIIi", 20, 2, 0, 1, 0, 0)  # NLMSG_ERROR err=0

        def setsockopt(self, level: int, optname: int, value: int) -> None:
            sock_opts.append((level, optname, value))

        def setblocking(self, flag: bool) -> None:
            blocking_calls.append(flag)

        def close(self) -> None:
            pass

    monkeypatch.setattr(_socket, "socket", lambda *_a, **_kw: _FakeNflogSocket())
    sock = ctl._open_nflog_wake_socket(133)
    assert sock is not None
    assert len(sent_msgs) == 1
    msg = sent_msgs[0]
    nlmsg_len, nlmsg_type, nlmsg_flags, _seq, _pid = _struct.unpack_from("=IHHII", msg, 0)
    assert nlmsg_len == len(msg)
    assert nlmsg_type == ((4 << 8) | 1)  # NFNL_SUBSYS_ULOG | NFULNL_MSG_CONFIG
    assert nlmsg_flags == 0x05  # NLM_F_REQUEST | NLM_F_ACK
    _fam, _ver, res_id = _struct.unpack_from("=BBH", msg, 16)
    assert _socket.ntohs(res_id) == 133

    attrs: dict[int, bytes] = {}
    off = 20
    while off + 4 <= len(msg):
        nla_len, nla_type = _struct.unpack_from("=HH", msg, off)
        assert nla_len >= 4 and off + nla_len <= len(msg)
        attrs[nla_type & 0x3FFF] = msg[off + 4 : off + nla_len]
        off += (nla_len + 3) & ~3

    assert attrs[1] == _struct.pack("=B", 1)  # NFULA_CFG_CMD = BIND
    assert attrs[2] == _struct.pack("!IBB", 0, 1, 0)  # NFULA_CFG_MODE = META
    assert attrs[4] == _struct.pack("!I", 0)  # NFULA_CFG_TIMEOUT = 0 (big-endian u32)
    assert attrs[5] == _struct.pack("!I", 1)  # NFULA_CFG_QTHRESH = 1 (big-endian u32)
    assert sock_opts == [(270, 5, 1)]
    assert blocking_calls == [False]


def test_build_ipv6_rs_packet_rfc4861() -> None:
    import struct as _struct

    mac = bytes.fromhex('a81e8461d33f')
    pkt = ctl._build_ipv6_rs_packet(mac)
    assert len(pkt) == 16
    rs_type, rs_code, csum, reserved = _struct.unpack_from('!BBHI', pkt, 0)
    assert (rs_type, rs_code, csum, reserved) == (133, 0, 0, 0)
    assert pkt[8:10] == bytes([1, 1])  # SLLA option type=1, len=1 (8 bytes)
    assert pkt[10:16] == mac
    with pytest.raises(ValueError):
        ctl._build_ipv6_rs_packet(bytes(5))


def test_nudge_pod_ipv6_rs_refuses_host_netns(monkeypatch: pytest.MonkeyPatch) -> None:
    fork_called = False

    def _fail_fork() -> int:
        nonlocal fork_called
        fork_called = True
        return 0

    monkeypatch.setattr(ctl.os, 'fork', _fail_fork)
    monkeypatch.setattr(ctl.os, 'readlink', lambda path: 'net:[100]')
    monkeypatch.setattr(
        ctl.subprocess,
        'run',
        lambda *_a, **_kw: subprocess.CompletedProcess([], 0, stdout='4242\n', stderr=''),
    )
    assert ctl._resolve_pod_netns_path('pod-mesh-spass') is None
    assert ctl._nudge_pod_ipv6_rs('pod-mesh-spass') == 0
    assert fork_called is False

    # Even if _resolve_pod_netns_path is bypassed, _nudge_pod_ipv6_rs double-checks host_ns
    monkeypatch.setattr(ctl, '_resolve_pod_netns_path', lambda _u: '/proc/4242/ns/net')
    assert ctl._nudge_pod_ipv6_rs('pod-mesh-spass') == 0
    assert fork_called is False


def test_send_ipv6_rs_in_current_netns_filters_interfaces(monkeypatch: pytest.MonkeyPatch) -> None:
    import socket as _socket
    import struct as _struct

    if_info = {
        'eth0': (0x1043, 1, bytes.fromhex('a81e8461d33f')),
        'eth1': (0x1043, 1, bytes.fromhex('a81e8461d340')),
        'eth2': (0x1002, 1, bytes.fromhex('a81e8461d341')),  # DOWN
        'nat64': (0x10D1, 65534, bytes(6)),  # TUN ARPHRD_NONE
        'ip_vti0': (0x0080, 768, bytes(6)),  # VTI
    }
    sock_opts: list[tuple[int, int, object]] = []
    sent: list[tuple[bytes, object]] = []

    class _FakeSock:
        def __init__(self, family: int, stype: int, proto: int = 0) -> None:
            self.family = family

        def fileno(self) -> int:
            return 99

        def setsockopt(self, level: int, optname: int, value: object) -> None:
            sock_opts.append((level, optname, value))

        def sendto(self, data: bytes, addr: object) -> int:
            sent.append((data, addr))
            return len(data)

        def close(self) -> None:
            pass

    def _fake_ioctl(_fd: int, req: int, buf: bytes) -> bytes:
        name = buf[:16].split(bytes([0]), 1)[0].decode('ascii')
        flags, fam, mac = if_info[name]
        if req == ctl._SIOCGIFFLAGS:
            return buf[:16] + _struct.pack('=H', flags) + bytes(14)
        assert req == ctl._SIOCGIFHWADDR
        return buf[:16] + _struct.pack('=H6s', fam, mac) + bytes(8)

    monkeypatch.setattr(_socket, 'socket', _FakeSock)
    monkeypatch.setattr(
        _socket,
        'if_nameindex',
        lambda: [(1, 'lo'), (2, 'ip_vti0'), (3, 'eth0'), (4, 'eth1'), (5, 'eth2'), (6, 'nat64')],
    )
    monkeypatch.setattr(ctl.fcntl, 'ioctl', _fake_ioctl)

    count = ctl._send_ipv6_rs_in_current_netns()
    assert count == 2
    assert sock_opts[0] == (_socket.IPPROTO_IPV6, ctl._IPV6_MULTICAST_HOPS, 255)
    assert sock_opts[1] == (_socket.IPPROTO_IPV6, ctl._IPV6_MULTICAST_IF, _struct.pack('I', 3))
    assert sock_opts[2] == (_socket.IPPROTO_IPV6, ctl._IPV6_MULTICAST_IF, _struct.pack('I', 4))
    assert sent[0][1] == ('ff02::2', 0, 0, 3)
    assert sent[1][1] == ('ff02::2', 0, 0, 4)
    assert sent[0][0] == ctl._build_ipv6_rs_packet(bytes.fromhex('a81e8461d33f'))
    assert sent[1][0] == ctl._build_ipv6_rs_packet(bytes.fromhex('a81e8461d340'))


def test_cmd_health_boot_rs_nudge_before_poll1_with_350ms_and_1500ms_retries(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    etc_dir, _, _ = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f'POD_MESH_SELF_V6={N0}', f'POD_MESH_NODES={N0},{N1},{N2}'],
    )
    _write_lazy_pod_unit(
        etc_dir,
        'pod-mesh-spass',
        POD_V6,
        wake_vips=f'{POD_V6}/128',
        extra_service='Environment=POD_MESH_HEALTH_APPS=bgpd\nEnvironment=POD_MESH_HEALTH_BGP_AFI=ipv6',
    )
    ctl._ensure_state_dirs()
    monkeypatch.setattr(ctl, '_sd_notify', lambda _p: None)
    monkeypatch.setattr(ctl, 'cmd_notify', lambda *_a, **_kw: None)
    monkeypatch.setattr(ctl, '_is_clean_idle_shutdown', lambda *_a: False)
    monkeypatch.setattr(ctl, '_trigger_health_stepdown', lambda *_a: None)

    # started_ms=0
    # iter 1: pre=0 (nudge returns 0 -> no iface), probe=False, post=10
    # iter 2: pre=100 (nudge returns 2 -> rs_nudges=1, last=100), probe=False, post=110
    # iter 3: pre=350 (elapsed 250 < 350 -> skip), probe=False, post=360
    # iter 4: pre=450 (elapsed 350 >= 350 -> retry1, rs_nudges=2, last=450), probe=False, post=460
    # iter 5: pre=1800 (elapsed 1350 < 1500 -> skip), probe=False, post=1810
    # iter 6: pre=1950 (elapsed 1500 >= 1500 -> retry2, rs_nudges=3, last=1950), probe=False, post=1960
    # iter 7: rs_nudges==3 (capped -> skip), probe=True (has_ever_been_ready=True)
    # iter 8: has_ever_been_ready==True, probe=False (zero further nudges)
    clock_vals = iter([0, 0, 10, 100, 110, 350, 360, 450, 460, 1800, 1810, 1950, 1960, 4000])
    monkeypatch.setattr(ctl, 'mono_ms', lambda: next(clock_vals))

    events: list[tuple[str, str]] = []
    results = iter([False, False, False, False, False, False, True, False])

    def _fake_probe(*_a: object, **_kw: object) -> bool:
        val = next(results)
        events.append(('probe', str(val)))
        return val

    monkeypatch.setattr(ctl, 'run_health_probe', _fake_probe)

    nudge_returns = iter([0, 2, 2, 2])

    def _fake_nudge(unit_name: str) -> int:
        rc = next(nudge_returns)
        events.append(('nudge', f'{unit_name}:{rc}'))
        return rc

    monkeypatch.setattr(ctl, '_nudge_pod_ipv6_rs', _fake_nudge)

    class _SeqEvent:
        def __init__(self) -> None:
            self._set = False
            self._n = 0

        def is_set(self) -> bool:
            return self._set

        def set(self) -> None:
            self._set = True

        def wait(self, timeout: float | None = None) -> bool:
            self._n += 1
            if self._n >= 8:
                self._set = True
            return self._set

    monkeypatch.setattr(ctl.threading, 'Event', _SeqEvent)

    ctl.cmd_health('pod-mesh-spass')
    assert events == [
        ('nudge', 'pod-mesh-spass:0'),
        ('probe', 'False'),
        ('nudge', 'pod-mesh-spass:2'),
        ('probe', 'False'),
        ('probe', 'False'),
        ('nudge', 'pod-mesh-spass:2'),
        ('probe', 'False'),
        ('probe', 'False'),
        ('nudge', 'pod-mesh-spass:2'),
        ('probe', 'False'),
        ('probe', 'True'),
        ('probe', 'False'),
    ]


def _extract_pod_runtime_net_parser() -> str:
    rt_text = RUNTIME_PATH.read_text()
    start = rt_text.index('        --net=*)')
    end = rt_text.index('        --publish=*)', start)
    return rt_text[start:end]


def _extract_pod_runtime_func(name: str, next_marker: str) -> str:
    rt_text = RUNTIME_PATH.read_text()
    start = rt_text.index(f'{name}() {{')
    end = rt_text.index(next_marker, start)
    return rt_text[start:end]


@pytest.mark.parametrize(
    ('raw_opt', 'expected_suffix'),
    [
        (',mvrp=on', ' mvrp=on'),
        (',mvrp=yes', ' mvrp=on'),
        (',mvrp=true', ' mvrp=on'),
        (',mvrp=1', ' mvrp=on'),
        (',mvrp=TRUE', ' mvrp=on'),
        (',mvrp=off', ' mvrp=off'),
        (',mvrp=no', ' mvrp=off'),
        (',mvrp=false', ' mvrp=off'),
        (',mvrp=0', ' mvrp=off'),
        (',mvrp=No', ' mvrp=off'),
        ('', ''),
    ],
)
def test_pod_runtime_vlan_mvrp_stage_only_normalization(
    tmp_path: Path, raw_opt: str, expected_suffix: str
) -> None:
    parser_branch = _extract_pod_runtime_net_parser()
    setup_fn = _extract_pod_runtime_func('setup_network', '# ---- Pod image inspection ----')
    tok = f'--net=eth0:ifname=eth0,master=fab0,kind=vlan,vlan_id=34{raw_opt}'
    script = tmp_path / 'mvrp_stage.sh'
    nl_tok = chr(10)
    bs_tok = chr(92)
    lines = [
        '#!/bin/sh',
        'set -eu',
        "nl='",
        "'",
        f'us=$(printf "{bs_tok}037")',
        f'RUN_DIR="{tmp_path}"',
        'POD_RUNTIME_STAGE_ONLY=1',
        'USER_NS_ACTIVE=0',
        'priv_net=0',
        'SPEC_NET_IFS=""',
        'SPEC_SYSCTL=""',
        'die() { echo "DIE:$*" >&2; exit 1; }',
        f'tok="{tok}"',
        'case "$tok" in',
        parser_branch.rstrip(nl_tok),
        'esac',
        setup_fn,
        'setup_network',
    ]
    script.write_text(nl_tok.join(lines) + nl_tok)
    proc = subprocess.run(['/bin/sh', str(script)], capture_output=True, text=True, check=False)
    assert proc.returncode == 0, proc.stderr
    log = (tmp_path / 'stage-only-net.log').read_text().splitlines()
    assert log == [f'if eth0 ifname=eth0 kind=vlan master=fab0 vlan_id=34 peer= addr= gw={expected_suffix}']


def test_pod_runtime_vlan_mvrp_rejects_invalid_value(tmp_path: Path) -> None:
    parser_branch = _extract_pod_runtime_net_parser()
    tok = '--net=eth0:ifname=eth0,master=fab0,kind=vlan,vlan_id=34,mvrp=bogus'
    script = tmp_path / 'mvrp_bad.sh'
    nl_tok = chr(10)
    bs_tok = chr(92)
    lines = [
        '#!/bin/sh',
        'set -eu',
        "nl='",
        "'",
        f'us=$(printf "{bs_tok}037")',
        'priv_net=0',
        'SPEC_NET_IFS=""',
        'die() { echo "DIE:$*" >&2; exit 1; }',
        f'tok="{tok}"',
        'case "$tok" in',
        parser_branch.rstrip(nl_tok),
        'esac',
    ]
    script.write_text(nl_tok.join(lines) + nl_tok)
    proc = subprocess.run(['/bin/sh', str(script)], capture_output=True, text=True, check=False)
    assert proc.returncode != 0
    assert (
        "DIE:pod-runtime: invalid mvrp 'bogus' in "
        f"'{tok}' (expected on/off/yes/no/true/false/1/0)"
    ) in proc.stderr


def test_pod_runtime_create_pod_vlan_passes_mvrp_and_retries(tmp_path: Path) -> None:
    create_fn = _extract_pod_runtime_func('create_pod_vlan', 'setup_network() {')
    call_log = tmp_path / 'nsenter.log'
    count_file = tmp_path / 'attempt.count'
    script = tmp_path / 'create_vlan.sh'
    nl_tok = chr(10)
    lines = [
        '#!/bin/sh',
        'set -eu',
        f'RUN_DIR="{tmp_path}"',
        f'LOG="{call_log}"',
        f'CNT="{count_file}"',
        ': > "$LOG"',
        'echo 0 > "$CNT"',
        'cleanup_pod_vlans() { echo "cleanup" >> "$LOG"; }',
        'sleep() { :; }',
        'nsenter() {',
        '    echo "$*" >> "$LOG"',
        '    n=$(cat "$CNT")',
        '    n=$((n + 1))',
        '    echo "$n" > "$CNT"',
        '    if [ "$n" -eq 1 ]; then echo "transient" >&2; return 1; fi',
        '    return 0',
        '}',
        create_fn,
        'create_pod_vlan fab0 eth0 34 on',
        'create_pod_vlan fab1 eth1 34 ""',
    ]
    script.write_text(nl_tok.join(lines) + nl_tok)
    proc = subprocess.run(['/bin/sh', str(script)], capture_output=True, text=True, check=False)
    assert proc.returncode == 0, proc.stderr
    log_lines = call_log.read_text().splitlines()
    assert len(log_lines) == 3
    pid = log_lines[0].split()[7]
    assert pid.isdigit()
    assert log_lines == [
        f'--net=/proc/1/ns/net ip link add link fab0 netns {pid} name eth0 type vlan id 34 mvrp on',
        f'--net=/proc/1/ns/net ip link add link fab0 netns {pid} name eth0 type vlan id 34 mvrp on',
        f'--net=/proc/1/ns/net ip link add link fab1 netns {pid} name eth1 type vlan id 34',
    ]


# ---------------------------------------------------------------------------
# v0.5.1 tests: unplaceable logging/status, stop-pod/start-pod rename,
# RefuseManualStart/Stop drop-in, native lifecycle CLIs, evict warning
# ---------------------------------------------------------------------------


def test_v051_unplaceable_logging_dedup_clear_and_status(
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
):
    logs: list[str] = []
    monkeypatch.setattr(ctl, "_log", logs.append)

    pod = _pod(name="pod-mesh-big", v6=POD_V6, req_mem_16m=256, req_cpu_pct=50)
    rules = [
        _host_ready(N0, mem=128, cpu=100),  # insufficient mem (2048M < 4096M)
        _host_drained(N1),
        _host_ready(N2, mem=512, cpu=100),
        _pod_rule(POD_V6, N0, ctl.PodWireState.ELIGIBLE),
        _pod_rule(POD_V6, N1, ctl.PodWireState.ELIGIBLE),
        _pod_rule(POD_V6, N2, ctl.PodWireState.ELIGIBLE),
        _pod_rule(POD_V6, N2, ctl.PodWireState.VETOED),
    ]
    st = ctl.ReconcilerState()
    t = ctl.TimingConfig()
    ctl.compute_reconcile_plan(
        N0, [N0, N1, N2], rules, [pod], st, 1_000, t, active_units=set()
    )
    unp = [m for m in logs if "unplaceable" in m]
    assert len(unp) == 1
    assert "pod-mesh-big unplaceable:" in unp[0]
    assert f"{N0} insufficient mem (rem 2048M < req 4096M)" in unp[0]
    assert f"{N1} drained" in unp[0]
    assert f"{N2} vetoed" in unp[0]
    sig1 = ctl._state_semantic_sig(st)
    # Deduplicated on repeated identical tick
    ctl.compute_reconcile_plan(
        N0, [N0, N1, N2], rules, [pod], st, 2_000, t, active_units=set()
    )
    assert len([m for m in logs if "unplaceable" in m]) == 1
    assert ctl._state_semantic_sig(st) == sig1

    # marshal_cluster_status surfaces unplaceable_reason
    rep = ctl.marshal_cluster_status(N0, [N0, N1, N2], rules, pod_specs=[pod])
    assert rep["pods"][0]["phase"] == "unowned"
    assert "unplaceable_reason" in rep["pods"][0]
    assert f"{N1} drained" in rep["pods"][0]["unplaceable_reason"]

    # cmd_status prints Unplaceable: line below table
    monkeypatch.setattr(ctl, "load_mesh_config", lambda: {"self_v6": str(N0), "cluster_nodes": [str(N0), str(N1), str(N2)]})
    monkeypatch.setattr(ctl, "_fetch_bgpd_outputs", lambda _cfg, **_kw: ("", rules))
    monkeypatch.setattr(ctl, "discover_all_mesh_pods", lambda: [pod])
    monkeypatch.setattr(ctl, "_read_local_waking_v6s", lambda: frozenset())
    ctl.cmd_status(as_json=False)
    out = capsys.readouterr().out
    assert f"Unplaceable: pod-mesh-big: {rep['pods'][0]['unplaceable_reason']}" in out

    # Cleared when pod becomes placeable
    rules_ok = [
        _host_ready(N0, mem=512, cpu=100),
        _host_ready(N1, mem=512, cpu=100),
        _pod_rule(POD_V6, N0, ctl.PodWireState.ELIGIBLE),
    ]
    ctl.compute_reconcile_plan(
        N0, [N0, N1, N2], rules_ok, [pod], st, 3_000, t, active_units=set()
    )
    assert "pod-mesh-big" not in st.last_unplaceable_reason


def test_v051_stop_pod_start_pod_aliases_and_wire_map(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    assert ctl._NOTIFY_POD_ACTIONS["stop-pod"] == (False, ctl.PodWireState.STOPPED)
    assert ctl._NOTIFY_POD_ACTIONS["start-pod"] == (True, ctl.PodWireState.STOPPED)
    assert ctl._NOTIFY_POD_ACTIONS["stop-cluster"] == (False, ctl.PodWireState.STOPPED)
    assert ctl._NOTIFY_POD_ACTIONS["start-cluster"] == (True, ctl.PodWireState.STOPPED)

    state_dir = tmp_path / "state"
    monkeypatch.setattr(ctl, "STATE_DIR", state_dir)
    monkeypatch.setattr(ctl, "_resolve_unit_v6", lambda _u, _e="": str(POD_V6))
    sent: list[str] = []
    monkeypatch.setattr(ctl, "_send_notify_dgram", sent.append)

    ctl.cmd_notify("stop-pod", "pod-mesh-a0")
    assert (state_dir / "stopped" / "pod-mesh-a0").is_file()
    ctl.cmd_notify("start-pod", "pod-mesh-a0")
    assert not (state_dir / "stopped" / "pod-mesh-a0").exists()
    ctl.cmd_notify("stop-cluster", "pod-mesh-a0")
    ctl.cmd_notify("start-cluster", "pod-mesh-a0")
    assert sent == [
        f"stop-pod pod-mesh-a0 {POD_V6}",
        f"start-pod pod-mesh-a0 {POD_V6}",
        f"stop-pod pod-mesh-a0 {POD_V6}",
        f"start-pod pod-mesh-a0 {POD_V6}",
    ]


def test_v051_bootstrap_refuse_manual_dropin_and_evict_is_active_fallback(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    etc_dir, run_dir, _state_dir = _setup_mesh_env(
        tmp_path, monkeypatch, [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"]
    )
    monkeypatch.setattr(ctl, "RUN_UNITS_DIR", run_dir)
    monkeypatch.setattr(ctl, "sync_mesh_firewall", lambda _cfg: None)
    monkeypatch.setattr(ctl, "sync_wake_firewall", lambda *_a, **_kw: None)
    monkeypatch.setattr(ctl, "_fetch_bgpd_outputs", lambda *_a, **_kw: ("", []))
    monkeypatch.setattr(ctl.subprocess, "run", lambda cmd, **_kw: subprocess.CompletedProcess(cmd, 0, "", ""))
    ctl.cmd_bootstrap()
    dropin = (run_dir / "pod-mesh-.service.d" / "10-mesh.conf").read_text(encoding="utf-8")
    assert "RefuseManualStart=yes" in dropin
    assert "RefuseManualStop=yes" in dropin

    _write_lazy_pod_unit(etc_dir, "pod-mesh-stubborn", POD_V6)
    monkeypatch.setattr(ctl, "_send_notify_dgram", lambda _m: None)
    monkeypatch.setattr(ctl, "_sync_pod_wake_routes", lambda *_a, **_kw: None)
    calls: list[list[str]] = []

    def _fake_run(cmd, **_kw):
        calls.append(list(cmd))
        return subprocess.CompletedProcess(cmd, 0, "", "")

    monkeypatch.setattr(ctl.subprocess, "run", _fake_run)
    ctl.cmd_evict("pod-mesh-stubborn", reason="voluntary")
    assert ["/bin/systemctl", "stop", "mesh-elect@pod-mesh-stubborn.target"] in calls
    assert ["/bin/systemctl", "is-active", "--quiet", "pod-mesh-stubborn.service"] in calls
    assert ["/bin/systemctl", "kill", "--signal=SIGKILL", "--kill-who=all", "pod-mesh-stubborn.service"] in calls
    assert all(
        "pod-mesh-stubborn.service" not in c
        for c in calls
        if c[:2] == ["/bin/systemctl", "stop"]
    )


def test_v051_evict_warns_when_no_capable_peer(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    etc_dir, _, _ = _setup_mesh_env(
        tmp_path, monkeypatch, [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1}"]
    )
    _write_lazy_pod_unit(etc_dir, "pod-mesh-solo", POD_V6)
    rules = [
        _host_ready(N0, mem=512, cpu=100),
        _host_drained(N1),
        _pod_rule(POD_V6, N0, ctl.PodWireState.ELIGIBLE),
        _pod_rule(POD_V6, N1, ctl.PodWireState.ELIGIBLE),
    ]
    logs: list[str] = []
    monkeypatch.setattr(ctl, "_log", logs.append)
    monkeypatch.setattr(ctl, "_fetch_bgpd_outputs", lambda *_a, **_kw: ("", rules))
    monkeypatch.setattr(ctl, "_send_notify_dgram", lambda _m: None)
    monkeypatch.setattr(ctl, "_sync_pod_wake_routes", lambda *_a, **_kw: None)
    monkeypatch.setattr(ctl, "sync_wake_firewall", lambda *_a, **_kw: None)
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda cmd, **_kw: subprocess.CompletedProcess(
            cmd, 3 if (len(cmd) >= 2 and cmd[1] == "is-active") else 0, "", ""
        ),
    )
    ctl.cmd_evict("pod-mesh-solo", reason="voluntary")
    assert any("WARNING: voluntary evict of pod-mesh-solo" in m for m in logs)


def test_v051_lifecycle_stop_start_restart_drain_undrain(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    etc_dir, _, _ = _setup_mesh_env(
        tmp_path, monkeypatch, [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1}"]
    )
    _write_lazy_pod_unit(etc_dir, "pod-mesh-app", POD_V6)
    calls: list[tuple] = []
    monkeypatch.setattr(
        ctl,
        "cmd_notify",
        lambda action, unit, v6="", **_kw: calls.append(("notify", action, unit, v6)),
    )
    monkeypatch.setattr(
        ctl,
        "cmd_evict",
        lambda unit, reason="voluntary": calls.append(("evict", unit, reason)),
    )
    monkeypatch.setattr(ctl, "_fetch_bgpd_outputs", lambda *_a, **_kw: ("", []))
    ctl.cmd_stop_pod("pod-mesh-app", wait=True, timeout_sec=1.0)
    assert calls[-1] == ("notify", "stop-pod", "pod-mesh-app", str(POD_V6))

    ready_n0 = [_host_ready(N0, mem=512, cpu=100), _pod_rule(POD_V6, N0, ctl.PodWireState.READY)]
    ready_n1 = [_host_ready(N1, mem=512, cpu=100), _pod_rule(POD_V6, N1, ctl.PodWireState.READY)]
    monkeypatch.setattr(ctl, "_fetch_bgpd_outputs", lambda *_a, **_kw: ("", ready_n0))
    ctl.cmd_start_pod("pod-mesh-app", wait=True, timeout_sec=1.0)
    assert calls[-1] == ("notify", "start-pod", "pod-mesh-app", str(POD_V6))

    monkeypatch.setattr(ctl, "_fetch_bgpd_outputs", lambda *_a, **_kw: ("", []))
    ctl.cmd_drain_host(wait=True, timeout_sec=1.0)
    assert calls[-1][0:3] == ("notify", "drain-node", "host")
    ctl.cmd_undrain_host()
    assert calls[-1][0:3] == ("notify", "undrain-node", "host")

    calls.clear()
    seq = iter([
        [
            _host_ready(N0, mem=512, cpu=100),
            _host_ready(N1, mem=512, cpu=100),
            _pod_rule(POD_V6, N0, ctl.PodWireState.ELIGIBLE),
            _pod_rule(POD_V6, N1, ctl.PodWireState.ELIGIBLE),
            _pod_rule(POD_V6, N0, ctl.PodWireState.READY),
        ],
        ready_n1,
    ])
    monkeypatch.setattr(ctl, "_fetch_bgpd_outputs", lambda *_a, **_kw: ("", next(seq)))
    ctl.cmd_restart_pod("pod-mesh-app", in_place=False, timeout_sec=2.0)
    assert calls == [("evict", "pod-mesh-app", "voluntary")]

    calls.clear()
    seq2 = iter([ready_n0, [], ready_n0])
    monkeypatch.setattr(ctl, "_fetch_bgpd_outputs", lambda *_a, **_kw: ("", next(seq2)))
    ctl.cmd_restart_pod("pod-mesh-app", in_place=True, timeout_sec=2.0)
    assert [(c[0], c[1]) for c in calls] == [("notify", "stop-pod"), ("notify", "start-pod")]

    monkeypatch.setattr(ctl, "_fetch_bgpd_outputs", lambda *_a, **_kw: ("", ready_n0))
    with pytest.raises(SystemExit):
        ctl.cmd_stop_pod("pod-mesh-app", wait=True, timeout_sec=0.05)


# ---------------------------------------------------------------------------
# v0.5.2 tests: host-side OWNED_PAUSED MVRP pre-declaration
# ---------------------------------------------------------------------------

def test_v052_parse_unit_file_mvrp_vlans(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    etc_dir, _, _ = _setup_mesh_env(
        tmp_path, monkeypatch, [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1}"]
    )
    unit_file = etc_dir / "pod-mesh-spass.service"
    unit_file.write_text(
        "\n".join([
            "[Service]",
            f"Environment=POD_MESH_V6={POD_V6}",
            "Environment=POD_MESH_STARTUP=sleep",
            "ExecStart=/usr/lib/systemd/pod-runtime run \\",
            "  --net=eth1:ifname=eth1,master=fab1,kind=vlan,vlan_id=34,mvrp=on \\",
            "  --net=eth0:ifname=eth0,master=fab0,kind=vlan,vlan_id=34,mvrp=YES \\",
            "  --net=eth2:ifname=eth2,master=fab0,vlan_id=35,mvrp=True \\",
            "  --net=eth3:ifname=eth3,master=fab1,kind=vlan,vlan_id=36,mvrp=1 \\",
            "  --net=eth4:ifname=eth4,master=fab0,kind=vlan,vlan_id=34,mvrp=on \\",
            "  --net=eth5:ifname=eth5,master=fab0,kind=vlan,vlan_id=37,mvrp=off \\",
            "  --net=eth6:ifname=eth6,master=fab0,kind=vlan,vlan_id=38,mvrp=no \\",
            "  --net=eth7:ifname=eth7,master=fab0,kind=vlan,vlan_id=39,mvrp=false \\",
            "  --net=eth8:ifname=eth8,master=fab0,kind=vlan,vlan_id=40,mvrp=0 \\",
            "  --net=eth9:ifname=eth9,master=fab0,kind=vlan,vlan_id=41 \\",
            "  --net=eth10:ifname=eth10,master=fab0,kind=veth,vlan_id=42,mvrp=on \\",
            "  --net=eth11:ifname=eth11,kind=vlan,vlan_id=43,mvrp=on \\",
            "  --net=eth12:ifname=eth12,master=fab0,kind=vlan,vlan_id=0,mvrp=on \\",
            "  --net=eth13:ifname=eth13,master=fab0,kind=vlan,vlan_id=4095,mvrp=on \\",
            "  --net=eth14:ifname=eth14,master=fab0,kind=vlan,vlan_id=abc,mvrp=on \\",
            "  --net=eth15:ifname=eth15,master=fab0,kind=vlan,vlan_id=-1,mvrp=on \\",
            "  --net=private \\",
            "  --net=host \\",
            "  app-img",
            "",
        ]),
        encoding="utf-8",
    )
    meta = ctl.parse_unit_file_metadata("pod-mesh-spass", check_failed=False)
    assert meta is not None
    assert meta.mvrp_vlans == (
        ("fab0", 34),
        ("fab0", 35),
        ("fab1", 34),
        ("fab1", 36),
    )

    # Drop-in empty ExecStart= clears previous lines.
    dropin_dir = etc_dir / "pod-mesh-spass.service.d"
    dropin_dir.mkdir()
    (dropin_dir / "99-override.conf").write_text(
        "[Service]\nExecStart=\nExecStart=/usr/lib/systemd/pod-runtime run --net=eth0:ifname=eth0,master=fab1,kind=vlan,vlan_id=99,mvrp=on app-img\n",
        encoding="utf-8",
    )
    meta2 = ctl.parse_unit_file_metadata("pod-mesh-spass", check_failed=False)
    assert meta2 is not None
    assert meta2.mvrp_vlans == (("fab1", 99),)


def test_v052_build_and_send_mvrp_frame_wire_compat(monkeypatch: pytest.MonkeyPatch):
    src_mac = bytes.fromhex("a0369f112233")

    join_frame = ctl.build_mvrp_frame(src_mac, 34, ctl.MVRP_EVENT_JOIN_IN)
    assert len(join_frame) == 60
    assert join_frame[0:6] == bytes.fromhex("0180c2000021")
    assert join_frame[6:12] == src_mac
    assert join_frame[12:14] == bytes.fromhex("88f5")
    assert join_frame[14:26] == bytes.fromhex("000102000100222400000000")
    assert join_frame[26:] == b"\x00" * 34

    leave_frame = ctl.build_mvrp_frame(src_mac, 3999, ctl.MVRP_EVENT_LEAVE)
    assert len(leave_frame) == 60
    assert leave_frame[14:26] == bytes.fromhex("00010200010f9fb400000000")
    assert leave_frame[26:] == b"\x00" * 34

    # Validate exact wire decode semantics matching lypy-switchd/src/mvrp.rs.
    for frame, expected_vid, expected_ev in ((join_frame, 34, 1), (leave_frame, 3999, 5)):
        assert frame[14] == 0x00  # protocol version
        assert frame[15] == 0x01 and frame[16] == 0x02  # VID attr type=1, len=2
        vec_hdr = int.from_bytes(frame[17:19], "big")
        assert (vec_hdr >> 13) == 0 and (vec_hdr & 0x1FFF) == 1
        assert int.from_bytes(frame[19:21], "big") == expected_vid
        packed = frame[21]
        assert packed // 36 == expected_ev
        assert (packed % 36) // 6 == 0
        assert (packed % 6) == 0
        assert frame[22:24] == b"\x00\x00"  # vector endmark
        assert frame[24:26] == b"\x00\x00"  # message endmark

    with pytest.raises(ValueError):
        ctl.build_mvrp_frame(b"\x01\x02", 34, 1)
    with pytest.raises(ValueError):
        ctl.build_mvrp_frame(src_mac, 0, 1)
    with pytest.raises(ValueError):
        ctl.build_mvrp_frame(src_mac, 4095, 1)
    with pytest.raises(ValueError):
        ctl.build_mvrp_frame(src_mac, 34, 6)

    sent: list[tuple[bytes, tuple[str, int]]] = []
    sock_args: list[tuple[int, int, int]] = []

    class _FakeSock:
        def __init__(self, family: int, sock_type: int, proto: int) -> None:
            sock_args.append((family, sock_type, proto))

        def __enter__(self) -> _FakeSock:
            return self

        def __exit__(self, *_a: object) -> None:
            return None

        def sendto(self, data: bytes, addr: tuple[str, int]) -> int:
            sent.append((data, addr))
            return len(data)

    monkeypatch.setattr(ctl, "_resolve_iface_name", lambda iface: iface)
    monkeypatch.setattr(ctl, "_read_iface_mac", lambda iface: src_mac if iface == "fab0" else None)
    monkeypatch.setattr(ctl.socket, "AF_PACKET", 17, raising=False)
    monkeypatch.setattr(ctl.socket, "socket", _FakeSock)

    assert ctl.send_mvrp_frame("fab0", 34, ctl.MVRP_EVENT_JOIN_IN) is True
    assert sock_args == [(17, ctl.socket.SOCK_RAW, 0)]
    assert sent == [(join_frame, ("fab0", 0))]
    assert ctl.send_mvrp_frame("missing0", 34, ctl.MVRP_EVENT_JOIN_IN) is False


def test_v052_mvrp_paused_advertiser_lifecycle(monkeypatch: pytest.MonkeyPatch):
    tx: list[tuple[str, int, int]] = []
    logs: list[str] = []
    monkeypatch.setattr(ctl, "_log", logs.append)

    def _send(iface: str, vid: int, ev: int) -> bool:
        tx.append((iface, vid, ev))
        return True

    adv = ctl.MvrpPausedAdvertiser(send_fn=_send, refresh_interval_ms=5_000)
    spass = ctl.PodSpec(
        name="pod-mesh-spass",
        v6=POD_V6,
        masked=False,
        startup="sleep",
        mvrp_vlans=(("fab0", 34), ("fab1", 34)),
    )
    other = ctl.PodSpec(
        name="pod-mesh-other",
        v6=IPv6Address("2a0a:7700::30:99"),
        masked=False,
        startup="sleep",
        mvrp_vlans=(("fab0", 34),),
    )

    # 1. Idle start: nothing sent, no deadline.
    adv.sync(
        [spass],
        paused_names=set(),
        waking_names=set(),
        ready_names=set(),
        active_units=set(),
        now_ms=1_000,
    )
    assert tx == []
    assert adv.next_deadline_ms() is None

    # 2. Enter OWNED_PAUSED: immediate JoinIn on both uplinks.
    adv.sync(
        [spass],
        paused_names={"pod-mesh-spass"},
        waking_names=set(),
        ready_names=set(),
        active_units=set(),
        now_ms=1_000,
    )
    assert tx == [("fab0", 34, 1), ("fab1", 34, 1)]
    assert adv.next_deadline_ms() == 6_000
    tx.clear()

    # 3. Before 5 s elapsed: no duplicate refresh.
    adv.sync(
        [spass],
        paused_names={"pod-mesh-spass"},
        waking_names=set(),
        ready_names=set(),
        active_units=set(),
        now_ms=5_999,
    )
    assert tx == []

    # 4. At 5 s elapsed: periodic JoinIn refresh.
    adv.sync(
        [spass],
        paused_names={"pod-mesh-spass"},
        waking_names=set(),
        ready_names=set(),
        active_units=set(),
        now_ms=6_000,
    )
    assert tx == [("fab0", 34, 1), ("fab1", 34, 1)]
    assert adv.next_deadline_ms() == 11_000
    tx.clear()

    # 5. OWNED_PAUSED -> WAKING: stop refresh, emit NO Leave.
    adv.sync(
        [spass],
        paused_names=set(),
        waking_names={"pod-mesh-spass"},
        ready_names=set(),
        active_units=set(),
        now_ms=7_000,
    )
    assert tx == []
    assert adv.next_deadline_ms() is None

    # 6. WAKING -> READY: still NO Leave.
    adv.sync(
        [spass],
        paused_names=set(),
        waking_names=set(),
        ready_names={"pod-mesh-spass"},
        active_units={"pod-mesh-spass"},
        now_ms=8_000,
    )
    assert tx == []

    # 7. READY -> OWNED_PAUSED (even while unit briefly remains in active_units/deactivating):
    # immediate JoinIn cancels the pod kernel LeaveEmpty.
    adv.sync(
        [spass],
        paused_names={"pod-mesh-spass"},
        waking_names=set(),
        ready_names=set(),
        active_units={"pod-mesh-spass"},
        now_ms=9_000,
    )
    assert tx == [("fab0", 34, 1), ("fab1", 34, 1)]
    tx.clear()

    # 8. active_units=None while paused marker vanishes: defer Leave (do not prematurely prune).
    adv.sync(
        [spass],
        paused_names=set(),
        waking_names=set(),
        ready_names=set(),
        active_units=None,
        now_ms=10_000,
    )
    assert tx == []

    # 9. OWNED_PAUSED -> evicted/unowned (not active/waking/ready): immediate Leave.
    adv.sync(
        [spass],
        paused_names=set(),
        waking_names=set(),
        ready_names=set(),
        active_units=set(),
        now_ms=10_500,
    )
    assert tx == [("fab0", 34, 5), ("fab1", 34, 5)]
    assert adv.next_deadline_ms() is None
    tx.clear()

    # 10. OWNED_PAUSED -> READY/active_units directly (without waking marker): NO Leave.
    adv.sync(
        [spass],
        paused_names={"pod-mesh-spass"},
        waking_names=set(),
        ready_names=set(),
        active_units=set(),
        now_ms=11_000,
    )
    tx.clear()
    adv.sync(
        [spass],
        paused_names=set(),
        waking_names=set(),
        ready_names=set(),
        active_units={"pod-mesh-spass"},
        now_ms=11_500,
    )
    assert tx == []

    # 11. Shared VLAN across two paused pods: evicting one keeps shared pair declared.
    adv.sync(
        [spass, other],
        paused_names={"pod-mesh-spass", "pod-mesh-other"},
        waking_names=set(),
        ready_names=set(),
        active_units=set(),
        now_ms=12_000,
    )
    assert tx == [("fab0", 34, 1), ("fab1", 34, 1)]
    tx.clear()
    adv.sync(
        [spass, other],
        paused_names={"pod-mesh-other"},
        waking_names=set(),
        ready_names=set(),
        active_units=set(),
        now_ms=12_500,
    )
    assert tx == [("fab1", 34, 5)]
    tx.clear()
    adv.sync(
        [spass, other],
        paused_names=set(),
        waking_names=set(),
        ready_names=set(),
        active_units=set(),
        now_ms=13_000,
    )
    assert tx == [("fab0", 34, 5)]

    # 12. PermissionError / missing interface are logged once and never crash.
    logs.clear()
    fail_adv = ctl.MvrpPausedAdvertiser(
        send_fn=lambda iface, _vid, _ev: (_ for _ in ()).throw(PermissionError("CAP_NET_RAW")),
        refresh_interval_ms=5_000,
    )
    fail_adv.sync(
        [spass],
        paused_names={"pod-mesh-spass"},
        waking_names=set(),
        ready_names=set(),
        active_units=set(),
        now_ms=1_000,
    )
    fail_adv.sync(
        [spass],
        paused_names={"pod-mesh-spass"},
        waking_names=set(),
        ready_names=set(),
        active_units=set(),
        now_ms=6_000,
    )
    assert len(logs) == 2  # once per iface (fab0, fab1)


def test_v052_cmd_bmp_sends_joinin_for_paused_pod_and_no_leave_on_shutdown(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
):
    import signal as _signal
    import threading
    import time as _time

    etc_dir, _, state_dir = _setup_mesh_env(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}", "POD_MESH_BMP_LISTEN=127.0.0.1:0"],
    )
    (etc_dir / "pod-mesh-spass.service").write_text(
        "\n".join([
            "[Service]",
            f"Environment=POD_MESH_V6={POD_V6}",
            "Environment=POD_MESH_STARTUP=sleep",
            "ExecStart=/usr/lib/systemd/pod-runtime run --net=eth0:ifname=eth0,master=fab0,kind=vlan,vlan_id=34,mvrp=on --net=eth1:ifname=eth1,master=fab1,kind=vlan,vlan_id=34,mvrp=on app-img",
            "",
        ]),
        encoding="utf-8",
    )
    (state_dir / "paused").mkdir(parents=True, exist_ok=True)
    (state_dir / "paused" / "pod-mesh-spass").write_text(str(POD_V6), encoding="utf-8")

    tx: list[tuple[str, int, int]] = []
    monkeypatch.setattr(ctl, "send_mvrp_frame", lambda iface, vid, ev: tx.append((iface, vid, ev)) or True)
    monkeypatch.setattr(ctl, "cleanup_stale_wake_routes_for_ready_units", lambda: 0)
    monkeypatch.setattr(ctl, "load_reconciler_state", lambda _now: ctl.ReconcilerState())
    monkeypatch.setattr(ctl, "has_local_owned_or_wake", lambda: True)
    monkeypatch.setattr(ctl, "_sd_notify", lambda _msg: None)
    monkeypatch.setattr(ctl, "_list_active_mesh_units", lambda: set())
    monkeypatch.setattr(ctl, "_open_nflog_wake_socket", lambda: (_ for _ in ()).throw(OSError("no nflog")))
    monkeypatch.setattr(ctl, "_open_inotify_watches", lambda _dirs: None)
    monkeypatch.setattr(ctl, "reconcile_once", lambda _st, *, cache=None: 10_000)

    def _stop_soon() -> None:
        _time.sleep(0.05)
        os.kill(os.getpid(), _signal.SIGTERM)

    t = threading.Thread(target=_stop_soon, daemon=True)
    t.start()
    try:
        ctl.cmd_bmp()
    finally:
        t.join(timeout=2.0)

    assert tx == [
        ("fab0", 34, ctl.MVRP_EVENT_JOIN_IN),
        ("fab1", 34, ctl.MVRP_EVENT_JOIN_IN),
    ]


# ---------------------------------------------------------------------------
# v0.5.3 tests: [X-Pod] Net= parsing for MVRP VLAN extraction
# ---------------------------------------------------------------------------

def test_v053_parse_unit_file_xpod_net_mvrp_vlans(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    etc_dir, _, _ = _setup_mesh_env(
        tmp_path, monkeypatch, [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1}"]
    )
    spass_unit = etc_dir / "pod-mesh-spass.service"
    spass_unit.write_text(
        chr(10).join([
            "[Unit]",
            "Description=spass mesh pod",
            "",
            "[Service]",
            f"Environment=POD_MESH_V6={POD_V6}",
            "Environment=POD_MESH_STARTUP=sleep",
            "ExecStart=/usr/lib/systemd/pod-runtime execute",
            "",
            "[X-Pod]",
            "Net=eth0:ifname=eth0,master=fab0,kind=vlan,vlan_id=34,mvrp=on",
            "Net=eth1:ifname=eth1,master=fab1,kind=vlan,vlan_id=34,mvrp=on",
            "",
        ]),
        encoding="utf-8",
    )
    meta = ctl.parse_unit_file_metadata("pod-mesh-spass", check_failed=False)
    assert meta is not None
    assert meta.mvrp_vlans == (
        ("fab0", 34),
        ("fab1", 34),
    )

    # Non-MVRP [X-Pod] Net= lines (like ca) produce an empty tuple.
    ca_unit = etc_dir / "pod-mesh-ca.service"
    ca_unit.write_text(
        chr(10).join([
            "[Service]",
            "Environment=POD_MESH_V6=2a0a:7700::30:54",
            "Environment=POD_MESH_STARTUP=sleep",
            "ExecStart=/usr/lib/systemd/pod-runtime execute",
            "",
            "[X-Pod]",
            "Net=eth0:ifname=eth0,master=fab0,kind=vlan,vlan_id=33",
            "Net=eth1:ifname=eth1,master=fab1,kind=vlan,vlan_id=33,mvrp=off",
            "Net=eth2:ifname=eth2,master=fab0,kind=veth,vlan_id=33,mvrp=on",
            "Net=eth3:ifname=eth3,master=fab0,kind=vlan,vlan_id=4095,mvrp=on",
            "Net=private",
            "",
        ]),
        encoding="utf-8",
    )
    ca_meta = ctl.parse_unit_file_metadata("pod-mesh-ca", check_failed=False)
    assert ca_meta is not None
    assert ca_meta.mvrp_vlans == ()

    # Drop-in empty [X-Pod] Net= clears previous entries and replaces them.
    dropin_dir = etc_dir / "pod-mesh-spass.service.d"
    dropin_dir.mkdir()
    override = dropin_dir / "99-net-override.conf"
    override.write_text(chr(10).join(["[X-Pod]", "Net=", ""]), encoding="utf-8")
    meta_cleared = ctl.parse_unit_file_metadata("pod-mesh-spass", check_failed=False)
    assert meta_cleared is not None
    assert meta_cleared.mvrp_vlans == ()

    override.write_text(
        chr(10).join([
            "[Service]",
            "ExecStart=",
            "ExecStart=/usr/lib/systemd/pod-runtime execute --net=eth2:ifname=eth2,master=fab0,kind=vlan,vlan_id=35,mvrp=on",
            "[X-Pod]",
            "Net=",
            "Net=eth0:ifname=eth0,master=fab1,kind=vlan,vlan_id=34,mvrp=on",
            "Net=eth1:ifname=eth1,master=fab0,kind=vlan,vlan_id=35,mvrp=on",
            "",
        ]),
        encoding="utf-8",
    )
    meta_combined = ctl.parse_unit_file_metadata("pod-mesh-spass", check_failed=False)
    assert meta_combined is not None
    assert meta_combined.mvrp_vlans == (
        ("fab0", 35),
        ("fab1", 34),
    )


# ---------------------------------------------------------------------------
# v0.5.4 tests: Linux altname resolution for MVRP sysfs MAC and AF_PACKET send
# ---------------------------------------------------------------------------


def test_v054_resolve_iface_altname_mvrp(monkeypatch: pytest.MonkeyPatch):
    src_mac = bytes.fromhex("aabbccddeeff")
    index_map = {"fab0": 2, "eno1": 2}
    name_map = {2: "eno1"}
    read_paths: list[str] = []
    sent: list[tuple[bytes, tuple[str, int]]] = []

    def _fake_nametoindex(name: str) -> int:
        if name not in index_map:
            raise OSError(19, f"No such device: {name}")
        return index_map[name]

    def _fake_indextoname(idx: int) -> str:
        if idx not in name_map:
            raise OSError(19, f"No such device index: {idx}")
        return name_map[idx]

    def _fake_read_text(self: Path, encoding: str = "utf-8", errors: str = "strict") -> str:
        path_s = str(self)
        read_paths.append(path_s)
        if path_s == "/sys/class/net/eno1/address":
            return "aa:bb:cc:dd:ee:ff" + chr(10)
        raise FileNotFoundError(path_s)

    class _FakeSock:
        def __init__(self, family: int, sock_type: int, proto: int) -> None:
            pass

        def __enter__(self) -> _FakeSock:
            return self

        def __exit__(self, *_a: object) -> None:
            return None

        def sendto(self, data: bytes, addr: tuple[str, int]) -> int:
            sent.append((data, addr))
            return len(data)

    monkeypatch.setattr(ctl.socket, "if_nametoindex", _fake_nametoindex)
    monkeypatch.setattr(ctl.socket, "if_indextoname", _fake_indextoname)
    monkeypatch.setattr(ctl.Path, "read_text", _fake_read_text)
    monkeypatch.setattr(ctl.socket, "AF_PACKET", 17, raising=False)
    monkeypatch.setattr(ctl.socket, "socket", _FakeSock)

    assert ctl._resolve_iface_name("fab0") == "eno1"
    assert ctl._resolve_iface_name("eno1") == "eno1"
    assert ctl._resolve_iface_name("missing0") == "missing0"

    assert ctl._read_iface_mac("fab0") == src_mac
    assert ctl._read_iface_mac("eno1") == src_mac
    assert ctl._read_iface_mac("missing0") is None
    assert read_paths == [
        "/sys/class/net/eno1/address",
        "/sys/class/net/eno1/address",
        "/sys/class/net/missing0/address",
    ]

    expected_frame = ctl.build_mvrp_frame(src_mac, 34, ctl.MVRP_EVENT_JOIN_IN)
    assert ctl.send_mvrp_frame("fab0", 34, ctl.MVRP_EVENT_JOIN_IN) is True
    assert ctl.send_mvrp_frame("missing0", 34, ctl.MVRP_EVENT_JOIN_IN) is False
    assert sent == [(expected_frame, ("eno1", 0))]
