"""Hermetic pytest suite for systemd-pod v0.4 Option A (Causal BGP Leaderless Protocol)."""

from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import os
import socket
import struct
import sys
from ipaddress import IPv6Address
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[1]
CTL_PATH = REPO_ROOT / "host" / "usr" / "lib" / "systemd" / "pod-mesh-ctl"


def _load_ctl():
    loader = importlib.machinery.SourceFileLoader("pod_mesh_ctl_v04", str(CTL_PATH))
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
N3 = IPv6Address("2001:db8::4")  # spoke
ANCHORS = [N0, N1, N2]
NODE_SLOTS = {N0: 0, N1: 1, N2: 2, N3: 3}
POD_V6 = IPv6Address("2001:db8:30::10")
CHILD_V6 = IPv6Address("2001:db8:30::11")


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


def _pod(name: str = "pod-mesh-app", v6: IPv6Address = POD_V6, **kw) -> ctl.PodSpec:
    return ctl.PodSpec(name=name, v6=v6, masked=kw.pop("masked", False), **kw)


def _pod_rule(
    dst: IPv6Address,
    src: IPv6Address,
    state: ctl.PodWireState,
    slot: int = 0,
    epoch: int = 0,
) -> ctl.FlowSpecRule:
    return ctl.FlowSpecRule(
        dst=dst,
        src=src,
        state=state,
        svc=ctl.ServiceKind.POD_RECORD,
        mem_16m=slot,
        cpu_pct=epoch & 0xFFFF,
        slot=slot,
        epoch=epoch,
    )


def _base_hosts(hosts=ANCHORS) -> list[ctl.FlowSpecRule]:
    return [_host_ready(h) for h in hosts]


def _eligible(dst: IPv6Address, hosts=ANCHORS) -> list[ctl.FlowSpecRule]:
    return [_pod_rule(dst, h, ctl.PodWireState.ELIGIBLE) for h in hosts]


def _parse_bgp_pdus(data: bytes) -> list[tuple[int, bytes]]:
    out = []
    pos = 0
    while pos + 19 <= len(data):
        marker, plen, ptype = struct.unpack_from("!16sHB", data, pos)
        assert marker == ctl.BGP_MARKER
        out.append((ptype, data[pos : pos + plen]))
        pos += plen
    assert pos == len(data)
    return out


def _extract_nlri_tuples(data: bytes) -> list[tuple[bool, IPv6Address, IPv6Address, int, int, int, int]]:
    """Return list of (is_withdraw, dst, src, state, dstp, srcp, pktlen)."""
    out = []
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


def _setup_bgp_unit(tmp_path: Path, monkeypatch, env_lines: list[str]) -> tuple[Path, Path]:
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
    lines = ["[Service]", *[f"Environment={ln}" for ln in env_lines]]
    (etc_dir / "pod-bgp.service").write_text("\n".join(lines) + "\n", encoding="utf-8")
    return state_dir, state_dir


# ---------------------------------------------------------------------------
# 1. 31-bit bit-packed 54 B SAFI 133 NLRI & parser key-collision fix
# ---------------------------------------------------------------------------

@pytest.mark.parametrize(
    "slot,epoch",
    [
        (0, 0),
        (0, 1),
        (2, 65535),
        (1, 65536),
        (3170, 0x123456),
        (42, (1 << 31) - 1),
    ],
)
def test_nlri_31bit_bitpack_roundtrip_and_54b_size(slot: int, epoch: int):
    assert ctl.PodWireState.WAKING == 9
    assert ctl.PodWireState.RELEASED == 10
    assert ctl.PodWireState.SPLIT_VOID == 11

    nlri = ctl.encode_safi133_nlri(
        POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, ctl.ServiceKind.POD_RECORD, slot, epoch
    )
    assert len(nlri) == 54
    assert nlri[0] == 53

    dstp, srcp, pktlen = ctl.pack_pod_nlri_fields(slot, epoch)
    if epoch < 65536:
        assert dstp == 1  # backwards-compatible with v0.3.9
    else:
        assert (dstp & 1) == 1
        assert (dstp >> 1) == (epoch >> 16)

    svc, epoch_hi, dec_slot, dec_epoch = ctl.unpack_safi133_fields(dstp, srcp, pktlen)
    assert svc == ctl.ServiceKind.POD_RECORD
    assert epoch_hi == (epoch >> 16)
    assert dec_slot == slot
    assert dec_epoch == epoch

    # Verify wire update round-trip via _extract_nlri_tuples
    upd = ctl.build_safi133_update(
        False, ctl.ServiceKind.POD_RECORD, POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot, epoch
    )
    decoded = _extract_nlri_tuples(upd)
    assert len(decoded) == 1
    is_w, d, s, st, w_dstp, w_srcp, w_pktlen = decoded[0]
    assert not is_w
    assert (d, s, st) == (POD_V6, N0, ctl.PodWireState.CLAIM_GRANT)
    assert (w_dstp, w_srcp, w_pktlen) == (dstp, srcp, pktlen)


def test_nlri_host_capacity_and_bounds():
    nlri = ctl.encode_safi133_nlri(
        N0, N0, ctl.PodWireState.READY, ctl.ServiceKind.HOST_CAPACITY, 512, 400
    )
    assert len(nlri) == 54
    svc, epoch_hi, srcp, pktlen = ctl.unpack_safi133_fields(0, 512, 400)
    assert (svc, epoch_hi, srcp, pktlen) == (ctl.ServiceKind.HOST_CAPACITY, 0, 512, 400)

    with pytest.raises(ValueError):
        ctl.pack_pod_nlri_fields(0, ctl.MAX_WIRE_EPOCH + 1)
    with pytest.raises(ValueError):
        ctl.pack_pod_nlri_fields(0, -1)
    with pytest.raises(ValueError):
        ctl.pack_pod_nlri_fields(ctl.MAX_WIRE_SLOT + 1, 1)


def test_parse_frr_vtysh_stream_full_nlri_key_and_order_independent_max_epoch():
    high_ep = 65536  # pktlen=0, epoch_hi=1 -> dstp=3
    h_dstp, h_srcp, h_pktlen = ctl.pack_pod_nlri_fields(2, high_ep)
    l_dstp, l_srcp, l_pktlen = ctl.pack_pod_nlri_fields(0, 5)
    assert h_pktlen == 0 and h_dstp == 3

    unicast = {"routes": {f"{N0}/128": [{"valid": True}], f"{N1}/128": [{"valid": True}]}}
    entry_high = {
        "to": f"{POD_V6}/128",
        "from": f"{N0}/128",
        "proto": f"= {int(ctl.PodWireState.CLAIM_GRANT)}",
        "dstp": f"= {h_dstp}",
        "srcp": f"= {h_srcp}",
        "pktlen": f"= {h_pktlen}",
    }
    entry_low = {
        "to": f"{POD_V6}/128",
        "from": f"{N0}/128",
        "proto": f"= {int(ctl.PodWireState.CLAIM_GRANT)}",
        "dstp": f"= {l_dstp}",
        "srcp": f"= {l_srcp}",
        "pktlen": f"= {l_pktlen}",
    }
    host_entry = {
        "to": f"{N0}/128",
        "from": f"{N0}/128",
        "proto": f"= {int(ctl.PodWireState.READY)}",
        "dstp": "= 0",
        "srcp": "= 256",
        "pktlen": "= 200",
    }

    for order in ([host_entry, entry_low, entry_high], [host_entry, entry_high, entry_low]):
        stream = json.dumps(unicast) + "\n" + json.dumps(order)
        _, rules = ctl.parse_frr_vtysh_stream(stream, require_unicast=True)
        # Both CLAIM_GRANT NLRIs are preserved verbatim (no key collision!)
        grant_rules = [r for r in rules if r.state == ctl.PodWireState.CLAIM_GRANT]
        assert len(grant_rules) == 2
        assert {(r.slot, r.epoch) for r in grant_rules} == {(2, high_ep), (0, 5)}

        # Order-independent monotonic max-epoch reduction selects (2, 65536)
        rib = ctl._index_safi_rib_v04(rules)
        assert rib.grant_votes[POD_V6][N0] == (2, high_ep)
        # Legacy 11-tuple wrapper agrees
        *_, gv_legacy = ctl._index_safi_rib(rules)
        assert gv_legacy[POD_V6][N0] == (2, high_ep)


# ---------------------------------------------------------------------------
# 2. BGP Graceful Restart disabled on SAFI 133 (Bug #5 fix) & Option 3b timers
# ---------------------------------------------------------------------------

def test_frr_config_disables_gr_on_mesh_peergroups_only():
    base_frr = "router bgp 65001\n bgp router-id 10.0.0.1\n exit\n"
    cfg_anchor = {
        "self_v6": str(N0),
        "nodes": [str(N0), str(N1), str(N2), str(N3)],
        "fanout_triads": 32,
        "local_speaker_v6": "fd00::2",
        "local_speaker_port": 1791,
        "bmp_listen": "127.0.0.1:1790",
    }
    out_anchor = ctl.compose_frr_config(base_frr, cfg_anchor)
    # Global ToR SAFI 1 unicast GR stays intact
    assert " bgp graceful-restart" in out_anchor
    assert " neighbor mesh-lateral graceful-restart-disable" in out_anchor
    assert " neighbor mesh-down graceful-restart-disable" in out_anchor

    cfg_spoke = dict(cfg_anchor, self_v6=str(N3))
    out_spoke = ctl.compose_frr_config(base_frr, cfg_spoke)
    assert " neighbor mesh-up graceful-restart-disable" in out_spoke


def test_bgp_open_omits_safi133_from_gr_capability():
    pdu = ctl.build_bgp_open_and_keepalive(local_asn=4200000100, gr_restart_sec=15, router_id="127.0.0.2")
    pdus = _parse_bgp_pdus(pdu)
    assert [p[0] for p in pdus] == [1, 4]
    open_pdu = pdus[0][1]
    opt_len = open_pdu[28]
    opt = open_pdu[29 : 29 + opt_len]
    # Walk capability params
    pos = 0
    gr_tuples = []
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
                if ccode == 64:
                    tpos = 2
                    while tpos + 4 <= len(cval):
                        afi, safi, flags = struct.unpack_from("!HBB", cval, tpos)
                        gr_tuples.append((afi, safi, flags))
                        tpos += 4
    assert (2, 133, 0x80) not in gr_tuples
    assert (2, 1, 0x80) in gr_tuples
    assert (1, 1, 0x80) in gr_tuples


def test_option3b_default_timers_and_fencing_inequality(tmp_path: Path, monkeypatch, capsys):
    assert not hasattr(ctl, "VOLUNTARY_HANDOVER_HOLD_MS")

    # 2-level default
    _setup_bgp_unit(
        tmp_path / "l2",
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2},{N3}"],
    )
    cfg2 = ctl.load_mesh_config()
    assert cfg2["lease_ms"] == 4_000
    assert cfg2["fence_stop_ms"] == 5_000
    assert cfg2["takeover_hold_ms"] == 18_000
    assert cfg2["grant_pin_grace_ms"] == 0
    assert cfg2["fencing_safe"] is True
    assert cfg2["fencing_min_takeover_hold_ms"] < 18_000

    # 3-level spillover default (fanout_triads=1 -> > 6 nodes triggers spillover)
    nodes_sp = [f"2001:db8::{i}" for i in range(1, 10)]
    _setup_bgp_unit(
        tmp_path / "l3",
        monkeypatch,
        [
            f"POD_MESH_SELF_V6={nodes_sp[0]}",
            f"POD_MESH_NODES={','.join(nodes_sp)}",
            "POD_MESH_FANOUT_TRIADS=1",
        ],
    )
    cfg3 = ctl.load_mesh_config()
    assert cfg3["spillover_active"] is True
    assert cfg3["takeover_hold_ms"] == 26_000
    assert cfg3["fencing_safe"] is True

    # Unsafe explicit override logs warning AND preserves explicit values
    _setup_bgp_unit(
        tmp_path / "bad",
        monkeypatch,
        [
            f"POD_MESH_SELF_V6={N0}",
            f"POD_MESH_NODES={N0},{N1},{N2}",
            "POD_MESH_LEASE_MS=12000",
            "POD_MESH_TAKEOVER_HOLD_MS=10000",
        ],
    )
    cfg_bad = ctl.load_mesh_config()
    assert cfg_bad["lease_ms"] == 12_000
    assert cfg_bad["takeover_hold_ms"] == 10_000
    assert cfg_bad["fencing_safe"] is False
    assert "fencing inequality violated" in capsys.readouterr().err


# ---------------------------------------------------------------------------
# 3. Durable anchor vote persistence & post-reboot EOR safety
# ---------------------------------------------------------------------------

def test_stateless_ephemeral_grants_and_split_voids_in_run(tmp_path: Path, monkeypatch):
    state_dir, _ = _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    events: list[str] = []

    def _spy_dgram(msg: str) -> None:
        assert (state_dir / "grants" / "pod-mesh-app").is_file()
        events.append(msg)

    monkeypatch.setattr(ctl, "_send_notify_dgram", _spy_dgram)
    ctl.cmd_notify("grant", "pod-mesh-app:1:3", str(POD_V6))
    assert events == [f"grant pod-mesh-app {POD_V6} 1 3"]
    assert not list(tmp_path.rglob("anchor-votes.json"))

    monkeypatch.setattr(ctl, "_send_notify_dgram", events.append)
    ctl.cmd_notify("split-void", "pod-mesh-app:2", str(POD_V6))
    assert (state_dir / "split-voids" / "pod-mesh-app").is_file()

    # Grants, split-voids, and owned-epoch reload from /run across mesh-bmp restarts
    ctl.save_local_owned_epoch("pod-mesh-app", 7, 0)
    reloaded = ctl.load_reconciler_state(10_000)
    assert reloaded.owned_epochs["pod-mesh-app"] == 7
    assert reloaded.persisted_grants["pod-mesh-app"] == (1, 3)
    assert reloaded.persisted_split_voids["pod-mesh-app"] == 2

    # ungrant deletes the ephemeral grant marker
    ctl.cmd_notify("ungrant", "pod-mesh-app", str(POD_V6))
    assert not (state_dir / "grants" / "pod-mesh-app").exists()

