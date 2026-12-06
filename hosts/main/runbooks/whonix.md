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

Updates inside the VMs: log out of the `user` session, log in as `sysmaint`
(no password), run `upgrade-nonroot`. The `user-sysmaint-split` feature blocks
`sudo` from the normal `user` account by design.
