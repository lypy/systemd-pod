Name:           systemd-pod
Version:        0.5.0
Release:        1%{?dist}
Summary:        OCI-compatible, rkt-style pod runtime built on systemd and systemd-nspawn
License:        Apache-2.0
URL:            https://github.com/lypy/systemd-pod
Source0:        %{url}/archive/v%{version}/%{name}-%{version}.tar.gz
BuildArch:      noarch

Requires:       systemd-container >= 252
Requires:       attr
Requires:       e2fsprogs
Requires:       iproute
Requires:       util-linux
Requires:       gawk
Requires:       coreutils
Requires:       findutils
Requires:       sed
Requires:       procps-ng

Recommends:     skopeo
Recommends:     umoci
Recommends:     jq
Recommends:     python3
Recommends:     debootstrap

%description
OCI-compatible, rkt-style pod runtime built directly on systemd and systemd-nspawn.
Includes pod-runtime, optional MP-BGP SAFI 133 clustering helper pod-mesh-ctl,
and the pod-.service.d drop-in defaults.

%prep
%autosetup

%build
# No compilation required

%install
install -D -m 0755 host/usr/lib/systemd/pod-runtime %{buildroot}/usr/lib/systemd/pod-runtime
install -D -m 0755 host/usr/lib/systemd/pod-mesh-ctl %{buildroot}/usr/lib/systemd/pod-mesh-ctl
install -D -m 0644 host/etc/systemd/system/pod-.service.d/10-defaults.conf %{buildroot}%{_unitdir}/pod-.service.d/10-defaults.conf

%post
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload >/dev/null 2>&1 || true
fi

%postun
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1; then
    systemctl daemon-reload >/dev/null 2>&1 || true
fi

%files
%license LICENSE
%doc README.md
/usr/lib/systemd/pod-runtime
/usr/lib/systemd/pod-mesh-ctl
%dir %{_unitdir}/pod-.service.d
%{_unitdir}/pod-.service.d/10-defaults.conf

%changelog
* Wed Dec 23 2026 Elijah Charles <elijah.charles@gmail.com> - 0.5.0-1
- Implement facts-only anchorless deterministic leaderless scheduling in pod-mesh-ctl with flat cluster majority quorum, pure local sequential priority-ordered placement, and silent SETTLE_MS settling (zero anchors, epochs, CLAIM_INTENT, CLAIM_GRANT, RELEASED, or SPLIT_VOID)
- Add core switch route-reflector peering (POD_MESH_ROUTE_REFLECTORS / mesh-rr) alongside lateral mesh-peers with BGP Graceful Restart disabled on all SAFI 133 cluster sessions
- Add SAFI 1 unicast REAL_VIP interlock (ignoring host-originated WAKE_VIP paths carrying Large Community 4294967295:196:10) and uniform TAKEOVER_HOLD across all four owned sub-states and vanished eligible peers
- Add systemd WatchdogSec local fencing on mesh-bmp.service (mesh-fence-watchdog / ExecStopPost) with quorum-coupled watchdog petting, mid-WAKING cancellation on drain/evict/fence, startup stale wake-route cleanup, and epoch-free health vs voluntary auto-unevict (mesh-evict --reason health|voluntary)
- Validate both sharp timing inequalities (takeover_hold_ms fencing bound with Max(lease_ms, watchdog_ms) and settle_ms > 2 * prop_delay_ms) with updated defaults (settle=2s, prop_delay=500ms, lease=6s, watchdog=6s, fence_stop=5s, takeover_hold=24s)

* Wed Dec 23 2026 Elijah Charles <elijah.charles@gmail.com> - 0.4.2-1
- Gate PromotePod on unified local hostability (Conflicts=, remaining memory/CPU capacity, drain, and mask/fail/veto) and emit 0 ms grantee-side RELEASED(e) (including un-echoed local persisted self-grants) whenever a locally stopped claimant or grantee can no longer host a bundle
- Reserve tentative Pass-2 placement and headroom across ticks in strict (-weight, bundle_id) order for active local claims and live unreleased non-split-voided grants, preventing simultaneous multi-pod Conflicts= and capacity double-claims
- Preserve newly promoted active bundles during the Pass-1 pre-active_units echo window and reserve stopping fenced bundles against conflicting or sibling promotions
- Add grantee-side orphan sweep (with bracketed [<v6>]:<slot>:<epoch> notify target support) for uninstalled units and TAKEOVER_HOLD-guarded anchor withdrawal when a non-active grantee loses eligibility