def test_anchor_reboot_eor_gate_and_fresh_post_reboot_takeover_hold(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod()
    timing = ctl.TimingConfig(lease_ms=4_000, fence_stop_ms=5_000, takeover_hold_ms=18_000)

    # Anchor rebooted with persisted un-released grant (slot=1, epoch=2), NOT advertised
    st = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-app": (1, 2)},
        advertised_grants={},
        eor_synced=False,
    )
    # While eor_synced=False, anchor must NOT cast new votes or claim
    rules_offline = _base_hosts([N0, N2]) + _eligible(POD_V6, [N0, N2]) + [
        _pod_rule(POD_V6, N2, ctl.PodWireState.CLAIM_INTENT, slot=2, epoch=3),
    ]
    p_wait = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_offline, [pod], st, 1_000, timing, node_slots=NODE_SLOTS
    )
    assert not any(a in ("grant", "split-void", "claim") for a, _ in p_wait.notify_actions)

    # Once EOR completes, anchor sees slot 1 offline & un-released -> starts fresh full TAKEOVER_HOLD
    st.eor_synced = True
    p_hold_start = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_offline, [pod], st, 2_000, timing, node_slots=NODE_SLOTS
    )
    assert st.grant_hold_ms["pod-mesh-app"] == 2_000
    assert not any(a == "grant" for a, _ in p_hold_start.notify_actions)

    # Just before expiry: still held
    p_mid = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_offline, [pod], st, 19_999, timing, node_slots=NODE_SLOTS
    )
    assert not any(a == "grant" for a, _ in p_mid.notify_actions)

    # After full post-reboot TAKEOVER_HOLD: advances to epoch >= 3 and grants N2
    p_go = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_offline, [pod], st, 20_000, timing, node_slots=NODE_SLOTS
    )
    grants = [t for a, t in p_go.notify_actions if a == "grant"]
    assert grants == ["pod-mesh-app:2:3"]
    assert st.persisted_grants["pod-mesh-app"] == (2, 3)


def test_anchor_reboot_restores_live_grant_without_double_vote(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod()
    timing = ctl.TimingConfig(lease_ms=4_000, fence_stop_ms=5_000, takeover_hold_ms=18_000)
    st = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-app": (1, 2)},
        advertised_grants={},
        eor_synced=True,
    )
    rules = _base_hosts([N0, N1, N2]) + _eligible(POD_V6, [N0, N1, N2])
    p = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules, [pod], st, 1_000, timing, node_slots=NODE_SLOTS
    )
    assert ("grant", "pod-mesh-app:1:2") in p.notify_actions
    assert st.persisted_grants["pod-mesh-app"] == (1, 2)


# ---------------------------------------------------------------------------
# 4. Grant-backed 2-of-3 owner lease & non-transitive ISL (#33)
# ---------------------------------------------------------------------------

def test_grant_backed_lease_fences_bundle_on_non_transitive_split(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod()
    timing = ctl.TimingConfig(lease_ms=4_000, fence_stop_ms=5_000, takeover_hold_ms=18_000)
    st = ctl.ReconcilerState(owned_epochs={"pod-mesh-app": 1})

    # Host still sees 3/3 HOST_CAPACITY (raw_quorum=True!), but only 1/3 CLAIM_GRANT(0, 1)
    rules_1_grant = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.OWNED_RUNNING, slot=0, epoch=1),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
        ]
    )
    p0 = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_1_grant, [pod], st, 1_000, timing, node_slots=NODE_SLOTS
    )
    assert p0.fence_units == []
    assert dict((u, a) for a, u in p0.systemd_actions)["mesh-quorum.target"] == "start"
    assert st.bundle_lease_lost_ms["pod-mesh-app"] == 1_000

    # If a 2nd grant returns before lease_ms, lease renews
    rules_2_grants = rules_1_grant + [
        _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
    ]
    p_renew = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_2_grants, [pod], st, 3_500, timing, node_slots=NODE_SLOTS
    )
    assert p_renew.fence_units == []
    assert "pod-mesh-app" not in st.bundle_lease_lost_ms

    # Lose grant majority again for full lease_ms -> self-fence ONLY this bundle
    ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_1_grant, [pod], st, 5_000, timing, node_slots=NODE_SLOTS
    )
    p_fence = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_1_grant, [pod], st, 9_000, timing, node_slots=NODE_SLOTS
    )
    assert p_fence.fence_units == ["pod-mesh-app"]
    acts = dict((u, a) for a, u in p_fence.systemd_actions)
    assert acts["mesh-quorum.target"] == "start"  # host quorum still live!
    assert acts["mesh-elect@pod-mesh-app.target"] == "stop"


# ---------------------------------------------------------------------------
# 5. Withdrawal-anchored TAKEOVER_HOLD, Bug #6, Option 3a vs 3b, same-slot upgrade
# ---------------------------------------------------------------------------

def test_bug6_pre_prop_partition_and_option3b_immediate_revoke(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N1}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod()
    timing_3b = ctl.TimingConfig(
        lease_ms=4_000, fence_stop_ms=5_000, takeover_hold_ms=18_000, grant_pin_grace_ms=0
    )
    st = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-app": (0, 1)},
        advertised_grants={"pod-mesh-app": (0, 1)},
    )
    # N0 went down BEFORE its OWNED_RUNNING(0, 1) ever reached N1/N2!
    rules_down = (
        _base_hosts([N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + [
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
            _pod_rule(POD_V6, N2, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_INTENT, slot=1, epoch=2),
        ]
    )
    # Option 3b: immediately withdraws CLAIM_GRANT(0, 1) and starts TAKEOVER_HOLD
    p0 = ctl.compute_reconcile_plan(
        N1, ANCHORS, rules_down, [pod], st, 1_000, timing_3b, node_slots=NODE_SLOTS
    )
    assert ("ungrant", "pod-mesh-app") in p0.notify_actions
    assert not any(a == "grant" for a, _ in p0.notify_actions)
    assert st.grant_hold_ms["pod-mesh-app"] == 1_000

    # After withdrawal, still held until t = 19_000
    rules_after_withdraw = [r for r in rules_down if not (r.src == N1 and r.state == ctl.PodWireState.CLAIM_GRANT)]
    p_mid = ctl.compute_reconcile_plan(
        N1, ANCHORS, rules_after_withdraw, [pod], st, 18_999, timing_3b, node_slots=NODE_SLOTS
    )
    assert not any(a == "grant" for a, _ in p_mid.notify_actions)

    p_go = ctl.compute_reconcile_plan(
        N1, ANCHORS, rules_after_withdraw, [pod], st, 19_000, timing_3b, node_slots=NODE_SLOTS
    )
    assert ("grant", "pod-mesh-app:1:2") in p_go.notify_actions


def test_option3a_pin_grace_then_full_takeover_hold(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N1}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod()
    timing_3a = ctl.TimingConfig(
        lease_ms=4_000, fence_stop_ms=5_000, takeover_hold_ms=18_000, grant_pin_grace_ms=6_000
    )
    st = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-app": (0, 1)},
        advertised_grants={"pod-mesh-app": (0, 1)},
    )
    rules_down = (
        _base_hosts([N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + [_pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1)]
    )
    # At t=1000: pinned (NO ungrant yet, NO hold yet!)
    p0 = ctl.compute_reconcile_plan(
        N1, ANCHORS, rules_down, [pod], st, 1_000, timing_3a, node_slots=NODE_SLOTS
    )
    assert ("ungrant", "pod-mesh-app") not in p0.notify_actions
    assert "pod-mesh-app" not in st.grant_hold_ms
    assert st.grant_pin_ms["pod-mesh-app"] == 1_000

    # Peer returns at t=4000 (< 6000ms) -> pin cleared, zero failover!
    rules_back = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [_pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1)]
    )
    ctl.compute_reconcile_plan(
        N1, ANCHORS, rules_back, [pod], st, 4_000, timing_3a, node_slots=NODE_SLOTS
    )
    assert "pod-mesh-app" not in st.grant_pin_ms

    # Peer goes down again at t=5000, stays down past 6000ms -> ungrant at t=11000, full 18s hold starts at 11000
    ctl.compute_reconcile_plan(
        N1, ANCHORS, rules_down, [pod], st, 5_000, timing_3a, node_slots=NODE_SLOTS
    )
    p_revoke = ctl.compute_reconcile_plan(
        N1, ANCHORS, rules_down, [pod], st, 11_000, timing_3a, node_slots=NODE_SLOTS
    )
    assert ("ungrant", "pod-mesh-app") in p_revoke.notify_actions
    assert st.grant_hold_ms["pod-mesh-app"] == 11_000
    assert st.grant_pin_ms == {}


def test_anchor_same_slot_upgrade_without_deadlock(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N1}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod()
    timing = ctl.TimingConfig()
    st = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-app": (0, 1)},
        advertised_grants={"pod-mesh-app": (0, 1)},
    )
    rules = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=2),
        ]
    )
    p = ctl.compute_reconcile_plan(
        N1, ANCHORS, rules, [pod], st, 1_000, timing, node_slots=NODE_SLOTS
    )
    assert ("grant", "pod-mesh-app:0:2") in p.notify_actions
    assert st.persisted_grants["pod-mesh-app"] == (0, 2)


# ---------------------------------------------------------------------------
# 6. Strict 3-way SPLIT_VOID(e) vs 2-way split hold-down & Bugs #1-#4
# ---------------------------------------------------------------------------

def test_bug1_strict_3way_split_void_0ms_advance(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod()
    timing = ctl.TimingConfig()
    st = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-app": (0, 1)},
        advertised_grants={"pod-mesh-app": (0, 1)},
    )
    # All 3 anchors voted in epoch 1 for 3 DISTINCT slots {0, 1, 2}
    rules = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=1, epoch=1),
            _pod_rule(POD_V6, N2, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_INTENT, slot=0, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_INTENT, slot=1, epoch=1),
            _pod_rule(POD_V6, N2, ctl.PodWireState.CLAIM_INTENT, slot=2, epoch=1),
        ]
    )
    p = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules, [pod], st, 1_000, timing, node_slots=NODE_SLOTS
    )
    assert ("split-void", "pod-mesh-app:1") in p.notify_actions
    assert ("grant", "pod-mesh-app:0:2") in p.notify_actions
    assert st.persisted_split_voids["pod-mesh-app"] == 1
    assert st.persisted_grants["pod-mesh-app"] == (0, 2)


def test_2way_split_with_3rd_offline_must_not_emit_split_void(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod()
    timing = ctl.TimingConfig(takeover_hold_ms=18_000)
    st = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-app": (0, 1)},
        advertised_grants={"pod-mesh-app": (0, 1)},
    )
    # Only 2 anchors voted for distinct slots; N2 is offline -> NOT a 3-way split!
    rules = (
        _base_hosts([N0, N1])
        + _eligible(POD_V6, [N0, N1])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=1, epoch=1),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_INTENT, slot=0, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_INTENT, slot=1, epoch=1),
        ]
    )
    p0 = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules, [pod], st, 1_000, timing, node_slots=NODE_SLOTS
    )
    assert not any(a == "split-void" for a, _ in p0.notify_actions)
    assert ("ungrant", "pod-mesh-app") in p0.notify_actions
    assert st.grant_hold_ms["pod-mesh-app"] == 1_000

    # After full TAKEOVER_HOLD expires, advances cleanly to epoch 2
    rules_post = [r for r in rules if not (r.src == N0 and r.state == ctl.PodWireState.CLAIM_GRANT)]
    p_after = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_post, [pod], st, 19_000, timing, node_slots=NODE_SLOTS
    )
    assert ("grant", "pod-mesh-app:0:2") in p_after.notify_actions

    # Alternatively: if BOTH conflicting slots emit RELEASED(1), advances at 0 ms!
    st_rel = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-app": (0, 1)},
        advertised_grants={"pod-mesh-app": (0, 1)},
    )
    rules_both_rel = rules + [
        _pod_rule(POD_V6, N0, ctl.PodWireState.RELEASED, slot=0, epoch=1),
        _pod_rule(POD_V6, N1, ctl.PodWireState.RELEASED, slot=1, epoch=1),
        _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_INTENT, slot=0, epoch=2),
    ]
    p_rel = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_both_rel, [pod], st_rel, 1_000, timing, node_slots=NODE_SLOTS
    )
    assert ("grant", "pod-mesh-app:0:2") in p_rel.notify_actions


def test_bug2_bug3_bug4_causal_failover_stale_grant_and_single_host_pod(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2},{N3}"],
    )
    pod = _pod()
    timing = ctl.TimingConfig()

    # Bug #2: N0 emitted RELEASED(1), spoke N3 is already claiming epoch 2 (non-empty valid_claimants!)
    st_a = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-app": (0, 1)},
        advertised_grants={"pod-mesh-app": (0, 1)},
    )
    rules_b2 = (
        _base_hosts([N0, N1, N2, N3])
        + _eligible(POD_V6, [N3])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.RELEASED, slot=0, epoch=1),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
            _pod_rule(POD_V6, N3, ctl.PodWireState.CLAIM_INTENT, slot=3, epoch=2),
        ]
    )
    p_b2 = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_b2, [pod], st_a, 1_000, timing, node_slots=NODE_SLOTS
    )
    # 0 ms handover directly to spoke slot 3 at epoch 2!
    assert ("grant", "pod-mesh-app:3:2") in p_b2.notify_actions

    # Bug #3: host N0 released epoch 1; stale 2-of-3 CLAIM_GRANT(0, 1) must NOT promote it
    st_b3 = ctl.ReconcilerState(released_epochs={"pod-mesh-app": 1}, claiming_epochs={"pod-mesh-app": 1})
    rules_b3 = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
        ]
    )
    p_b3 = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_b3, [pod], st_b3, 1_000, timing, node_slots=NODE_SLOTS
    )
    assert not any(a in ("announce", "pause") for a, _ in p_b3.notify_actions)

    # Bug #4: 1-host pod in a 3-host cluster claims cleanly (no new-pod quorum gate)
    st_b4 = ctl.ReconcilerState()
    rules_b4 = _base_hosts([N0, N1, N2]) + _eligible(POD_V6, [N0])
    p_b4 = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_b4, [pod], st_b4, 1_000, timing, node_slots=NODE_SLOTS
    )
    assert ("claim", "pod-mesh-app:0:1") in p_b4.notify_actions
    assert ("grant", "pod-mesh-app:0:1") in p_b4.notify_actions


# ---------------------------------------------------------------------------
# 7. Bug #7 (WAKING, drain/withdraw, BindsTo, stale RELEASED GC) & Bug #8
# ---------------------------------------------------------------------------

