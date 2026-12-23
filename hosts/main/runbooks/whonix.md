## Whonix KVM

Whonix-Gateway and Whonix-Workstation are installed as persistent KVM/libvirt
VMs. Images live at `/var/lib/libvirt/images/` (bind-mounted from
`/persist/var/lib/libvirt/` so they survive the ephemeral-root rollback).
They are deliberately **not** backed up (`hosts/main/backups.nix`): the
near-default images can be re-downloaded upstream and were most of the B2
usage. After disk loss, reinstall Whonix rather than looking for it in restic.
The libvirt secrets key is encrypted with the persisted systemd-creds host key
(`hosts/main/impermanence.nix`); if libvirtd fails to start after a rollback,
check that `/persist/var/lib/systemd/credential.secret` exists.

```bash
# Check VM and network state
sudo virsh list --all
sudo virsh net-list --all

# Start/stop
sudo virsh start Whonix-Gateway
sudo virsh start Whonix-Workstation
sudo virsh shutdown Whonix-Workstation
sudo virsh shutdown Whonix-Gateway
```

Start the Gateway before the Workstation, which has no Tor route without it.

`virsh shutdown` can be ignored by the guests. Shut down from inside instead:
`systemctl poweroff` in a terminal, or `Shut Down` in the System Maintenance
Panel. Before a last-resort `virsh destroy`, take a snapshot with
`virsh snapshot-create-as <vm> <name>`.

### Updates

The `user-sysmaint-split` feature blocks `sudo` for the normal `user` account
and rejects a `sysmaint` login in a normal boot, so updates need their own boot
mode, in both VMs:

1. Reboot the VM and pick `PERSISTENT Mode | SYSMAINT Session` in its boot menu.
2. In the System Maintenance Panel, click `Install Updates` (it runs
   `upgrade-nonroot`) and confirm.
3. Reboot into the default `PERSISTENT Mode | USER Session`.

The Workstation downloads through the Gateway, so keep the Gateway running
while the Workstation updates.