* Wed Dec 23 2026 Elijah Charles <elijah.charles@gmail.com> - 0.4.1-1
- Adopt active-owner CLAIM_GRANT(slot, epoch) in Pass 1.5 once a rebooted or stale-epoch anchor finishes cooldown and EOR and observes a live 2-of-3 grant majority for a non-vetoed, non-drained, non-released owner, restoring 3-of-3 redundancy across rolling anchor reboots
- Record owner flag in auto-unevict state and allow evicted active owners to auto-unevict on exact-epoch 2-of-3 peer grants and GC stale RELEASED once all three live anchors grant another slot, preventing permanent masking after simultaneous 3-anchor amnesia epoch resets
- Propagate paused and owner auto-unevict markers across all members of sleeping BindsTo bundles in cmd_evict() and compute_reconcile_plan()

* Tue Dec 22 2026 Elijah Charles <elijah.charles@gmail.com> - 0.4.0-1
- Implement stateless causal BGP leaderless protocol with per-boot anchor cooldown
- Pack 31-bit monotonic epoch and 16-bit slot inside existing 54 B SAFI 133 FlowSpec NLRI (WAKING=9, RELEASED=10, SPLIT_VOID=11) and fix parse_frr_vtysh_stream key collision with order-independent max-epoch reduction
- Disable BGP Graceful Restart on SAFI 133 mesh sessions (neighbor graceful-restart-disable + omit (2,133) from BGP OPEN GR capability) and set default timers (lease=4s, fence_stop=5s, takeover_hold=18s/26s, grant_pin_grace=0s) with fencing-inequality validation
- Enforce stateless one-time per-boot anchor cooldown (takeover_hold_ms via /run/systemd-pod-mesh/anchor-boot-ready) plus peer-anchor BMP EOR wait before voting, keeping grants, split-voids, and owned-epoch strictly under /run/systemd-pod-mesh
- Enforce grant-backed 2-of-3 owner liveness, withdrawal-anchored TAKEOVER_HOLD, strict 3-way SPLIT_VOID(e), 0 ms RELEASED(e) handover (removing VOLUNTARY_HANDOVER_HOLD_MS), BindsTo all-members-stopped release, stale RELEASED GC, causal auto-unevict (READY(e' > e_evict) only), and remove new-pod quorum gate

* Tue Dec 22 2026 Elijah Charles <elijah.charles@gmail.com> - 0.3.9-1
- Stop mesh-elect@.target before runtime-masking in cmd_evict() with dynamic TimeoutStopSec stop timeout
- Add mesh-pre-withdraw helper with env, unmasked unit-file, and global config fallback plus duration logging

* Tue Dec 22 2026 Elijah Charles <elijah.charles@gmail.com> - 0.3.8-1
- Report explicit waking phase in mesh-status --json when /run/systemd-pod-mesh/waking/<unit> is present locally
- Use 1000 ms VOLUNTARY_HANDOVER_HOLD_MS on confirmed-stop voluntary handover and auto-clear evict veto after peer READY/OWNED_PAUSED (--sticky opt-out)
- Gate brand-new unowned pod claiming on quorum visibility (ELIGIBLE or VETOED)

* Fri Dec 18 2026 Elijah Charles <elijah.charles@gmail.com> - 0.3.7-1
- Support same-host lazy pod wake via pod-wake0 dummy interface in table 196 and raw OUTPUT NFLOG hook

* Sat Dec 12 2026 Elijah Charles <elijah.charles@gmail.com> - 0.3.6-1
- Match the running Stage 2 process effective UID/GID and /etc/passwd identity in cmd_enter() / pod-enter

* Mon Dec 07 2026 Elijah Charles <elijah.charles@gmail.com> - 0.3.1-1
- Fix mesh-elect@.target Upholds= stop loop by using Wants=%i.service
- Build and flush cmd_speak() initial SAFI 133 snapshot + EOR atomically before BGP OPEN

* Mon Dec 07 2026 Elijah Charles <elijah.charles@gmail.com> - 0.3.0-1
- Add socket-activated lazy pods (OWNED_PAUSED=7, POD_MESH_STARTUP=sleep, POD_MESH_WAKE_VIPS, POD_MESH_WAKE_PORTS, IdleExitPod=yes, NFLOG group 133 POD-MESH-WAKE, and make-before-break table 196 blackhole routes)
- Replace 7 time-based heuristics with event-sourced synchronisation (CLAIM_GRANT=8 anchor-quorum promotion replacing intent_ms, EAGAIN/EOR BMP drain replacing 350 ms coalescing, inotify watches with exact deadlines, event-driven health waits, atomic wake deduplication, netlink ip monitor link VLAN creation, and UserNS dual-FIFO netns rendezvous)

* Fri Dec 04 2026 Elijah Charles <elijah.charles@gmail.com> - 0.2.7-1
- Remove redundant /proc:/proc BindPaths from UserNS=no (MountAPIVFS=yes) Stage 2 units so Stage 1 read-only /proc/sys does not mask Stage 2 writable /proc/sys/net needed by VTI sysctls in VPN pods

* Fri Dec 04 2026 Elijah Charles <elijah.charles@gmail.com> - 0.2.6-1
- Restore ipv6 route <speaker_v6>/128 lo in FRR config for bgpd Next Hop Tracking (NHT) with table-local speaker addresses

* Fri Dec 04 2026 Elijah Charles <elijah.charles@gmail.com> - 0.2.5-1
- Restore nsenter_stage2_args() in cmd_exec() and cmd_enter() to avoid util-linux 2.38.1 nsenter -a EPERM on ns/time under UserNS=pick
- Restore USER_NS_MOVE_IFS netlink interface movement and /sys/class/net wait loops to avoid systemd 252 PrivateNetwork=yes stale /sys/class/net lookup failure with --network-interface=
- Restore leading dash on ExecStop=- in pod-rootfs@.service

* Fri Dec 04 2026 Elijah Charles <elijah.charles@gmail.com> - 0.2.4-1
- Query FRR Loc-RIB and BGP health probes directly over bgpd.vty, removing BmpRibCache and binary BGP PDU decoders
- Unify FRR mesh route policies onto mesh-lateral/mesh-up/mesh-down with RFC 8092 large communities and unconditional pl-mesh-nodes-v6
- Batch systemctl mesh reconciliation and unit-failure queries, switch mesh-health@.service to Type=notify with dynamic WatchdogSec, and apply firewall rules atomically via ip6tables-restore
- Offload Stage 2 rootfs/network/nsenter/lsns/ps operations to systemd-nspawn, nsenter, lsns, and procps ps

* Fri Dec 04 2026 Elijah Charles <elijah.charles@gmail.com> - 0.2.3-1
- Move pod-runtime VLAN error log to private RUN_DIR and preserve noglob across nspawn and PATH resolution
- Resolve WORKDIR-relative slash entrypoints in import, validate --net= VLAN fields at parse time, and scan all tmpfiles.d dirs with /run prefix
- Unify pod-mesh-ctl unit/drop-in precedence, support Publish=/Args=/LimitNOFILE=/OOMScoreAdjust= in [X-Pod], and simplify FRR rootfs lookup

* Fri Dec 04 2026 Elijah Charles <elijah.charles@gmail.com> - 0.2.2-1
- Consolidate pod-runtime mesh command dispatch, VLAN network setup, stage2-run initialization, xattr metadata tables, and relative binary resolution
- Consolidate pod-mesh-ctl SAFI 133 RIB indexing, notify packet table dispatch, pod app spec parsing, and FRR route-map/peer-group composition

* Fri Dec 04 2026 Elijah Charles <elijah.charles@gmail.com> - 0.2.1-1
- Enforce VLAN-only Net= interfaces, preserve JoinsNamespaceOf= under UserNS=pick, and gate Stage 1 systemd-networkd
- Add Publish= TCP port forwarding via systemd-socket-proxyd, Args=, LimitNOFILE=, and OOMScoreAdjust=
- Apply baseline seccomp filtering, preserve explicit Hostname=, and populate /etc/hosts, shared /dev/shm, /dev/net/tun, /run tmpfs, tmpfiles.d, and VOLUME ReadWritePaths=
- Store and inspect OCI user.pod.* metadata and add user.pod.healthcheck fallback in pod-mesh-ctl