def test_bug7_waking_wire_state_and_drain_releases_all_non_stopped_phases(tmp_path: Path, monkeypatch):
    state_dir, _ = _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    # 1. cmd_notify("wake") emits WAKING (not announce) with owned-epoch
    ctl.save_local_owned_epoch("pod-mesh-app", 4, 0)
    (state_dir / "paused").mkdir(parents=True, exist_ok=True)
    (state_dir / "paused" / "pod-mesh-app").write_text(str(POD_V6), encoding="utf-8")
    dgrams: list[str] = []
    monkeypatch.setattr(ctl, "_targets_active_without_stop_job", lambda *_a: True)
    monkeypatch.setattr(ctl, "_resolve_bundle_members", lambda _u: [])
    monkeypatch.setattr(ctl, "sync_wake_firewall", lambda: None)
    monkeypatch.setattr(ctl, "_send_notify_dgram", dgrams.append)
    monkeypatch.setattr(ctl.subprocess, "run", lambda *_a, **_kw: type("P", (), {"returncode": 0, "stdout": ""})())
    ctl.cmd_notify("wake", "pod-mesh-app", str(POD_V6))
    assert dgrams == [f"wake pod-mesh-app {POD_V6} 0 4"]
    assert (state_dir / "waking" / "pod-mesh-app").exists()

    # build_notify_packet("wake") encodes PodWireState.WAKING = 9
    pkt = ctl.build_notify_packet(
        "wake", POD_V6, N0, 256, 200, slot=0, epoch=4
    )
    decoded = _extract_nlri_tuples(pkt)
    assert any(not is_w and st == ctl.PodWireState.WAKING for is_w, _, _, st, *_ in decoded)
    assert any(is_w and st == ctl.PodWireState.OWNED_PAUSED for is_w, _, _, st, *_ in decoded)

    # 2. Drain while WAKING withdraws & emits RELEASED(0, 4) immediately
    pod = _pod(startup="sleep")
    timing = ctl.TimingConfig()
    st = ctl.ReconcilerState(owned_epochs={"pod-mesh-app": 4})
    rules_waking = (
        [_host_drained(N0), _host_ready(N1), _host_ready(N2)]
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.WAKING, slot=0, epoch=4),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=4),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=4),
        ]
    )
    p = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_waking, [pod], st, 1_000, timing, local_drained=True, node_slots=NODE_SLOTS
    )
    assert ("withdraw", "pod-mesh-app") in p.notify_actions
    assert ("release", "pod-mesh-app:0:4") in p.notify_actions

    # 3. Stale RELEASED(e_old) GC once local pod is stopped and all live anchors moved > e_old
    (state_dir / "waking" / "pod-mesh-app").unlink(missing_ok=True)
    st_gc = ctl.ReconcilerState(released_epochs={"pod-mesh-app": 4})
    rules_gc = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.RELEASED, slot=0, epoch=4),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=1, epoch=5),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=1, epoch=5),
            _pod_rule(POD_V6, N2, ctl.PodWireState.CLAIM_GRANT, slot=1, epoch=5),
        ]
    )
    p_gc = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_gc, [pod], st_gc, 2_000, timing, node_slots=NODE_SLOTS
    )
    assert ("unrelease", "pod-mesh-app:0:4") in p_gc.notify_actions
    assert st_gc.released_epochs["pod-mesh-app"] == 4  # high-water mark retained!


def test_bindsto_bundle_emits_released_only_after_last_member_stops(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    root = _pod("pod-mesh-root", POD_V6)
    child = _pod("pod-mesh-child", CHILD_V6, colocate="pod-mesh-root")
    ctl.save_local_owned_epoch("pod-mesh-root", 3, 0)
    dgrams: list[str] = []
    monkeypatch.setattr(ctl, "_resolve_bundle_members", lambda _u: [root, child])
    monkeypatch.setattr(ctl, "sync_wake_firewall", lambda: None)
    monkeypatch.setattr(ctl, "_send_notify_dgram", dgrams.append)

    # Sibling child still active -> NO release yet!
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda *_a, **_kw: type("P", (), {"returncode": 0, "stdout": "active\n"})(),
    )
    ctl.cmd_notify("withdraw", "pod-mesh-root", str(POD_V6))
    assert not any(m.startswith("release ") for m in dgrams)
    assert ctl.load_local_owned_epoch("pod-mesh-root") == 3

    # Last member stops (root now inactive) -> emits RELEASED(root, 3)
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda *_a, **_kw: type("P", (), {"returncode": 0, "stdout": "inactive\n"})(),
    )
    ctl.cmd_notify("withdraw", "pod-mesh-child", str(CHILD_V6))
    assert any(m == f"release pod-mesh-root {POD_V6} 0 3" for m in dgrams)
    assert ctl.load_local_owned_epoch("pod-mesh-root") == 0
    assert ctl.load_local_released_epoch("pod-mesh-root") == 3


def test_bug8_causal_auto_unevict_requires_newer_peer_ready_never_paused(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod(masked=True, startup="sleep")
    timing = ctl.TimingConfig()
    st = ctl.ReconcilerState(evict_epochs={"pod-mesh-app": 2})

    # Peer owns in OWNED_PAUSED(e=3 > 2): MUST NOT auto-unevict! (Bug #8)
    rules_paused = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.VETOED, slot=0, epoch=2),
            _pod_rule(POD_V6, N1, ctl.PodWireState.OWNED_PAUSED, slot=1, epoch=3),
        ]
    )
    p_paused = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_paused, [pod], st, 1_000, timing,
        node_slots=NODE_SLOTS, auto_unevict_units={"pod-mesh-app"}, evict_epochs={"pod-mesh-app": 2},
    )
    assert p_paused.auto_unevict_units == []

    # Peer READY at stale/same epoch (e=2 <= 2): MUST NOT auto-unevict!
    rules_same_ep = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.VETOED, slot=0, epoch=2),
            _pod_rule(POD_V6, N1, ctl.PodWireState.READY, slot=1, epoch=2),
        ]
    )
    p_same = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_same_ep, [pod], st, 1_500, timing,
        node_slots=NODE_SLOTS, auto_unevict_units={"pod-mesh-app"}, evict_epochs={"pod-mesh-app": 2},
    )
    assert p_same.auto_unevict_units == []

    # Peer READY at strictly higher epoch (e=3 > 2): MUST auto-unevict!
    rules_ready = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.VETOED, slot=0, epoch=2),
            _pod_rule(POD_V6, N1, ctl.PodWireState.READY, slot=1, epoch=3),
        ]
    )
    p_ready = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_ready, [pod], st, 2_000, timing,
        node_slots=NODE_SLOTS, auto_unevict_units={"pod-mesh-app"}, evict_epochs={"pod-mesh-app": 2},
    )
    assert p_ready.auto_unevict_units == ["pod-mesh-app"]


# ---------------------------------------------------------------------------
# 8. Initial speak snapshot, status/config, & packaging 0.4.0
# ---------------------------------------------------------------------------

def test_initial_speak_snapshot_emits_v04_states_and_high_epoch(tmp_path: Path, monkeypatch):
    state_dir, _ = _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    ctl._ensure_state_dirs()
    high_ep = 70_000
    ctl.save_local_owned_epoch("pod-mesh-wake", high_ep, 0)
    (state_dir / "waking" / "pod-mesh-wake").write_text(str(POD_V6), encoding="utf-8")
    (state_dir / "released" / "pod-mesh-rel").write_text(f"{CHILD_V6} 0 {high_ep}", encoding="utf-8")
    (state_dir / "split-voids" / "pod-mesh-sv").write_text(f"{POD_V6} 0 5", encoding="utf-8")
    (state_dir / "grants" / "pod-mesh-wake").write_text(f"{POD_V6} 0 {high_ep}", encoding="utf-8")

    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda *_a, **_kw: type("P", (), {"returncode": 0, "stdout": ""})(),
    )
    snap = ctl._build_initial_speak_updates(N0, 256, 200, 65001, True)
    decoded = _extract_nlri_tuples(snap)
    unpacked = [
        (st, dst, *ctl.unpack_safi133_fields(dstp, srcp, pktlen))
        for is_w, dst, _src, st, dstp, srcp, pktlen in decoded
        if not is_w
    ]
    assert (ctl.PodWireState.WAKING, POD_V6, ctl.ServiceKind.POD_RECORD, 1, 0, high_ep) in unpacked
    assert (ctl.PodWireState.RELEASED, CHILD_V6, ctl.ServiceKind.POD_RECORD, 1, 0, high_ep) in unpacked
    assert (ctl.PodWireState.SPLIT_VOID, POD_V6, ctl.ServiceKind.POD_RECORD, 0, 0, 5) in unpacked
    assert (ctl.PodWireState.CLAIM_GRANT, POD_V6, ctl.ServiceKind.POD_RECORD, 1, 0, high_ep) in unpacked


def test_marshal_status_and_packaging_040():
    rules = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.WAKING, slot=0, epoch=9),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=9),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=9),
            _pod_rule(POD_V6, N2, ctl.PodWireState.SPLIT_VOID, slot=0, epoch=8),
            _pod_rule(POD_V6, N1, ctl.PodWireState.RELEASED, slot=1, epoch=8),
        ]
    )
    report = ctl.marshal_cluster_status(
        N1,
        ANCHORS,
        rules,
        timers={"lease_ms": 4_000, "fence_stop_ms": 5_000, "takeover_hold_ms": 18_000, "grant_pin_grace_ms": 0},
        eor_synced=True,
    )
    assert report["eor_synced"] is True
    assert report["timers"]["lease_ms"] == 4_000
    assert len(report["pods"]) == 1
    p = report["pods"][0]
    assert p["phase"] == "waking"  # visible cluster-wide from wire WAKING(9)!
    assert p["epoch"] == 9
    assert p["split_void"] == 8
    assert p["waking_on"] == [str(N0)]
    assert p["grants"][str(N0)] == {"slot": 0, "epoch": 9}
    assert p["released_by"][str(N1)] == 8

    pkgbuild = (REPO_ROOT / "packaging" / "arch" / "PKGBUILD").read_text(encoding="utf-8")
    spec = (REPO_ROOT / "packaging" / "rpm" / "systemd-pod.spec").read_text(encoding="utf-8")
    assert "pkgver=0.4.2" in pkgbuild
    assert "Version:        0.4.2" in spec
    assert "0.4.2-1" in spec
    assert "candidate" not in spec.lower()


# ---------------------------------------------------------------------------
# 9. Regression tests for @neon-code-review findings (#1-#9)
# ---------------------------------------------------------------------------

def test_review1_drain_running_pod_via_reconcile_once_does_not_release_early(tmp_path: Path, monkeypatch):
    state_dir, _ = _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    etc_dir = tmp_path / "etc"
    (etc_dir / "pod-mesh-app.service").write_text(
        f"[Service]\nEnvironment=POD_MESH_V6={POD_V6}\n", encoding="utf-8"
    )
    ctl.save_local_owned_epoch("pod-mesh-app", 2, 0)
    (state_dir / "drained").write_text("1", encoding="utf-8")

    rules = (
        [_host_drained(N0), _host_ready(N1), _host_ready(N2)]
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.OWNED_RUNNING, slot=0, epoch=2),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=2),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=2),
        ]
    )
    monkeypatch.setattr(ctl, "_fetch_bgpd_outputs", lambda *_a, **_kw: ({}, rules))
    monkeypatch.setattr(ctl, "_list_active_mesh_units", lambda: {"pod-mesh-app"})
    dgrams: list[str] = []
    subprocs: list[list[str]] = []
    monkeypatch.setattr(ctl, "_send_notify_dgram", dgrams.append)
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda cmd, **_kw: (subprocs.append(list(cmd)), type("P", (), {"returncode": 0, "stdout": ""})())[1],
    )
    st = ctl.ReconcilerState(owned_epochs={"pod-mesh-app": 2})
    ctl.reconcile_once(st)
    # Must stop mesh-elect@pod-mesh-app.target WITHOUT prematurely emitting withdraw or release!
    assert any("stop" in c and "mesh-elect@pod-mesh-app.target" in c for c in subprocs)
    assert not any(m.startswith(("withdraw ", "release ")) for m in dgrams)
    assert ctl.load_local_owned_epoch("pod-mesh-app") == 2


def test_review2_bindsto_sibling_deactivating_blocks_early_release(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    root = _pod("pod-mesh-root", POD_V6)
    child = _pod("pod-mesh-child", CHILD_V6, colocate="pod-mesh-root")
    ctl.save_local_owned_epoch("pod-mesh-root", 3, 0)
    dgrams: list[str] = []
    monkeypatch.setattr(ctl, "_resolve_bundle_members", lambda _u: [root, child])
    monkeypatch.setattr(ctl, "sync_wake_firewall", lambda: None)
    monkeypatch.setattr(ctl, "_send_notify_dgram", dgrams.append)
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda *_a, **_kw: type("P", (), {"returncode": 0, "stdout": "deactivating\n"})(),
    )
    ctl.cmd_notify("withdraw", "pod-mesh-root", str(POD_V6))
    assert not any(m.startswith("release ") for m in dgrams)
    assert ctl.load_local_owned_epoch("pod-mesh-root") == 3

    # Safety-net in compute_reconcile_plan releases once BOTH siblings finish stopping
    st = ctl.ReconcilerState(owned_epochs={"pod-mesh-root": 3})
    rules = [_host_drained(N0), _host_ready(N1), _host_ready(N2)] + _eligible(POD_V6, [N1, N2]) + _eligible(CHILD_V6, [N1, N2])
    p = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules, [root, child], st, 1_000, ctl.TimingConfig(),
        local_drained=True, node_slots=NODE_SLOTS, active_units=set(),
    )
    assert ("release", "pod-mesh-root:0:3") in p.notify_actions
    assert "pod-mesh-root" not in st.owned_epochs


def test_review3_anchor_claimpod_does_not_bypass_takeover_hold_on_2way_split(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod()
    timing = ctl.TimingConfig(takeover_hold_ms=18_000)
    # 2-way split already withdrew grants (gv_r empty), anchor is in TAKEOVER_HOLD for (my_slot=0, epoch=1)
    st = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-app": (0, 1)},
        advertised_grants={},
        grant_hold_ms={"pod-mesh-app": 1_000},
    )
    rules = _base_hosts([N0, N1]) + _eligible(POD_V6, [N0, N1])
    p_mid = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules, [pod], st, 5_000, timing, node_slots=NODE_SLOTS, active_units=set()
    )
    assert not any(a == "grant" for a, _ in p_mid.notify_actions)
    assert st.persisted_grants["pod-mesh-app"] == (0, 1)


def test_review4_post_promote_echo_window_does_not_false_release(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod()
    timing = ctl.TimingConfig()
    # Immediately after PromotePod: owned_epochs=1, active_units has pod, bgpd hasn't echoed OWNED_RUNNING yet
    st = ctl.ReconcilerState(
        owned_epochs={"pod-mesh-app": 1},
        persisted_grants={"pod-mesh-app": (0, 1)},
        advertised_grants={"pod-mesh-app": (0, 1)},
    )
    rules = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
        ]
    )
    p = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules, [pod], st, 1_000, timing,
        node_slots=NODE_SLOTS, active_units={"pod-mesh-app"},
    )
    assert not any(a == "release" for a, _ in p.notify_actions)
    assert st.owned_epochs["pod-mesh-app"] == 1
    assert dict((u, a) for a, u in p.systemd_actions)["mesh-elect@pod-mesh-app.target"] == "start"


def test_bootstrap_uses_stateless_run_state_only(tmp_path: Path, monkeypatch):
    state_dir, _ = _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    cfg = ctl.load_mesh_config()
    assert "persist_dir" not in cfg
    assert not hasattr(ctl, "PERSIST_DIR")
    assert not hasattr(ctl, "AnchorVoteStore")
    monkeypatch.setattr(ctl.subprocess, "run", lambda *_a, **_kw: type("P", (), {"returncode": 0, "stdout": "", "stderr": ""})())
    monkeypatch.setattr(ctl, "sync_mesh_firewall", lambda _cfg: None)
    monkeypatch.setattr(ctl, "sync_wake_firewall", lambda: None)
    ctl.cmd_bootstrap()
    bmp_unit = (tmp_path / "run" / "mesh-bmp.service").read_text(encoding="utf-8")
    assert f"ReadWritePaths={state_dir}" in bmp_unit.splitlines()
    assert "/var/lib/systemd-pod-mesh" not in bmp_unit

def test_review6_restore_clear_and_unrelease_gc_with_active_owner(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod()
    timing = ctl.TimingConfig(grant_pin_grace_ms=6_000)
    # Active owner N1 is running at epoch 2; N0 rebooted (persisted grant (1,2), not advertised),
    # had stale pin timer, and still has stale RELEASED(1) on wire while all 3 anchors are at epoch 2.
    st = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-app": (1, 2)},
        advertised_grants={},
        grant_pin_ms={"pod-mesh-app": 500},
        released_epochs={"pod-mesh-app": 1},
    )
    rules = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N1, ctl.PodWireState.OWNED_RUNNING, slot=1, epoch=2),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=1, epoch=2),
            _pod_rule(POD_V6, N2, ctl.PodWireState.CLAIM_GRANT, slot=1, epoch=2),
            _pod_rule(POD_V6, N0, ctl.PodWireState.RELEASED, slot=0, epoch=1),
        ]
    )
    p = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules, [pod], st, 1_000, timing, node_slots=NODE_SLOTS, active_units=set()
    )
    # Tick 1: AnchorDoRestore + AnchorDoClear run even with active owner N1 in bundle_owners!
    assert ("grant", "pod-mesh-app:1:2") in p.notify_actions
    assert "pod-mesh-app" not in st.grant_pin_ms
    # Tick 2: once N0's restored grant (1,2) is in RIB, stale RELEASED(1) GC runs while N1 stays active
    p2 = ctl.compute_reconcile_plan(
        N0,
        ANCHORS,
        rules + [_pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=1, epoch=2)],
        [pod],
        st,
        1_100,
        timing,
        node_slots=NODE_SLOTS,
        active_units=set(),
    )
    assert ("unrelease", "pod-mesh-app:0:1") in p2.notify_actions


def test_review7_bmp_peer_v6_eor_filtering():
    def _bmp_rm_eor(peer_v6: IPv6Address) -> bytes:
        eor_pdu = ctl.build_safi133_eor()
        # 42-byte BMP per-peer header: type=0, flags=0x80 (IPv6), dist=8B, peer_ip=16B, asn=4B, bgp_id=4B, ts=8B
        per_peer = struct.pack("!BB8s16sI4sII", 0, 0x80, b"\x00" * 8, peer_v6.packed, 65001, b"\x01\x02\x03\x04", 0, 0)
        assert len(per_peer) == 42
        payload = per_peer + eor_pdu
        hdr = ctl.BMP_HEADER_STRUCT.pack(3, 6 + len(payload), int(ctl.BmpMessageType.ROUTE_MONITORING))
        return hdr + payload

    local_buf = bytearray(_bmp_rm_eor(IPv6Address("fd00::2")))
    nr, _pu, eor, peers = ctl.consume_bmp_events_with_peers(local_buf)
    assert nr and eor
    assert peers == {IPv6Address("fd00::2")}
    assert not (peers & {N1, N2})

    anchor_buf = bytearray(_bmp_rm_eor(N1))
    nr2, _pu2, eor2, peers2 = ctl.consume_bmp_events_with_peers(anchor_buf)
    assert nr2 and eor2
    assert peers2 & {N1, N2} == {N1}


def test_review8_evict_unveto_slot_gt_0_and_initial_speak_seed(tmp_path: Path, monkeypatch):
    state_dir, _ = _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N2}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    etc_dir = tmp_path / "etc"
    (etc_dir / "pod-mesh-app.service").write_text(
        f"[Service]\nEnvironment=POD_MESH_V6={POD_V6}\n", encoding="utf-8"
    )
    ctl.save_local_owned_epoch("pod-mesh-app", 5, 2)
    dgrams: list[str] = []
    monkeypatch.setattr(ctl, "_send_notify_dgram", dgrams.append)
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda *_a, **_kw: type("P", (), {"returncode": 0, "stdout": ""})(),
    )
    ctl.cmd_evict("pod-mesh-app")
    assert (state_dir / "vetoed" / "pod-mesh-app").read_text(encoding="utf-8").strip() == f"{POD_V6} 2 5"

    # Initial speak snapshot seeds exact (slot=2, epoch=5) in last_pod_wire
    _, seeded = ctl._build_initial_speak_snapshot(N2, 256, 200, 65001, True)
    assert seeded[(POD_V6, ctl.PodWireState.VETOED)] == (2, 5)

    # unveto preserves slot=2 and epoch=5
    dgrams.clear()
    ctl.cmd_notify("unveto", "pod-mesh-app", str(POD_V6))
    assert dgrams == [f"unveto pod-mesh-app {POD_V6} 2 5"]


def test_review9_anchor_do_grant_emits_split_void_when_adopting_max_spl(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N1}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod()
    st = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-app": (1, 1)},
        advertised_grants={"pod-mesh-app": (1, 1)},
        persisted_split_voids={},
    )
    rules = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.SPLIT_VOID, slot=0, epoch=1),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=2),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=1, epoch=1),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_INTENT, slot=0, epoch=2),
        ]
    )
    p = ctl.compute_reconcile_plan(
        N1, ANCHORS, rules, [pod], st, 1_000, ctl.TimingConfig(),
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert ("split-void", "pod-mesh-app:1") in p.notify_actions
    assert ("grant", "pod-mesh-app:0:2") in p.notify_actions
    assert st.persisted_split_voids["pod-mesh-app"] == 1


# ---------------------------------------------------------------------------
# 10. Safety & lazy-pod fixes (Fixes A, B, C)
# ---------------------------------------------------------------------------

def test_stateless_anchor_boot_cooldown_lifecycle(tmp_path: Path, monkeypatch):
    state_dir, _ = _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod()
    timing = ctl.TimingConfig(lease_ms=4_000, fence_stop_ms=5_000, takeover_hold_ms=18_000)

    # First boot: records anchor-boot-start and sets deadline = start + 18_000
    assert ctl.init_anchor_boot_cooldown(1_000, 18_000) == 19_000
    assert (state_dir / "anchor-boot-start").read_text(encoding="utf-8").strip() == "1000"
    assert not (state_dir / "anchor-boot-ready").exists()

    # Restart mid-cooldown reuses anchor-boot-start without extending deadline
    assert ctl.init_anchor_boot_cooldown(10_000, 18_000) == 19_000

    # Anchor refuses ALL voting (including CLAIM_GRANT, SPLIT_VOID, restore, self-grant) during cooldown
    rules_claim = (
        [_host_ready(N0), _host_ready(N1), _host_ready(N2)]
        + _eligible(POD_V6, [N0, N1, N2])
        + [_pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_INTENT, slot=1, epoch=1)]
    )
    st = ctl.ReconcilerState(eor_synced=True, boot_cooldown_until_ms=19_000)
    p_wait = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_claim, [pod], st, 5_000, timing, node_slots=NODE_SLOTS
    )
    assert not any(a in ("grant", "ungrant", "split-void") for a, _ in p_wait.notify_actions)
    assert p_wait.next_wakeup_ms <= 14_000
    assert st.boot_cooldown_until_ms == 19_000

    # Self-claim + self-grant also blocked while cooling down
    rules_idle = [_host_ready(N0), _host_ready(N1), _host_ready(N2)] + _eligible(POD_V6, [N0, N1, N2])
    st_self = ctl.ReconcilerState(eor_synced=True, boot_cooldown_until_ms=19_000)
    p_self = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_idle, [pod], st_self, 5_000, timing, node_slots=NODE_SLOTS
    )
    assert not any(a in ("claim", "grant", "announce") for a, _ in p_self.notify_actions)

    # Restore, Split3, and Withdraw also blocked while cooling down
    st_hold = ctl.ReconcilerState(
        eor_synced=True,
        boot_cooldown_until_ms=19_000,
        persisted_grants={"pod-mesh-app": (0, 1)},
    )
    rules_spl3 = (
        [_host_ready(N0), _host_ready(N1), _host_ready(N2)]
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=1, epoch=1),
            _pod_rule(POD_V6, N2, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
        ]
    )
    p_spl3 = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_spl3, [pod], st_hold, 5_000, timing, node_slots=NODE_SLOTS
    )
    assert not any(a in ("grant", "ungrant", "split-void") for a, _ in p_spl3.notify_actions)

    # Unlocks right at boot_cooldown_until_ms and casts CLAIM_GRANT
    p_unlock = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_claim, [pod], st, 19_000, timing, node_slots=NODE_SLOTS
    )
    assert st.boot_cooldown_until_ms is None
    assert ("grant", "pod-mesh-app:0:1") in p_unlock.notify_actions or ("grant", "pod-mesh-app:1:1") in p_unlock.notify_actions

    # Once marked ready, subsequent mesh-bmp restarts on the same boot skip cooldown immediately
    ctl.mark_anchor_boot_ready()
    assert (state_dir / "anchor-boot-ready").is_file()
    assert ctl.init_anchor_boot_cooldown(25_000, 18_000) is None

    # Simulated reboot (clearing /run) restarts a fresh full cooldown
    for child in state_dir.iterdir():
        if child.is_file():
            child.unlink()
    assert ctl.init_anchor_boot_cooldown(500, 18_000) == 18_500

    # Clock/boot mismatch (start > now_ms) resets start to now_ms
    (state_dir / "anchor-boot-start").write_text("99999", encoding="utf-8")
    assert ctl.init_anchor_boot_cooldown(600, 18_000) == 18_600
    assert (state_dir / "anchor-boot-start").read_text(encoding="utf-8").strip() == "600"

    # Zero cooldown skips immediately
    assert ctl.init_anchor_boot_cooldown(600, 0) is None

def test_fix_b_eor_sync_window_strictly_exceeds_takeover_hold():
    cfg_2l = {"fanout_triads": 0, "bgp_hold_sec": 6}
    t_2l = ctl.timing_from_config(cfg_2l)
    w_2l = ctl.compute_eor_sync_window_ms(cfg_2l)
    assert w_2l == t_2l.takeover_hold_ms + 6_000
    assert w_2l > t_2l.takeover_hold_ms

    cfg_3l = {"fanout_triads": 1, "bgp_hold_sec": 6}
    t_3l = ctl.timing_from_config(cfg_3l)
    w_3l = ctl.compute_eor_sync_window_ms(cfg_3l)
    assert w_3l == t_3l.takeover_hold_ms + 6_000
    assert w_3l > t_3l.takeover_hold_ms

    # Even with tiny bgp_hold_sec=0, fallback stays strictly > takeover_hold_ms (+2s floor)
    cfg_zero = {"takeover_hold_ms": 18_000, "bgp_hold_sec": 0}
    assert ctl.compute_eor_sync_window_ms(cfg_zero) == 20_000

    # Verify peer-anchor EOR still unlocks immediately in cmd_bmp source
    src = (REPO_ROOT / "host" / "usr" / "lib" / "systemd" / "pod-mesh-ctl").read_text(encoding="utf-8")
    assert "eor_sync_window_ms = compute_eor_sync_window_ms(cfg)" in src
    assert "bool(eor_peers & peer_anchors)" in src


def test_fix_c_paused_auto_unevict_and_token_parsing(tmp_path: Path, monkeypatch):
    state_dir, _ = _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    ctl._ensure_state_dirs()
    pod = _pod(masked=True, startup="sleep")
    timing = ctl.TimingConfig()
    st = ctl.ReconcilerState(evict_epochs={"pod-mesh-app": 2})

    # Optional trailing 'paused' token parses cleanly in both helpers
    pfile = state_dir / "auto-unevict" / "pod-mesh-app"
    pfile.write_text(f"{POD_V6} 2 paused", encoding="utf-8")
    assert ctl._read_v6_and_epoch(pfile) == (str(POD_V6), 2)
    assert ctl._read_triple_file(pfile) == (str(POD_V6), 2, 0)
    assert ctl.load_local_evict_epochs() == {"pod-mesh-app": 2}

    # Paused voluntary eviction auto-unevicts on peer OWNED_PAUSED(e=3 > 2)
    rules_paused_newer = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.VETOED, slot=0, epoch=2),
            _pod_rule(POD_V6, N1, ctl.PodWireState.OWNED_PAUSED, slot=1, epoch=3),
        ]
    )
    p_ok = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_paused_newer, [pod], st, 1_000, timing,
        node_slots=NODE_SLOTS,
        auto_unevict_units={"pod-mesh-app"},
        paused_auto_unevict_units={"pod-mesh-app"},
        evict_epochs={"pod-mesh-app": 2},
    )
    assert p_ok.auto_unevict_units == ["pod-mesh-app"]

    # Paused voluntary eviction MUST NOT auto-unevict on stale OWNED_PAUSED(e=2 <= 2)
    rules_paused_same = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.VETOED, slot=0, epoch=2),
            _pod_rule(POD_V6, N1, ctl.PodWireState.OWNED_PAUSED, slot=1, epoch=2),
        ]
    )
    p_stale = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_paused_same, [pod], st, 1_500, timing,
        node_slots=NODE_SLOTS,
        auto_unevict_units={"pod-mesh-app"},
        paused_auto_unevict_units={"pod-mesh-app"},
        evict_epochs={"pod-mesh-app": 2},
    )
    assert p_stale.auto_unevict_units == []

    # Non-paused / wake-failure eviction still ignores OWNED_PAUSED(e=3 > 2) (Bug #8 intact)
    p_wake_fail = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_paused_newer, [pod], st, 2_000, timing,
        node_slots=NODE_SLOTS,
        auto_unevict_units={"pod-mesh-app"},
        evict_epochs={"pod-mesh-app": 2},
    )
    assert p_wake_fail.auto_unevict_units == []

    # cmd_evict writes trailing 'owner paused' when owned pod is paused, inactive, and not failed
    ctl.save_local_owned_epoch("pod-mesh-app", 2, 0)
    (state_dir / "paused" / "pod-mesh-app").write_text(str(POD_V6), encoding="utf-8")
    monkeypatch.setattr(ctl, "_resolve_unit_v6", lambda _u: str(POD_V6))
    monkeypatch.setattr(ctl, "_resolve_bundle_members", lambda _u: [pod])
    monkeypatch.setattr(ctl, "_outer_unit_active", lambda _u: False)
    monkeypatch.setattr(ctl, "is_unit_failed_locally", lambda _u: False)
    monkeypatch.setattr(ctl, "_read_unit_timeout_stop_sec", lambda _u: 30)
    monkeypatch.setattr(ctl, "cmd_notify", lambda *_a, **_kw: None)
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda *_a, **_kw: type("P", (), {"returncode": 0, "stdout": ""})(),
    )
    ctl.cmd_evict("pod-mesh-app", sticky=False)
    assert pfile.read_text(encoding="utf-8").strip() == f"{POD_V6} 2 owner paused"

    # Active owned pod eviction writes 'owner' without 'paused'
    monkeypatch.setattr(ctl, "_outer_unit_active", lambda _u: True)
    ctl.cmd_evict("pod-mesh-app", sticky=False)
    assert pfile.read_text(encoding="utf-8").strip() == f"{POD_V6} 2 owner"

    # Non-owner standby eviction writes neither 'owner' nor 'paused'
    ctl.clear_local_owned_epoch("pod-mesh-app")
    (state_dir / "paused" / "pod-mesh-app").unlink(missing_ok=True)
    monkeypatch.setattr(ctl, "_outer_unit_active", lambda _u: False)
    ctl.cmd_evict("pod-mesh-app", sticky=False)
    assert pfile.read_text(encoding="utf-8").strip() == str(POD_V6)

    # Arbitrary flag order & legacy token formats all parse cleanly
    for content, expected_ep in (
        (f"{POD_V6}", 0),
        (f"{POD_V6} 5", 5),
        (f"{POD_V6} 5 paused", 5),
        (f"{POD_V6} 5 owner", 5),
        (f"{POD_V6} 5 owner paused", 5),
        (f"{POD_V6} 5 paused owner", 5),
    ):
        pfile.write_text(content, encoding="utf-8")
        assert ctl._read_v6_and_epoch(pfile) == (str(POD_V6), expected_ep)
        assert ctl._read_triple_file(pfile) == (str(POD_V6), expected_ep, 0)
    pfile.write_text(f"{POD_V6} 1 5 owner paused", encoding="utf-8")
    assert ctl._read_v6_and_epoch(pfile) == (str(POD_V6), 5)
    assert ctl._read_triple_file(pfile) == (str(POD_V6), 1, 5)

    # Stateless packaging checks: no /var/lib/systemd-pod-mesh anywhere
    postinst = (REPO_ROOT / "packaging" / "scripts" / "postinst.sh").read_text(encoding="utf-8")
    nfpm = (REPO_ROOT / "packaging" / "nfpm.yaml").read_text(encoding="utf-8")
    pkgbuild = (REPO_ROOT / "packaging" / "arch" / "PKGBUILD").read_text(encoding="utf-8")
    spec = (REPO_ROOT / "packaging" / "rpm" / "systemd-pod.spec").read_text(encoding="utf-8")
    assert "/var/lib/systemd-pod-mesh" not in postinst
    assert "/var/lib/systemd-pod-mesh" not in nfpm
    assert "/var/lib/systemd-pod-mesh" not in pkgbuild
    assert "/var/lib/systemd-pod-mesh" not in spec


# ---------------------------------------------------------------------------
# 11. v0.4.1 stateless protocol fixes (grant adoption, amnesia recovery, BindsTo)
# ---------------------------------------------------------------------------

def test_v041_fix1_rolling_anchor_reboot_grant_adoption_and_unrelease_gc(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N1}", f"POD_MESH_NODES={N0},{N1},{N2},{N3}"],
    )
    pod = _pod()
    timing = ctl.TimingConfig(lease_ms=4_000, fence_stop_ms=5_000, takeover_hold_ms=18_000)

    # N0 is healthy READY(1) backed by 2-of-3 {N0, N2}; N1 just rebooted (wiped /run state)
    rules_post_n1_reboot = (
        _base_hosts([N0, N1, N2, N3])
        + _eligible(POD_V6, [N0, N1, N2, N3])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.READY, slot=0, epoch=1),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
            _pod_rule(POD_V6, N2, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
            _pod_rule(POD_V6, N3, ctl.PodWireState.RELEASED, slot=3, epoch=1),
        ]
    )

    # While N1 is still cooling down or awaiting EOR, it must NOT adopt (0, 1)
    st_n1 = ctl.ReconcilerState(
        eor_synced=False,
        boot_cooldown_until_ms=20_000,
        grant_pin_ms={"pod-mesh-app": 1_000},
        ungraceful_lost_ms={"pod-mesh-app": 1_000},
    )
    p_no_eor = ctl.compute_reconcile_plan(
        N1, ANCHORS, rules_post_n1_reboot, [pod], st_n1, 5_000, timing, node_slots=NODE_SLOTS
    )
    assert not any(a == "grant" for a, _ in p_no_eor.notify_actions)
    assert "pod-mesh-app" not in st_n1.persisted_grants

    st_n1.eor_synced = True
    p_cooling = ctl.compute_reconcile_plan(
        N1, ANCHORS, rules_post_n1_reboot, [pod], st_n1, 19_999, timing, node_slots=NODE_SLOTS
    )
    assert not any(a == "grant" for a, _ in p_cooling.notify_actions)

    # Once cooldown + EOR finish, N1 adopts active owner (0, 1) -> restores 3-of-3 redundancy!
    p_adopt = ctl.compute_reconcile_plan(
        N1, ANCHORS, rules_post_n1_reboot, [pod], st_n1, 20_000, timing, node_slots=NODE_SLOTS
    )
    assert ("grant", "pod-mesh-app:0:1") in p_adopt.notify_actions
    assert st_n1.persisted_grants["pod-mesh-app"] == (0, 1)
    assert st_n1.advertised_grants["pod-mesh-app"] == (0, 1)
    assert "pod-mesh-app" not in st_n1.grant_pin_ms
    assert "pod-mesh-app" not in st_n1.ungraceful_lost_ms

    # With N1's adopted grant on wire, spoke N3's stale RELEASED(3, 1) GC unblocks!
    rules_3of3 = rules_post_n1_reboot + [
        _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
    ]
    st_n3 = ctl.ReconcilerState(released_epochs={"pod-mesh-app": 1})
    p_gc = ctl.compute_reconcile_plan(
        N3, ANCHORS, rules_3of3, [pod], st_n3, 21_000, timing, node_slots=NODE_SLOTS, active_units=set()
    )
    assert ("unrelease", "pod-mesh-app:3:1") in p_gc.notify_actions

    # Rolling reboot step 2: N2 now reboots -> N0 STILL holds 2-of-3 grants {N0, N1} and NEVER fences!
    rules_n2_down = (
        _base_hosts([N0, N1, N3])
        + _eligible(POD_V6, [N0, N1, N3])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.READY, slot=0, epoch=1),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
        ]
    )
    st_n0 = ctl.ReconcilerState(
        owned_epochs={"pod-mesh-app": 1},
        persisted_grants={"pod-mesh-app": (0, 1)},
        advertised_grants={"pod-mesh-app": (0, 1)},
    )
    p_n0_t1 = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_n2_down, [pod], st_n0, 22_000, timing,
        node_slots=NODE_SLOTS, active_units={"pod-mesh-app"},
    )
    p_n0_t2 = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_n2_down, [pod], st_n0, 30_000, timing,
        node_slots=NODE_SLOTS, active_units={"pod-mesh-app"},
    )
    assert p_n0_t1.fence_units == []
    assert p_n0_t2.fence_units == []
    assert "pod-mesh-app" not in st_n0.bundle_lease_lost_ms
    assert dict((u, a) for a, u in p_n0_t2.systemd_actions)["mesh-elect@pod-mesh-app.target"] == "start"

    # Stale-epoch anchor (persisted (2, 1)) healing into active owner (0, 2) with SPLIT_VOID(1)
    # adopts both SPLIT_VOID(1) and CLAIM_GRANT(0, 2) and clears stale grant_hold_ms
    st_stale = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-app": (2, 1)},
        advertised_grants={},
        grant_hold_ms={"pod-mesh-app": 1_000},
    )
    rules_ep2 = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.READY, slot=0, epoch=2),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=2),
            _pod_rule(POD_V6, N2, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=2),
            _pod_rule(POD_V6, N0, ctl.PodWireState.SPLIT_VOID, slot=0, epoch=1),
        ]
    )
    p_up = ctl.compute_reconcile_plan(
        N1, ANCHORS, rules_ep2, [pod], st_stale, 25_000, timing, node_slots=NODE_SLOTS
    )
    assert ("split-void", "pod-mesh-app:1") in p_up.notify_actions
    assert ("grant", "pod-mesh-app:0:2") in p_up.notify_actions
    assert st_stale.persisted_grants["pod-mesh-app"] == (0, 2)
    assert st_stale.persisted_split_voids["pod-mesh-app"] == 1
    assert "pod-mesh-app" not in st_stale.grant_hold_ms


def test_v041_fix1_grant_adoption_negative_safety_guards(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N1}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod()
    timing = ctl.TimingConfig()

    # 1. Only 1-of-3 anchor holds (0, 1) -> MUST refuse to adopt!
    rules_1of3 = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.READY, slot=0, epoch=1),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
        ]
    )
    st_1 = ctl.ReconcilerState()
    p_1 = ctl.compute_reconcile_plan(
        N1, ANCHORS, rules_1of3, [pod], st_1, 1_000, timing, node_slots=NODE_SLOTS
    )
    assert not any(a == "grant" for a, _ in p_1.notify_actions)
    assert "pod-mesh-app" not in st_1.persisted_grants

    # 2. Winner is vetoed or drained -> MUST refuse to adopt even with 2-of-3 grants!
    rules_base_2of3 = rules_1of3 + [
        _pod_rule(POD_V6, N2, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
    ]
    for extra in (
        [_pod_rule(POD_V6, N0, ctl.PodWireState.VETOED, slot=0, epoch=1)],
        [_host_drained(N0)],
        [_pod_rule(POD_V6, N0, ctl.PodWireState.STOPPED)],
        [_pod_rule(POD_V6, N0, ctl.PodWireState.RELEASED, slot=0, epoch=1)],
    ):
        st_bad = ctl.ReconcilerState()
        p_bad = ctl.compute_reconcile_plan(
            N1, ANCHORS, rules_base_2of3 + extra, [pod], st_bad, 1_000, timing, node_slots=NODE_SLOTS
        )
        assert not any(a == "grant" for a, _ in p_bad.notify_actions)
        assert "pod-mesh-app" not in st_bad.persisted_grants

    # 3. Same-epoch persisted grant for different slot (per-boot single-vote guard) -> MUST refuse!
    st_same_ep = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-app": (2, 1)},
        advertised_grants={"pod-mesh-app": (2, 1)},
    )
    p_same = ctl.compute_reconcile_plan(
        N1, ANCHORS, rules_base_2of3, [pod], st_same_ep, 1_000, timing, node_slots=NODE_SLOTS
    )
    assert not any(a == "grant" for a, _ in p_same.notify_actions)
    assert st_same_ep.persisted_grants["pod-mesh-app"] == (2, 1)

    # 4. Persisted split_void >= winner_ep -> MUST refuse!
    st_sv = ctl.ReconcilerState(persisted_split_voids={"pod-mesh-app": 1})
    p_sv = ctl.compute_reconcile_plan(
        N1, ANCHORS, rules_base_2of3, [pod], st_sv, 1_000, timing, node_slots=NODE_SLOTS
    )
    assert not any(a == "grant" for a, _ in p_sv.notify_actions)
    assert "pod-mesh-app" not in st_sv.persisted_grants

    # 5. Another anchor advertises a higher-epoch grant (> winner_ep) -> MUST refuse!
    rules_higher = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.READY, slot=0, epoch=1),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
            _pod_rule(POD_V6, N2, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=2),
        ]
    )
    st_hi = ctl.ReconcilerState()
    p_hi = ctl.compute_reconcile_plan(
        N1, ANCHORS, rules_higher, [pod], st_hi, 1_000, timing, node_slots=NODE_SLOTS
    )
    assert not any(a == "grant" for a, _ in p_hi.notify_actions)
    assert "pod-mesh-app" not in st_hi.persisted_grants


@pytest.mark.parametrize("evict_ep", [1, 5])
def test_v041_fix2_three_anchor_amnesia_epoch_reset_auto_unevict_and_unrelease_gc(
    tmp_path: Path, monkeypatch, evict_ep: int
):
    state_dir, _ = _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N3}", f"POD_MESH_NODES={N0},{N1},{N2},{N3}"],
    )
    etc_dir = tmp_path / "etc"
    (etc_dir / "pod-mesh-app.service").write_text(
        f"[Service]\nEnvironment=POD_MESH_V6={POD_V6}\n", encoding="utf-8"
    )
    ctl._ensure_state_dirs()
    pod = _pod(masked=True, startup="sleep")
    timing = ctl.TimingConfig()

    # Spoke N3 was evicted as active owner at evict_ep (1 or 5), partitioned while all 3 anchors
    # rebooted and reset to epoch 1, granting (0, 1) to N0 -> N0 reaches READY(1).
    rules_1of3 = (
        _base_hosts([N0, N1, N2, N3])
        + _eligible(POD_V6, [N0, N1, N2])
        + [
            _pod_rule(POD_V6, N3, ctl.PodWireState.VETOED, slot=3, epoch=evict_ep),
            _pod_rule(POD_V6, N3, ctl.PodWireState.RELEASED, slot=3, epoch=evict_ep),
            _pod_rule(POD_V6, N0, ctl.PodWireState.READY, slot=0, epoch=1),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
        ]
    )
    # 1-of-3 grant is NOT enough for epoch-reset auto-unevict or unrelease GC
    st = ctl.ReconcilerState(evict_epochs={"pod-mesh-app": evict_ep}, released_epochs={"pod-mesh-app": evict_ep})
    p_1of3 = ctl.compute_reconcile_plan(
        N3, ANCHORS, rules_1of3, [pod], st, 1_000, timing,
        node_slots=NODE_SLOTS,
        auto_unevict_units={"pod-mesh-app"},
        owner_auto_unevict_units={"pod-mesh-app"},
        evict_epochs={"pod-mesh-app": evict_ep},
        active_units=set(),
    )
    assert p_1of3.auto_unevict_units == []
    assert not any(a == "unrelease" for a, _ in p_1of3.notify_actions)

    # Exact-epoch mismatch (peer READY(1) vs 2-of-3 grants at epoch 2) -> does NOT match epoch-1 branch
    rules_ep_mismatch = rules_1of3 + [
        _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=2),
        _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=2),
    ]
    p_mis = ctl.compute_reconcile_plan(
        N3, ANCHORS, rules_ep_mismatch, [pod], st, 1_500, timing,
        node_slots=NODE_SLOTS,
        auto_unevict_units={"pod-mesh-app"},
        owner_auto_unevict_units={"pod-mesh-app"},
        evict_epochs={"pod-mesh-app": evict_ep},
        active_units=set(),
    )
    assert p_mis.auto_unevict_units == []

    # 2-of-3 live CLAIM_GRANT(0, 1) with N2 offline -> auto-unevicts, but unrelease GC waits for all 3 anchors!
    rules_2of3_n2_off = (
        _base_hosts([N0, N1, N3])
        + _eligible(POD_V6, [N0, N1])
        + [
            _pod_rule(POD_V6, N3, ctl.PodWireState.VETOED, slot=3, epoch=evict_ep),
            _pod_rule(POD_V6, N3, ctl.PodWireState.RELEASED, slot=3, epoch=evict_ep),
            _pod_rule(POD_V6, N0, ctl.PodWireState.READY, slot=0, epoch=1),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
        ]
    )
    p_2of3 = ctl.compute_reconcile_plan(
        N3, ANCHORS, rules_2of3_n2_off, [pod], st, 2_000, timing,
        node_slots=NODE_SLOTS,
        auto_unevict_units={"pod-mesh-app"},
        owner_auto_unevict_units={"pod-mesh-app"},
        evict_epochs={"pod-mesh-app": evict_ep},
        active_units=set(),
    )
    assert p_2of3.auto_unevict_units == ["pod-mesh-app"]
    assert not any(a == "unrelease" for a, _ in p_2of3.notify_actions)

    # All 3 anchors live, but N2 still grants N3 (self slot) -> unrelease GC MUST NOT fire
    rules_self_grant = rules_1of3 + [
        _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
        _pod_rule(POD_V6, N2, ctl.PodWireState.CLAIM_GRANT, slot=3, epoch=1),
    ]
    p_self_g = ctl.compute_reconcile_plan(
        N3, ANCHORS, rules_self_grant, [pod], st, 2_500, timing,
        node_slots=NODE_SLOTS,
        auto_unevict_units={"pod-mesh-app"},
        owner_auto_unevict_units={"pod-mesh-app"},
        evict_epochs={"pod-mesh-app": evict_ep},
        active_units=set(),
    )
    assert not any(a == "unrelease" for a, _ in p_self_g.notify_actions)

    # All 3 anchors live AND all 3 grant slot 0 (!= 3) at epoch 1 -> BOTH auto-unevict AND unrelease GC fire!
    rules_all3 = rules_1of3 + [
        _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
        _pod_rule(POD_V6, N2, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=1),
    ]
    p_all3 = ctl.compute_reconcile_plan(
        N3, ANCHORS, rules_all3, [pod], st, 3_000, timing,
        node_slots=NODE_SLOTS,
        auto_unevict_units={"pod-mesh-app"},
        owner_auto_unevict_units={"pod-mesh-app"},
        evict_epochs={"pod-mesh-app": evict_ep},
        active_units=set(),
    )
    assert p_all3.auto_unevict_units == ["pod-mesh-app"]
    assert ("unrelease", f"pod-mesh-app:3:{evict_ep}") in p_all3.notify_actions

    # End-to-end reconcile_once parses "<v6> <ep> owner" (and paused+owner in reverse order) cleanly
    (state_dir / "auto-unevict" / "pod-mesh-app").write_text(
        f"{POD_V6} {evict_ep} owner", encoding="utf-8"
    )
    (state_dir / "vetoed" / "pod-mesh-app").write_text(
        f"{POD_V6} 3 {evict_ep}", encoding="utf-8"
    )
    (state_dir / "released" / "pod-mesh-app").write_text(
        f"{POD_V6} 3 {evict_ep}", encoding="utf-8"
    )
    monkeypatch.setattr(ctl, "_fetch_bgpd_outputs", lambda *_a, **_kw: ({}, rules_all3))
    monkeypatch.setattr(ctl, "discover_all_mesh_pods", lambda: [pod])
    monkeypatch.setattr(ctl, "_list_active_mesh_units", lambda: set())
    dgrams: list[str] = []
    monkeypatch.setattr(ctl, "_send_notify_dgram", dgrams.append)
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda *_a, **_kw: type("P", (), {"returncode": 0, "stdout": ""})(),
    )
    st_ro = ctl.ReconcilerState(released_epochs={"pod-mesh-app": evict_ep})
    ctl.reconcile_once(st_ro)
    assert not (state_dir / "auto-unevict" / "pod-mesh-app").exists()
    assert f"unveto pod-mesh-app {POD_V6} 3 {evict_ep}" in dgrams
    assert f"unrelease pod-mesh-app {POD_V6} 3 {evict_ep}" in dgrams


def test_v041_fix2_negative_standby_evict_and_active_evict_paused_peer(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod(masked=True, startup="sleep")
    timing = ctl.TimingConfig()

    # 1. Standby non-owner eviction at e=1 MUST NOT falsely auto-unevict on pre-existing READY(1)
    #    peer even when peer N1 holds 2-of-3 live CLAIM_GRANT(1, 1)!
    rules_ready_ep1 = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.VETOED, slot=0, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.READY, slot=1, epoch=1),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=1, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=1, epoch=1),
        ]
    )
    st_standby = ctl.ReconcilerState(evict_epochs={"pod-mesh-app": 1})
    p_standby = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_ready_ep1, [pod], st_standby, 1_000, timing,
        node_slots=NODE_SLOTS,
        auto_unevict_units={"pod-mesh-app"},
        owner_auto_unevict_units=set(),  # non-owner standby eviction!
        evict_epochs={"pod-mesh-app": 1},
        active_units=set(),
    )
    assert p_standby.auto_unevict_units == []

    # 2. Active owner eviction MUST STILL ignore OWNED_PAUSED(1) even with 2-of-3 grants (Bug #8 intact!)
    rules_paused_ep1 = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.VETOED, slot=0, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.OWNED_PAUSED, slot=1, epoch=1),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=1, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=1, epoch=1),
        ]
    )
    st_active = ctl.ReconcilerState(evict_epochs={"pod-mesh-app": 1})
    p_active_paused = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_paused_ep1, [pod], st_active, 2_000, timing,
        node_slots=NODE_SLOTS,
        auto_unevict_units={"pod-mesh-app"},
        paused_auto_unevict_units=set(),
        owner_auto_unevict_units={"pod-mesh-app"},
        evict_epochs={"pod-mesh-app": 1},
        active_units=set(),
    )
    assert p_active_paused.auto_unevict_units == []

    # 3. Paused owner eviction DOES auto-unevict on peer OWNED_PAUSED(1) with 2-of-3 grants after epoch reset
    p_paused_owner = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_paused_ep1, [pod], st_active, 2_500, timing,
        node_slots=NODE_SLOTS,
        auto_unevict_units={"pod-mesh-app"},
        paused_auto_unevict_units={"pod-mesh-app"},
        owner_auto_unevict_units={"pod-mesh-app"},
        evict_epochs={"pod-mesh-app": 1},
        active_units=set(),
    )
    assert p_paused_owner.auto_unevict_units == ["pod-mesh-app"]


@pytest.mark.parametrize("evict_target", ["pod-mesh-root", "pod-mesh-child"])
def test_v041_fix3_bindsto_sleeping_bundle_cmd_evict_root_and_child_auto_unevict(
    tmp_path: Path, monkeypatch, evict_target: str
):
    state_dir, _ = _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    ctl._ensure_state_dirs()
    root = _pod("pod-mesh-root", POD_V6, startup="sleep")
    child = _pod("pod-mesh-child", CHILD_V6, startup="sleep", colocate="pod-mesh-root")
    v6_by_name = {"pod-mesh-root": str(POD_V6), "pod-mesh-child": str(CHILD_V6)}

    ctl.save_local_owned_epoch("pod-mesh-root", 2, 0)
    (state_dir / "paused" / "pod-mesh-root").write_text(str(POD_V6), encoding="utf-8")
    (state_dir / "paused" / "pod-mesh-child").write_text(str(CHILD_V6), encoding="utf-8")

    monkeypatch.setattr(ctl, "_resolve_unit_v6", lambda u: v6_by_name[u])
    monkeypatch.setattr(ctl, "_resolve_bundle_members", lambda _u: [root, child])
    monkeypatch.setattr(ctl, "_outer_unit_active", lambda _u: False)
    monkeypatch.setattr(ctl, "is_unit_failed_locally", lambda _u: False)
    monkeypatch.setattr(ctl, "_read_unit_timeout_stop_sec", lambda _u: 30)
    monkeypatch.setattr(ctl, "cmd_notify", lambda *_a, **_kw: None)
    monkeypatch.setattr(
        ctl.subprocess,
        "run",
        lambda *_a, **_kw: type("P", (), {"returncode": 0, "stdout": ""})(),
    )

    ctl.cmd_evict(evict_target, sticky=False)
    assert (state_dir / "auto-unevict" / "pod-mesh-root").read_text(encoding="utf-8").strip() == (
        f"{POD_V6} 2 owner paused"
    )
    assert (state_dir / "auto-unevict" / "pod-mesh-child").read_text(encoding="utf-8").strip() == (
        f"{CHILD_V6} 2 owner paused"
    )

    # Peer N1 takes over sleeping BindsTo bundle at OWNED_PAUSED(3 > 2): both members auto-unevict!
    root_ev = _pod("pod-mesh-root", POD_V6, startup="sleep", masked=(evict_target == "pod-mesh-root"))
    child_ev = _pod(
        "pod-mesh-child",
        CHILD_V6,
        startup="sleep",
        colocate="pod-mesh-root",
        masked=(evict_target == "pod-mesh-child"),
    )
    rules_peer_paused = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + _eligible(CHILD_V6, [N1, N2])
        + [
            _pod_rule(
                POD_V6 if evict_target == "pod-mesh-root" else CHILD_V6,
                N0,
                ctl.PodWireState.VETOED,
                slot=0,
                epoch=2,
            ),
            _pod_rule(POD_V6, N1, ctl.PodWireState.OWNED_PAUSED, slot=1, epoch=3),
            _pod_rule(CHILD_V6, N1, ctl.PodWireState.OWNED_PAUSED, slot=1, epoch=3),
        ]
    )
    timing = ctl.TimingConfig()
    st = ctl.ReconcilerState(evict_epochs={"pod-mesh-root": 2, "pod-mesh-child": 2})

    # Even if only the single evicted member is passed in paused_auto_unevict_units, bundle-wide
    # recognition ensures multi-member BindsTo sleeping bundles cleanly auto-unevict.
    p_single_marker = ctl.compute_reconcile_plan(
        N0,
        ANCHORS,
        rules_peer_paused,
        [root_ev, child_ev],
        st,
        1_000,
        timing,
        node_slots=NODE_SLOTS,
        auto_unevict_units={evict_target},
        paused_auto_unevict_units={evict_target},
        owner_auto_unevict_units={evict_target},
        evict_epochs={evict_target: 2},
        active_units=set(),
    )
    assert p_single_marker.auto_unevict_units == [evict_target]

    # Epoch-reset amnesia on sleeping BindsTo bundle: peer N1 at OWNED_PAUSED(1) with 2-of-3 grants
    # on root.v6 auto-unevicts all members!
    rules_peer_paused_reset = (
        _base_hosts([N0, N1, N2])
        + _eligible(POD_V6, [N1, N2])
        + _eligible(CHILD_V6, [N1, N2])
        + [
            _pod_rule(POD_V6, N1, ctl.PodWireState.OWNED_PAUSED, slot=1, epoch=1),
            _pod_rule(CHILD_V6, N1, ctl.PodWireState.OWNED_PAUSED, slot=1, epoch=1),
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=1, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=1, epoch=1),
        ]
    )
    p_reset = ctl.compute_reconcile_plan(
        N0,
        ANCHORS,
        rules_peer_paused_reset,
        [root_ev, child_ev],
        st,
        1_500,
        timing,
        node_slots=NODE_SLOTS,
        auto_unevict_units={"pod-mesh-root", "pod-mesh-child"},
        paused_auto_unevict_units={"pod-mesh-root", "pod-mesh-child"},
        owner_auto_unevict_units={"pod-mesh-root", "pod-mesh-child"},
        evict_epochs={"pod-mesh-root": 2, "pod-mesh-child": 2},
        active_units=set(),
    )
    assert p_reset.auto_unevict_units == ["pod-mesh-root", "pod-mesh-child"]

    # End-to-end reconcile_once clears both auto-unevict marker files
    monkeypatch.setattr(ctl, "_fetch_bgpd_outputs", lambda *_a, **_kw: ({}, rules_peer_paused))
    monkeypatch.setattr(ctl, "discover_all_mesh_pods", lambda: [root_ev, child_ev])
    monkeypatch.setattr(ctl, "_list_active_mesh_units", lambda: set())
    unvetoed: list[str] = []
    monkeypatch.setattr(
        ctl, "cmd_notify", lambda act, unit, *_a, **_kw: unvetoed.append(unit) if act == "unveto" else None
    )
    ctl.reconcile_once(ctl.ReconcilerState())
    assert not (state_dir / "auto-unevict" / "pod-mesh-root").exists()
    assert not (state_dir / "auto-unevict" / "pod-mesh-child").exists()
    assert set(unvetoed) == {"pod-mesh-root", "pod-mesh-child"}

    # Sticky evict and manual unevict both clean up non-vetoed sibling marker
    monkeypatch.setattr(ctl, "cmd_notify", lambda *_a, **_kw: None)
    ctl.cmd_evict(evict_target, sticky=False)
    assert (state_dir / "auto-unevict" / "pod-mesh-root").exists()
    assert (state_dir / "auto-unevict" / "pod-mesh-child").exists()
    ctl.cmd_evict(evict_target, sticky=True)
    assert not (state_dir / "auto-unevict" / "pod-mesh-root").exists()
    assert not (state_dir / "auto-unevict" / "pod-mesh-child").exists()

    ctl.cmd_evict(evict_target, sticky=False)
    ctl.cmd_unevict(evict_target)
    assert not (state_dir / "auto-unevict" / "pod-mesh-root").exists()
    assert not (state_dir / "auto-unevict" / "pod-mesh-child").exists()

    # Negative: if any bundle member is active (not sleeping), cmd_evict writes 'owner' only
    # (never 'paused') and does not create a sibling auto-unevict marker.
    other_member = "pod-mesh-child" if evict_target == "pod-mesh-root" else "pod-mesh-root"
    monkeypatch.setattr(ctl, "_outer_unit_active", lambda u: u == other_member)
    ctl.cmd_evict(evict_target, sticky=False)
    assert (state_dir / "auto-unevict" / evict_target).read_text(encoding="utf-8").strip() == (
        f"{v6_by_name[evict_target]} 2 owner"
    )
    assert not (state_dir / "auto-unevict" / other_member).exists()


# ---------------------------------------------------------------------------
# 12. v0.4.2 multi-pod Conflicts=, capacity, Pass-1 echo-window, & orphan recovery
# ---------------------------------------------------------------------------

def test_v042_hs02_conflicts_t0_t1_preventive_reservation_and_reactive_release(
    tmp_path: Path, monkeypatch
):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N2}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    nat0_v6 = IPv6Address("2001:db8:30::640")
    nat1_v6 = IPv6Address("2001:db8:30::641")
    nat0 = _pod("pod-mesh-nat64-0", nat0_v6, conflicts=("pod-mesh-nat64-1",))
    nat1 = _pod("pod-mesh-nat64-1", nat1_v6, conflicts=("pod-mesh-nat64-0",))
    timing = ctl.TimingConfig()

    # hs-02 (N2) has strictly highest headroom so it wins nat64-0 first
    hosts = [_host_ready(N0, 256, 200), _host_ready(N1, 256, 200), _host_ready(N2, 512, 400)]
    base_rules = hosts + _eligible(nat0_v6) + _eligible(nat1_v6)

    # T0 on hs-02: claims & self-grants nat64-0 only; skips nat64-1 due to Conflicts=
    st_n2 = ctl.ReconcilerState()
    p_t0 = ctl.compute_reconcile_plan(
        N2, ANCHORS, base_rules, [nat0, nat1], st_n2, 1_000, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert ("claim", "pod-mesh-nat64-0:2:1") in p_t0.notify_actions
    assert ("grant", "pod-mesh-nat64-0:2:1") in p_t0.notify_actions
    assert not any("nat64-1" in t and a in ("claim", "grant") for a, t in p_t0.notify_actions)

    # T1 on hs-02 (BMP echoed CLAIM_INTENT + CLAIM_GRANT for nat64-0, NOT yet 2-of-3 owned):
    # Preventive Pass-2 reservation MUST still reserve hs-02 for nat64-0 so hs-02 does NOT claim/grant nat64-1!
    rules_t1 = base_rules + [
        _pod_rule(nat0_v6, N2, ctl.PodWireState.CLAIM_INTENT, slot=2, epoch=1),
        _pod_rule(nat0_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
    ]
    p_t1 = ctl.compute_reconcile_plan(
        N2, ANCHORS, rules_t1, [nat0, nat1], st_n2, 1_050, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert not any("nat64-1" in t and a in ("claim", "grant") for a, t in p_t1.notify_actions)
    assert "pod-mesh-nat64-1" not in st_n2.claiming_epochs
    assert "pod-mesh-nat64-1" not in st_n2.persisted_grants

    # Peer hs-00 (N0) already granted (2, 1) for nat64-0 -> T1 on hs-00 ALSO reserves N2 via
    # persisted_grants and immediately claims+grants nat64-1 for N0 instead of waiting on N2!
    st_n0 = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-nat64-0": (2, 1)},
        advertised_grants={"pod-mesh-nat64-0": (2, 1)},
    )
    rules_t1_n0 = rules_t1 + [
        _pod_rule(nat0_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
    ]
    p_n0 = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_t1_n0, [nat0, nat1], st_n0, 1_050, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert ("claim", "pod-mesh-nat64-1:0:1") in p_n0.notify_actions
    assert ("grant", "pod-mesh-nat64-1:0:1") in p_n0.notify_actions

    # Async BGP reactive path: suppose hs-02 STILL ended up holding claims + grants for BOTH
    # nat64-0 and nat64-1 at epoch 1 (including an un-echoed local persisted self-grant for nat64-1).
    # Once nat64-0 is owned on hs-02, hs-02 MUST cancel nat64-1's claim and emit RELEASED(2, 1) at 0 ms!
    st_n2_async = ctl.ReconcilerState(
        owned_epochs={"pod-mesh-nat64-0": 1},
        claiming_epochs={"pod-mesh-nat64-1": 1},
        persisted_grants={"pod-mesh-nat64-0": (2, 1), "pod-mesh-nat64-1": (2, 1)},
        advertised_grants={"pod-mesh-nat64-0": (2, 1), "pod-mesh-nat64-1": (2, 1)},
    )
    rules_async_un_echoed = base_rules + [
        _pod_rule(nat0_v6, N2, ctl.PodWireState.OWNED_RUNNING, slot=2, epoch=1),
        _pod_rule(nat0_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
        _pod_rule(nat0_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
        # nat64-1 self-grant is ONLY in persisted_grants (un-echoed in gv_r!)
        _pod_rule(nat1_v6, N2, ctl.PodWireState.CLAIM_INTENT, slot=2, epoch=1),
    ]
    p_rel = ctl.compute_reconcile_plan(
        N2, ANCHORS, rules_async_un_echoed, [nat0, nat1], st_n2_async, 2_000, timing,
        node_slots=NODE_SLOTS, active_units={"pod-mesh-nat64-0"},
    )
    assert ("unclaim", "pod-mesh-nat64-1") in p_rel.notify_actions
    assert ("release", "pod-mesh-nat64-1:2:1") in p_rel.notify_actions
    assert "pod-mesh-nat64-1" not in st_n2_async.claiming_epochs
    assert st_n2_async.released_epochs["pod-mesh-nat64-1"] == 1

    # Also verify un-echoed own_pg_ep is released in my_claim_ep == 0 path when stopped!
    st_n2_nocl = ctl.ReconcilerState(
        owned_epochs={"pod-mesh-nat64-0": 1},
        persisted_grants={"pod-mesh-nat64-0": (2, 1), "pod-mesh-nat64-1": (2, 1)},
        advertised_grants={"pod-mesh-nat64-0": (2, 1), "pod-mesh-nat64-1": (2, 1)},
    )
    rules_nocl = base_rules + [
        _pod_rule(nat0_v6, N2, ctl.PodWireState.OWNED_RUNNING, slot=2, epoch=1),
        _pod_rule(nat0_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
        _pod_rule(nat0_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
    ]
    p_rel_nocl = ctl.compute_reconcile_plan(
        N2, ANCHORS, rules_nocl, [nat0, nat1], st_n2_nocl, 2_100, timing,
        node_slots=NODE_SLOTS, active_units={"pod-mesh-nat64-0"},
    )
    assert ("release", "pod-mesh-nat64-1:2:1") in p_rel_nocl.notify_actions

    # Trap A safety check: BEFORE hs-02's RELEASED(2, 1) arrives, peer anchor N0 holding (2, 1)
    # for nat64-1 MUST NOT revoke or advance at 0 ms just because nat64-0 is on N2!
    st_n0_trapa = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-nat64-0": (2, 1), "pod-mesh-nat64-1": (2, 1)},
        advertised_grants={"pod-mesh-nat64-0": (2, 1), "pod-mesh-nat64-1": (2, 1)},
    )
    rules_before_rel = rules_nocl + [
        _pod_rule(nat1_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
        _pod_rule(nat1_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
    ]
    p_trapa = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_before_rel, [nat0, nat1], st_n0_trapa, 2_200, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert not any(a in ("ungrant", "grant") and "nat64-1" in t for a, t in p_trapa.notify_actions)
    assert "pod-mesh-nat64-1" not in st_n0_trapa.grant_hold_ms
    assert st_n0_trapa.persisted_grants["pod-mesh-nat64-1"] == (2, 1)

    # Once hs-02's RELEASED(nat64-1, 2, 1) arrives, peer N0 advances at 0 ms to epoch 2 on N0!
    rules_after_rel = rules_before_rel + [
        _pod_rule(nat1_v6, N2, ctl.PodWireState.RELEASED, slot=2, epoch=1),
    ]
    p_adv = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_after_rel, [nat0, nat1], st_n0_trapa, 2_250, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert ("claim", "pod-mesh-nat64-1:0:2") in p_adv.notify_actions
    assert ("grant", "pod-mesh-nat64-1:0:2") in p_adv.notify_actions
    assert st_n0_trapa.persisted_grants["pod-mesh-nat64-1"] == (0, 2)


def test_v042_spoke_hs04_conflicts_preventive_and_reactive_release(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N3}", f"POD_MESH_NODES={N0},{N1},{N2},{N3}"],
    )
    nat0_v6 = IPv6Address("2001:db8:30::642")
    nat1_v6 = IPv6Address("2001:db8:30::643")
    nat0 = _pod("pod-mesh-nat64-0", nat0_v6, conflicts=("pod-mesh-nat64-1",))
    nat1 = _pod("pod-mesh-nat64-1", nat1_v6, conflicts=("pod-mesh-nat64-0",))
    timing = ctl.TimingConfig()

    # Non-anchor spoke N3 (hs-04) has highest headroom
    hosts = [
        _host_ready(N0, 256, 200),
        _host_ready(N1, 256, 200),
        _host_ready(N2, 256, 200),
        _host_ready(N3, 512, 400),
    ]
    base_rules = hosts + _eligible(nat0_v6, [N0, N1, N2, N3]) + _eligible(nat1_v6, [N0, N1, N2, N3])

    # T0 -> T1 on spoke N3: active local claim on nat64-0 reserves N3 across T1
    st_n3 = ctl.ReconcilerState()
    p0 = ctl.compute_reconcile_plan(
        N3, ANCHORS, base_rules, [nat0, nat1], st_n3, 1_000, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert ("claim", "pod-mesh-nat64-0:3:1") in p0.notify_actions
    assert not any("nat64-1" in t and a == "claim" for a, t in p0.notify_actions)

    rules_t1 = base_rules + [
        _pod_rule(nat0_v6, N3, ctl.PodWireState.CLAIM_INTENT, slot=3, epoch=1),
    ]
    p1 = ctl.compute_reconcile_plan(
        N3, ANCHORS, rules_t1, [nat0, nat1], st_n3, 1_050, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert not any("nat64-1" in t and a == "claim" for a, t in p1.notify_actions)

    # Even with a fresh ReconcilerState (empty claiming_epochs), wire-echoed CLAIM_INTENT(3, 1)
    # still reserves N3 in Pass 2 so N3 does NOT claim conflicting nat64-1!
    st_n3_fresh = ctl.ReconcilerState()
    p1_fresh = ctl.compute_reconcile_plan(
        N3, ANCHORS, rules_t1, [nat0, nat1], st_n3_fresh, 1_100, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert not any("nat64-1" in t and a == "claim" for a, t in p1_fresh.notify_actions)

    # Async double-grant scenario: {N0, N2} granted spoke N3 for BOTH nat64-0 and nat64-1 at epoch 1.
    # On T2: nat64-0 promotes on N3, and nat64-1 MUST immediately cancel claim & emit RELEASED(3, 1)!
    st_n3_dbl = ctl.ReconcilerState(
        claiming_epochs={"pod-mesh-nat64-0": 1, "pod-mesh-nat64-1": 1},
    )
    rules_dbl = base_rules + [
        _pod_rule(nat0_v6, N3, ctl.PodWireState.CLAIM_INTENT, slot=3, epoch=1),
        _pod_rule(nat0_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=3, epoch=1),
        _pod_rule(nat0_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=3, epoch=1),
        _pod_rule(nat1_v6, N3, ctl.PodWireState.CLAIM_INTENT, slot=3, epoch=1),
        _pod_rule(nat1_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=3, epoch=1),
        _pod_rule(nat1_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=3, epoch=1),
    ]
    p2 = ctl.compute_reconcile_plan(
        N3, ANCHORS, rules_dbl, [nat0, nat1], st_n3_dbl, 2_000, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert ("announce", "pod-mesh-nat64-0:3:1") in p2.notify_actions
    assert not any(a == "announce" and "nat64-1" in t for a, t in p2.notify_actions)
    assert ("unclaim", "pod-mesh-nat64-1") in p2.notify_actions
    assert ("release", "pod-mesh-nat64-1:3:1") in p2.notify_actions
    assert st_n3_dbl.released_epochs["pod-mesh-nat64-1"] == 1
    assert "pod-mesh-nat64-1" not in st_n3_dbl.claiming_epochs


def test_v042_promote_pod_capacity_overcommit_guard_and_exact_fit(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N2}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    poda_v6 = IPv6Address("2001:db8:30::701")
    podb_v6 = IPv6Address("2001:db8:30::702")
    poda = _pod("pod-mesh-a", poda_v6, req_mem_16m=32, req_cpu_pct=100)
    podb = _pod("pod-mesh-b", podb_v6, req_mem_16m=32, req_cpu_pct=100)
    timing = ctl.TimingConfig()

    # N2 has 48 mem / 150 cpu: enough for ONE pod (32/100), NOT two (64/200)!
    hosts = [_host_ready(N0, 48, 150), _host_ready(N1, 48, 150), _host_ready(N2, 48, 150)]
    rules = (
        hosts
        + _eligible(poda_v6)
        + _eligible(podb_v6)
        + [
            _pod_rule(poda_v6, N2, ctl.PodWireState.CLAIM_INTENT, slot=2, epoch=1),
            _pod_rule(poda_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
            _pod_rule(poda_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
            _pod_rule(podb_v6, N2, ctl.PodWireState.CLAIM_INTENT, slot=2, epoch=1),
            _pod_rule(podb_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
            _pod_rule(podb_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
        ]
    )
    st = ctl.ReconcilerState(
        claiming_epochs={"pod-mesh-a": 1, "pod-mesh-b": 1},
        persisted_grants={"pod-mesh-a": (2, 1), "pod-mesh-b": (2, 1)},
        advertised_grants={"pod-mesh-a": (2, 1), "pod-mesh-b": (2, 1)},
    )
    p = ctl.compute_reconcile_plan(
        N2, ANCHORS, rules, [poda, podb], st, 1_000, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    # pod-mesh-a promotes; pod-mesh-b MUST NOT overcommit capacity, and MUST emit RELEASED(2, 1)!
    assert ("announce", "pod-mesh-a:2:1") in p.notify_actions
    assert not any(a == "announce" and "pod-mesh-b" in t for a, t in p.notify_actions)
    assert ("unclaim", "pod-mesh-b") in p.notify_actions
    assert ("release", "pod-mesh-b:2:1") in p.notify_actions
    assert st.released_epochs["pod-mesh-b"] == 1
    assert "pod-mesh-b" not in st.owned_epochs

    # Exact-fit guard: N2 has exact capacity (32/100) for pod-mesh-a, holds 2-of-3 grants
    # from {N0, N1}, and AnchorDoGrant casts N2's own grant on the SAME tick as PromotePod.
    # self_can_host computed before AnchorDoGrant deduction MUST allow PromotePod to succeed!
    hosts_exact = [_host_ready(N0, 32, 100), _host_ready(N1, 32, 100), _host_ready(N2, 32, 100)]
    rules_exact = (
        hosts_exact
        + _eligible(poda_v6)
        + [
            _pod_rule(poda_v6, N2, ctl.PodWireState.CLAIM_INTENT, slot=2, epoch=1),
            _pod_rule(poda_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
            _pod_rule(poda_v6, N1, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
        ]
    )
    st_exact = ctl.ReconcilerState(claiming_epochs={"pod-mesh-a": 1})
    p_exact = ctl.compute_reconcile_plan(
        N2, ANCHORS, rules_exact, [poda], st_exact, 2_000, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert ("announce", "pod-mesh-a:2:1") in p_exact.notify_actions
    assert not any(a == "release" for a, _ in p_exact.notify_actions)


def test_v042_pass1_echo_window_and_fenced_bundle_stopping_reservation(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N2}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    nat0_v6 = IPv6Address("2001:db8:30::710")
    nat1_v6 = IPv6Address("2001:db8:30::711")
    big_v6 = IPv6Address("2001:db8:30::712")
    nat0 = _pod("pod-mesh-nat64-0", nat0_v6, req_mem_16m=32, req_cpu_pct=100, conflicts=("pod-mesh-nat64-1",))
    nat1 = _pod("pod-mesh-nat64-1", nat1_v6, req_mem_16m=16, req_cpu_pct=50, conflicts=("pod-mesh-nat64-0",))
    big = _pod("pod-mesh-big", big_v6, req_mem_16m=32, req_cpu_pct=100)
    timing = ctl.TimingConfig(lease_ms=4_000)

    # 1. Pre-active_units / pre-BMP-echo window (T3 right after T2 PromotePod of active nat64-0):
    #    owned_epochs["pod-mesh-nat64-0"] == 1, active_units == set(), OWNED_RUNNING not echoed yet.
    #    nat64-1 ALSO has 2-of-3 grants on N2!
    #    Pass 1 MUST preserve nat64-0 (no spurious stop!) AND block nat64-1 from double-promoting!
    hosts = [_host_ready(N0, 48, 150), _host_ready(N1, 48, 150), _host_ready(N2, 48, 150)]
    rules_t3 = (
        hosts
        + _eligible(nat0_v6)
        + _eligible(nat1_v6)
        + [
            _pod_rule(nat0_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
            _pod_rule(nat0_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
            _pod_rule(nat1_v6, N2, ctl.PodWireState.CLAIM_INTENT, slot=2, epoch=1),
            _pod_rule(nat1_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
            _pod_rule(nat1_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
        ]
    )
    st_t3 = ctl.ReconcilerState(
        owned_epochs={"pod-mesh-nat64-0": 1},
        claiming_epochs={"pod-mesh-nat64-1": 1},
        persisted_grants={"pod-mesh-nat64-0": (2, 1), "pod-mesh-nat64-1": (2, 1)},
        advertised_grants={"pod-mesh-nat64-0": (2, 1), "pod-mesh-nat64-1": (2, 1)},
    )
    p_t3 = ctl.compute_reconcile_plan(
        N2, ANCHORS, rules_t3, [nat0, nat1], st_t3, 1_000, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    sd_t3 = {u: a for a, u in p_t3.systemd_actions}
    assert sd_t3["mesh-elect@pod-mesh-nat64-0.target"] == "start"
    assert sd_t3["mesh-elect@pod-mesh-nat64-1.target"] == "stop"
    assert not any(a == "announce" and "nat64-1" in t for a, t in p_t3.notify_actions)
    assert ("release", "pod-mesh-nat64-1:2:1") in p_t3.notify_actions

    # 2. Stopping fenced_bundle_ids reservation:
    #    nat64-0 lost its 2-of-3 grant majority and lease expired -> Pass 0 fences nat64-0 while
    #    pod-mesh-nat64-0 is STILL in active_units (shutting down).
    #    Pass 1 MUST reserve N2's Conflicts= slot and 32/100 capacity so NEITHER conflicting nat64-1
    #    NOR capacity-competing pod-mesh-big promotes onto N2 while nat64-0 is still stopping!
    rules_fencing = (
        hosts
        + _eligible(nat0_v6)
        + _eligible(nat1_v6)
        + _eligible(big_v6)
        + [
            # nat64-0 only has 1-of-3 grant -> loses lease -> fenced in Pass 0
            _pod_rule(nat0_v6, N2, ctl.PodWireState.OWNED_RUNNING, slot=2, epoch=1),
            _pod_rule(nat0_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
            # nat64-1 and big both have 2-of-3 grants on N2
            _pod_rule(nat1_v6, N2, ctl.PodWireState.CLAIM_INTENT, slot=2, epoch=1),
            _pod_rule(nat1_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
            _pod_rule(nat1_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
            _pod_rule(big_v6, N2, ctl.PodWireState.CLAIM_INTENT, slot=2, epoch=1),
            _pod_rule(big_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
            _pod_rule(big_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
        ]
    )
    st_fence = ctl.ReconcilerState(
        owned_epochs={"pod-mesh-nat64-0": 1},
        bundle_lease_lost_ms={"pod-mesh-nat64-0": 1_000},
        claiming_epochs={"pod-mesh-nat64-1": 1, "pod-mesh-big": 1},
        persisted_grants={
            "pod-mesh-nat64-0": (2, 1),
            "pod-mesh-nat64-1": (2, 1),
            "pod-mesh-big": (2, 1),
        },
        advertised_grants={
            "pod-mesh-nat64-0": (2, 1),
            "pod-mesh-nat64-1": (2, 1),
            "pod-mesh-big": (2, 1),
        },
    )
    p_fence = ctl.compute_reconcile_plan(
        N2, ANCHORS, rules_fencing, [nat0, nat1, big], st_fence, 5_000, timing,
        node_slots=NODE_SLOTS, active_units={"pod-mesh-nat64-0"},
    )
    assert "pod-mesh-nat64-0" in p_fence.fence_units
    sd_f = {u: a for a, u in p_fence.systemd_actions}
    assert sd_f["mesh-elect@pod-mesh-nat64-0.target"] == "stop"
    assert sd_f["mesh-elect@pod-mesh-nat64-1.target"] == "stop"
    assert sd_f["mesh-elect@pod-mesh-big.target"] == "stop"
    assert not any(a == "announce" for a, _ in p_fence.notify_actions)


def test_v042_static_pod_capacity_jitter_never_kills_running_pod(tmp_path: Path, monkeypatch):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N2}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    poda_v6 = IPv6Address("2001:db8:30::720")
    poda = _pod("pod-mesh-a", poda_v6, req_mem_16m=64, req_cpu_pct=150)
    timing = ctl.TimingConfig()

    # N2's advertised HOST_CAPACITY temporarily dips below pod-mesh-a's 64/150 due to a static pod,
    # while pod-mesh-a is ALREADY running on N2!
    hosts_jitter = [_host_ready(N0, 256, 200), _host_ready(N1, 256, 200), _host_ready(N2, 32, 50)]
    rules_running = (
        hosts_jitter
        + _eligible(poda_v6)
        + [
            _pod_rule(poda_v6, N2, ctl.PodWireState.OWNED_RUNNING, slot=2, epoch=1),
            _pod_rule(poda_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
            _pod_rule(poda_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
        ]
    )
    st_n2 = ctl.ReconcilerState(
        owned_epochs={"pod-mesh-a": 1},
        persisted_grants={"pod-mesh-a": (2, 1)},
        advertised_grants={"pod-mesh-a": (2, 1)},
    )
    p_n2 = ctl.compute_reconcile_plan(
        N2, ANCHORS, rules_running, [poda], st_n2, 1_000, timing,
        node_slots=NODE_SLOTS, active_units={"pod-mesh-a"},
    )
    sd_n2 = {u: a for a, u in p_n2.systemd_actions}
    assert sd_n2["mesh-elect@pod-mesh-a.target"] == "start"
    assert not any(a in ("withdraw", "release") for a, _ in p_n2.notify_actions)
    assert p_n2.fence_units == []

    # Peer anchor N0 ALSO MUST NOT withdraw CLAIM_GRANT(2, 1) on capacity jitter (even if
    # OWNED_RUNNING has not echoed yet)!
    rules_pre_echo_jitter = (
        hosts_jitter
        + _eligible(poda_v6)
        + [
            _pod_rule(poda_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
            _pod_rule(poda_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
        ]
    )
    st_n0 = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-a": (2, 1)},
        advertised_grants={"pod-mesh-a": (2, 1)},
    )
    p_n0 = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_pre_echo_jitter, [poda], st_n0, 1_000, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert not any(a in ("ungrant", "grant") for a, _ in p_n0.notify_actions)
    assert "pod-mesh-a" not in st_n0.grant_hold_ms
    assert "pod-mesh-a" not in st_n0.grant_pin_ms


def test_v042_uninstalled_unit_orphan_sweep_and_bracketed_v6_notify(tmp_path: Path, monkeypatch):
    state_dir, _ = _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N2}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    ctl._ensure_state_dirs()
    orphan_v6 = IPv6Address("2001:db8:30::730")
    claimed_v6 = IPv6Address("2001:db8:30::731")
    owned_v6 = IPv6Address("2001:db8:30::732")
    timing = ctl.TimingConfig()

    # 1. Uninstalled unit present only in RIB (live CLAIM_GRANT for my_slot=2 + ELIGIBLE + CLAIM_INTENT),
    #    absent from discovered pods=[].
    rules_orphan = (
        _base_hosts([N0, N1, N2])
        + [
            _pod_rule(orphan_v6, N2, ctl.PodWireState.ELIGIBLE),
            _pod_rule(orphan_v6, N2, ctl.PodWireState.CLAIM_INTENT, slot=2, epoch=3),
            _pod_rule(orphan_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=3),
            # Still-owned uninstalled unit (raw_owned_srcs contains N2) MUST NOT be prematurely released!
            _pod_rule(owned_v6, N2, ctl.PodWireState.OWNED_RUNNING, slot=2, epoch=4),
            _pod_rule(owned_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=4),
        ]
    )
    # Also an uninstalled unit still in state.claiming_epochs with triple-format state file on disk
    (state_dir / "claiming" / "pod-mesh-removed").write_text(
        f"{claimed_v6} 2 2", encoding="utf-8"
    )
    st = ctl.ReconcilerState(claiming_epochs={"pod-mesh-removed": 2})
    p = ctl.compute_reconcile_plan(
        N2, ANCHORS, rules_orphan, [], st, 1_000, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert ("release", "pod-mesh-removed:2:2") in p.notify_actions
    assert ("unclaim", "pod-mesh-removed") in p.notify_actions
    assert p.notify_actions.index(("release", "pod-mesh-removed:2:2")) < p.notify_actions.index(
        ("unclaim", "pod-mesh-removed")
    )
    assert "pod-mesh-removed" not in st.claiming_epochs
    assert ("ineligible", f"[{orphan_v6}]") in p.notify_actions
    assert ("release", f"[{orphan_v6}]:2:3") in p.notify_actions
    assert ("unclaim", f"[{orphan_v6}]:2:3") in p.notify_actions
    assert not any(str(owned_v6) in t for _, t in p.notify_actions)

    # 2. Verify cmd_notify handles BOTH triple-file unit name and bracketed [<v6>]:<slot>:<epoch> cleanly!
    dgrams: list[str] = []
    monkeypatch.setattr(ctl, "_send_notify_dgram", dgrams.append)
    for act, target in p.notify_actions:
        ctl.cmd_notify(act, target)
    assert f"release pod-mesh-removed {claimed_v6} 2 2" in dgrams
    assert f"unclaim pod-mesh-removed {claimed_v6} 2 2" in dgrams
    assert f"ineligible [{orphan_v6}] {orphan_v6}" in dgrams
    assert f"release [{orphan_v6}] {orphan_v6} 2 3" in dgrams
    assert f"unclaim [{orphan_v6}] {orphan_v6} 2 3" in dgrams
    assert (state_dir / "released" / f"[{orphan_v6}]").read_text(encoding="utf-8").strip() == (
        f"{orphan_v6} 2 3"
    )
    assert (state_dir / "released" / "pod-mesh-removed").read_text(encoding="utf-8").strip() == (
        f"{claimed_v6} 2 2"
    )

    # 3. Once all 3 live anchors move to another slot, orphan RELEASED is GC'd cleanly via unrelease
    #    and bracketed [<v6>] unrelease/unclaim also unlink any unit-named state files for that v6!
    rules_orphan_gc = _base_hosts([N0, N1, N2]) + [
        _pod_rule(orphan_v6, N2, ctl.PodWireState.RELEASED, slot=2, epoch=3),
        _pod_rule(orphan_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=4),
        _pod_rule(orphan_v6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=4),
        _pod_rule(orphan_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=4),
        _pod_rule(claimed_v6, N2, ctl.PodWireState.RELEASED, slot=2, epoch=2),
        _pod_rule(claimed_v6, N0, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=3),
        _pod_rule(claimed_v6, N1, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=3),
        _pod_rule(claimed_v6, N2, ctl.PodWireState.CLAIM_GRANT, slot=0, epoch=3),
    ]
    p_gc = ctl.compute_reconcile_plan(
        N2, ANCHORS, rules_orphan_gc, [], st, 2_000, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert ("unrelease", f"[{orphan_v6}]:2:3") in p_gc.notify_actions
    assert ("unrelease", f"[{claimed_v6}]:2:2") in p_gc.notify_actions
    dgrams.clear()
    ctl.cmd_notify("unrelease", f"[{orphan_v6}]:2:3")
    ctl.cmd_notify("unrelease", f"[{claimed_v6}]:2:2")
    assert f"unrelease [{orphan_v6}] {orphan_v6} 2 3" in dgrams
    assert f"unrelease [{claimed_v6}] {claimed_v6} 2 2" in dgrams
    assert not (state_dir / "released" / f"[{orphan_v6}]").exists()
    assert not (state_dir / "released" / "pod-mesh-removed").exists()

    # Post-restart stale unit-named claiming/pod-mesh-removed is also unlinked by bracketed unclaim
    (state_dir / "claiming" / "pod-mesh-removed").write_text(
        f"{claimed_v6} 2 2", encoding="utf-8"
    )
    dgrams.clear()
    ctl.cmd_notify("unclaim", f"[{claimed_v6}]:2:2")
    assert dgrams == [f"unclaim [{claimed_v6}] {claimed_v6} 2 2"]
    assert not (state_dir / "claiming" / "pod-mesh-removed").exists()


@pytest.mark.parametrize("reason", ["dropped_eligible", "vetoed", "drained"])
def test_v042_anchor_withdraw_takeover_hold_fallback_on_ineligible_grantee(
    tmp_path: Path, monkeypatch, reason: str
):
    _setup_bgp_unit(
        tmp_path,
        monkeypatch,
        [f"POD_MESH_SELF_V6={N0}", f"POD_MESH_NODES={N0},{N1},{N2}"],
    )
    pod = _pod()
    timing = ctl.TimingConfig(
        lease_ms=4_000, fence_stop_ms=5_000, takeover_hold_ms=18_000, grant_pin_grace_ms=0
    )

    # Silent/older peer N2 holds grant (2, 1) (not act_own) and loses eligibility WITHOUT emitting RELEASED.
    if reason == "dropped_eligible":
        hosts = _base_hosts([N0, N1, N2])
        elig = _eligible(POD_V6, [N0, N1])
        extra: list[ctl.FlowSpecRule] = []
    elif reason == "vetoed":
        hosts = _base_hosts([N0, N1, N2])
        elig = _eligible(POD_V6, [N0, N1, N2])
        extra = [_pod_rule(POD_V6, N2, ctl.PodWireState.VETOED, slot=2, epoch=1)]
    else:
        hosts = [_host_ready(N0), _host_ready(N1), _host_drained(N2)]
        elig = _eligible(POD_V6, [N0, N1, N2])
        extra = []

    rules_inelig = (
        hosts
        + elig
        + extra
        + [
            _pod_rule(POD_V6, N0, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_GRANT, slot=2, epoch=1),
            _pod_rule(POD_V6, N1, ctl.PodWireState.CLAIM_INTENT, slot=1, epoch=2),
        ]
    )
    st = ctl.ReconcilerState(
        persisted_grants={"pod-mesh-app": (2, 1)},
        advertised_grants={"pod-mesh-app": (2, 1)},
    )

    # t=1000: MUST withdraw CLAIM_GRANT and start full TAKEOVER_HOLD — NEVER 0 ms advance/grant!
    p0 = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_inelig, [pod], st, 1_000, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert ("ungrant", "pod-mesh-app") in p0.notify_actions
    assert not any(a == "grant" for a, _ in p0.notify_actions)
    assert st.grant_hold_ms["pod-mesh-app"] == 1_000

    # t=18999 (1 ms before TAKEOVER_HOLD expiry): still held, MUST NOT grant!
    rules_after_ungrant = [
        r for r in rules_inelig if not (r.src == N0 and r.state == ctl.PodWireState.CLAIM_GRANT)
    ]
    p_mid = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_after_ungrant, [pod], st, 18_999, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert not any(a == "grant" for a, _ in p_mid.notify_actions)

    # t=19000 (full TAKEOVER_HOLD elapsed): safely advances to epoch 2 and grants N1!
    p_go = ctl.compute_reconcile_plan(
        N0, ANCHORS, rules_after_ungrant, [pod], st, 19_000, timing,
        node_slots=NODE_SLOTS, active_units=set(),
    )
    assert ("grant", "pod-mesh-app:1:2") in p_go.notify_actions
    assert st.persisted_grants["pod-mesh-app"] == (1, 2)

